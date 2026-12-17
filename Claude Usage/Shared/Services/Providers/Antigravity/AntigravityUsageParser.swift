import Foundation

/// Reads `agy usage --output-format json` (and the older
/// `agy --print /usage --output-format json`) output. The format is not
/// documented by Google, so parsing is tolerant: unknown fields are ignored and
/// malformed buckets are skipped instead of failing the whole response.
///
/// Observed success shape (agy, 2026-11):
/// `{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
///   {"name":"Claude and GPT models","buckets":[{"id":"3p-5h","window":"5h",
///    "remaining_fraction":0.97,"reset_time":"2026-11-27T11:11:45Z"}]}]}}}`
///
/// stdout and stderr may contain the account email and a sign-in URL that
/// carries a session token. Neither is ever logged or shown; errors carry
/// only `sanitized` text.
enum AntigravityUsageParser {
    nonisolated enum Failure: Equatable, Sendable {
        case signInRequired
        case verificationRequired
        case modelTurn
        case unexpectedOutput
        case failed
    }

    static func parse(stdout: Data, stderr: String = "", now: Date = Date()) throws -> AntigravityUsage {
        let objects = jsonObjects(in: stdout)
        if objects.contains(where: ranModelTurn) { throw error(.modelTurn, details: "agy reported a model turn") }

        for object in objects {
            let status = (object["status"] as? String)?.uppercased()
            guard status == nil || status == "SUCCESS", let groups = groups(in: object) else { continue }
            let buckets = parseBuckets(groups)
            guard !buckets.isEmpty else {
                throw error(.unexpectedOutput, details: "agy usage reported no quota buckets")
            }
            return AntigravityUsage(buckets: buckets, lastUpdated: now)
        }

        let reported = objects.compactMap { ($0["error"] as? String)?.nilIfBlank }.first
        // A plain-text sign-in prompt may arrive on stdout with nothing on stderr.
        let plain = objects.isEmpty ? String(decoding: stdout, as: UTF8.self).nilIfBlank : nil
        if let text = reported ?? stderr.nilIfBlank ?? plain.flatMap({ showsInteractivePrompt($0) ? $0 : nil }) {
            let failure = classify(text)
            throw error(failure, details: sanitized(text))
        }
        throw error(.unexpectedOutput, details: "agy produced no usage JSON (\(stdout.count) bytes)")
    }

    /// Whether `text` (stdout or stderr) shows that agy is waiting for the
    /// user in a browser. Such a process is stopped instead of awaited.
    nonisolated static func showsInteractivePrompt(_ text: String) -> Bool {
        let failure = classify(text)
        return failure == .signInRequired || failure == .verificationRequired
    }

    nonisolated static func classify(_ text: String) -> Failure {
        let lower = text.lowercased()
        if lower.contains("eligib") || lower.contains("verify your account") { return .verificationRequired }
        if lower.contains("authentication required") || lower.contains("not logged in")
            || lower.contains("please sign in") || lower.contains("login required")
            || lower.contains("please visit the url") { return .signInRequired }
        return .failed
    }

    static func error(_ failure: Failure, details: String) -> AppError {
        switch failure {
        case .signInRequired:
            return AppError(code: .providerAuthExpired, message: "antigravity.error.sign_in".localized,
                technicalDetails: details, isRecoverable: true,
                recoverySuggestion: "antigravity.error.sign_in.suggestion".localized)
        case .verificationRequired:
            return AppError(code: .providerAuthExpired, message: "antigravity.error.verify".localized,
                technicalDetails: details, isRecoverable: true,
                recoverySuggestion: "antigravity.error.verify.suggestion".localized)
        case .modelTurn:
            return AppError(code: .apiInvalidResponse, message: "antigravity.error.model_turn".localized,
                technicalDetails: details, isRecoverable: true)
        case .unexpectedOutput:
            return AppError(code: .apiParsingFailed, message: "antigravity.error.output".localized,
                technicalDetails: details, isRecoverable: true)
        case .failed:
            return AppError(code: .apiGenericError, message: "antigravity.error.failed".localized,
                technicalDetails: details, isRecoverable: true)
        }
    }

    /// First line only, with URLs and email addresses removed, at most 200 characters.
    static func sanitized(_ text: String) -> String {
        var line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        line = line.replacingOccurrences(of: #"https?://\S+"#, with: "<url>", options: [.regularExpression, .caseInsensitive])
        line = line.replacingOccurrences(of: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#,
                                         with: "<email>", options: .regularExpression)
        return String(line.trimmingCharacters(in: .whitespaces).prefix(200))
    }

    // MARK: - JSON

    private static func jsonObjects(in data: Data) -> [[String: Any]] {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return [object] }
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("{") else { return nil }
            return try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any]
        }
    }

    private static func ranModelTurn(_ object: [String: Any]) -> Bool {
        if let turns = object["num_turns"] as? NSNumber, turns.intValue > 0 { return true }
        if let denied = object["denied_actions"] as? [Any], !denied.isEmpty { return true }
        if let usage = object["usage"] as? [String: Any], let total = usage["total_tokens"] as? NSNumber,
           total.intValue > 0 { return true }
        return (object["conversation_id"] as? String)?.nilIfBlank != nil
    }

    private static func groups(in object: [String: Any]) -> [[String: Any]]? {
        let command = object["command"] as? [String: Any]
        let data = (command?["data"] ?? object["data"]) as? [String: Any]
        return (data?["groups"] ?? object["groups"]) as? [[String: Any]]
    }

    private static func parseBuckets(_ groups: [[String: Any]]) -> [AntigravityBucket] {
        groups.flatMap { group -> [AntigravityBucket] in
            let groupName = (group["name"] as? String)?.nilIfBlank
            return (group["buckets"] as? [[String: Any]] ?? []).compactMap { item in
                guard item["disabled"] as? Bool != true,
                      let id = (item["id"] as? String)?.nilIfBlank,
                      let number = item["remaining_fraction"] as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID(),
                      case let fraction = number.doubleValue, fraction.isFinite else { return nil }
                return AntigravityBucket(
                    id: id, poolID: poolID(bucketID: id, groupName: groupName), groupName: groupName,
                    name: (item["name"] as? String)?.nilIfBlank, window: (item["window"] as? String)?.nilIfBlank,
                    remainingFraction: min(max(fraction, 0), 1),
                    resetTime: (item["reset_time"] as? String).flatMap(parseDate))
            }
        }
    }

    /// Bucket ids are `<pool>-<window>` (`3p-5h`, `gemini-weekly`, …).
    static func poolID(bucketID: String, groupName: String?) -> String {
        if let dash = bucketID.firstIndex(of: "-"), dash != bucketID.startIndex {
            return String(bucketID[..<dash])
        }
        return groupName?.lowercased().replacingOccurrences(of: " ", with: "-") ?? bucketID
    }

    static func parseDate(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}
