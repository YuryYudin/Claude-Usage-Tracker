import Foundation

/// Per-profile Antigravity settings. The Google login belongs to the `agy`
/// CLI itself; this app stores no Antigravity credential.
struct AntigravityProfileConfiguration: Codable, Equatable {
    /// Explicit `agy` executable. Nil finds it automatically.
    var executablePath: String?
    /// Quota pool (bucket id prefix, e.g. `3p` or `gemini`) that the menu
    /// bar, widgets and alerts follow. Nil prefers Claude & GPT models.
    var selectedPoolID: String?
}

/// One quota bucket as reported by `agy usage`.
struct AntigravityBucket: Equatable {
    let id: String
    let poolID: String
    let groupName: String?
    let name: String?
    let window: String?
    let remainingFraction: Double
    let resetTime: Date?
}

/// A fetched snapshot, independent of any profile's pool selection.
struct AntigravityUsage: Equatable {
    static let thirdPartyPoolID = "3p"
    static let geminiPoolID = "gemini"

    let buckets: [AntigravityBucket]
    let lastUpdated: Date

    /// Pools in the order agy reported them.
    var poolIDs: [String] {
        var seen = Set<String>()
        return buckets.compactMap { seen.insert($0.poolID).inserted ? $0.poolID : nil }
    }

    func selectedPoolID(for configuration: AntigravityProfileConfiguration) -> String? {
        let pools = poolIDs
        if let preferred = configuration.selectedPoolID, pools.contains(preferred) { return preferred }
        return pools.contains(Self.thirdPartyPoolID) ? Self.thirdPartyPoolID : pools.first
    }

    static func poolLabel(_ poolID: String, groupName: String?) -> String {
        switch poolID {
        case thirdPartyPoolID: return "antigravity.pool.third_party".localized
        case geminiPoolID: return "antigravity.pool.gemini".localized
        default: return groupName?.nilIfBlank ?? poolID
        }
    }

    /// Every bucket as a quota window. The selected pool's windows come first;
    /// within a pool the 5-hour window precedes the weekly one.
    func quotas(selectedPoolID: String?) -> [UsageQuota] {
        let pools = poolIDs.sorted { lhs, rhs in
            (lhs == selectedPoolID ? 0 : 1, poolIDs.firstIndex(of: lhs) ?? 0)
                < (rhs == selectedPoolID ? 0 : 1, poolIDs.firstIndex(of: rhs) ?? 0)
        }
        return pools.flatMap { pool -> [UsageQuota] in
            let poolBuckets = buckets.filter { $0.poolID == pool }
            let label = Self.poolLabel(pool, groupName: poolBuckets.first?.groupName)
            let quotas = poolBuckets.map { bucket -> UsageQuota in
                let role = Self.role(of: bucket, in: poolBuckets)
                let minutes: Int? = role == .session ? 300 : (role == .weekly ? 10080 : nil)
                return UsageQuota(
                    id: bucket.id, bucketID: pool,
                    label: role == .other ? "\(label) · \(bucket.name?.nilIfBlank ?? bucket.id)" : label,
                    role: role,
                    usedPercentage: min(max((1 - bucket.remainingFraction) * 100, 0), 100),
                    resetTime: Self.hasStarted(bucket, at: lastUpdated) ? bucket.resetTime : nil,
                    durationMinutes: minutes)
            }
            let order: [UsageQuota.Role: Int] = [.session: 0, .weekly: 1]
            return quotas.enumerated().sorted {
                (order[$0.element.role] ?? 2, $0.offset) < (order[$1.element.role] ?? 2, $1.offset)
            }.map(\.element)
        }
    }

    func sharedUsage(configuration: AntigravityProfileConfiguration) -> ClaudeUsage {
        var usage = ClaudeUsage.empty
        usage.weeklyLimit = 0
        let pool = selectedPoolID(for: configuration)
        let quotas = quotas(selectedPoolID: pool)
        let selected = quotas.filter { $0.bucketID == pool }
        let session = selected.first { $0.role == .session }
        let weekly = selected.first { $0.role == .weekly }
        usage.sessionAvailable = session != nil
        // A pool with only a weekly window has no session limit, so the menu
        // bar does not show the weekly value twice (as for Codex weekly-only plans).
        usage.hasSessionLimit = !(session == nil && weekly != nil)
        usage.weeklyAvailable = weekly != nil
        usage.sessionPercentage = session?.usedPercentage ?? 0
        usage.sessionResetTime = session?.resetTime ?? .distantFuture
        usage.weeklyPercentage = weekly?.usedPercentage ?? 0
        usage.weeklyResetTime = weekly?.resetTime ?? .distantFuture
        usage.quotaWindows = quotas
        usage.selectedQuotaID = session?.id ?? weekly?.id ?? selected.first?.id
        usage.planType = nil
        usage.lastUpdated = lastUpdated
        return usage
    }

    /// A pool's canonical window is `<pool>-5h` / `<pool>-weekly`, or the only
    /// bucket of that window in the pool. Others (e.g. model-specific weekly
    /// limits) are listed as extra quotas so they never replace the pool's.
    static func role(of bucket: AntigravityBucket, in pool: [AntigravityBucket]) -> UsageQuota.Role {
        let window = bucket.window?.lowercased()
        let role: UsageQuota.Role
        switch window {
        case "5h": role = .session
        case "weekly": role = .weekly
        default: return .other
        }
        let sameWindow = pool.filter { $0.window?.lowercased() == window }
        if bucket.id == "\(bucket.poolID)-\(window ?? "")" { return role }
        if sameWindow.contains(where: { $0.id == "\($0.poolID)-\(window ?? "")" }) { return .other }
        return sameWindow.count == 1 ? role : .other
    }

    /// agy reports a window nobody has used yet with a full fraction and
    /// either the epoch or a rolling "now + window" reset, which moves on
    /// every call. Such a reset is not shown or tracked.
    static func hasStarted(_ bucket: AntigravityBucket, at date: Date) -> Bool {
        guard bucket.remainingFraction < 1, let reset = bucket.resetTime else { return false }
        return reset.timeIntervalSince1970 > 0 && reset > date
    }
}
