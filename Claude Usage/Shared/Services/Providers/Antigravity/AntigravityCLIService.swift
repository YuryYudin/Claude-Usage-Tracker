import Foundation

/// Finds the `agy` executable. Finder-launched apps do not inherit the
/// login shell's PATH, so common install locations are checked explicitly.
/// T3 Code's bundled copy is the last resort; its path changes on update,
/// so it is resolved on every lookup rather than stored.
enum AntigravityCLILocator {
    static func resolve(configuredPath: String?,
                        environment: [String: String] = ProcessInfo.processInfo.environment,
                        home: String = NSHomeDirectory(),
                        fileManager: FileManager = .default) -> URL? {
        if let configured = configuredPath?.nilIfBlank {
            let path = (configured as NSString).expandingTildeInPath
            return isExecutableFile(path, fileManager) ? URL(fileURLWithPath: path) : nil
        }
        var candidates: [String] = []
        if let bin = environment["AGY_BIN"]?.nilIfBlank { candidates.append((bin as NSString).expandingTildeInPath) }
        candidates += ["\(home)/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
        for dir in (environment["PATH"] ?? "").split(separator: ":") where !dir.isEmpty {
            candidates.append("\(dir)/agy")
        }
        if let path = candidates.first(where: { isExecutableFile($0, fileManager) }) {
            return URL(fileURLWithPath: path)
        }
        return bundledByT3(home: home, fileManager: fileManager)
    }

    /// The newest `~/.t3/tools/antigravity-acp/<platform>/versions/*/antigravity`.
    static func bundledByT3(home: String, fileManager: FileManager = .default) -> URL? {
        let platform = "darwin-" + (isAppleSilicon ? "arm64" : "x64")
        let versions = URL(fileURLWithPath: "\(home)/.t3/tools/antigravity-acp/\(platform)/versions", isDirectory: true)
        guard let entries = try? fileManager.contentsOfDirectory(at: versions,
            includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles) else { return nil }
        return entries.map { $0.appendingPathComponent("antigravity") }
            .filter { isExecutableFile($0.path, fileManager) }
            .max { modified($0, fileManager) < modified($1, fileManager) }
    }

    /// `isExecutableFile` is also true for searchable directories; a
    /// directory is never agy. Symlinks to a file are followed.
    static func isExecutableFile(_ path: String, _ fileManager: FileManager = .default) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
            && fileManager.isExecutableFile(atPath: path)
    }

    private static func modified(_ url: URL, _ fileManager: FileManager) -> Date {
        (try? fileManager.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .distantPast
    }

    private static var isAppleSilicon: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }
}

/// `agy --version`, used to pick a quota command that never runs a model turn.
struct AntigravityCLIVersion: Comparable, Equatable {
    let major: Int, minor: Int, patch: Int

    /// `/usage` in print mode was added in 1.1.11; before that the prompt
    /// would be sent to a model. The `usage` subcommand arrived in 1.5.22.
    static let minimumSupported = AntigravityCLIVersion(major: 1, minor: 1, patch: 11)
    static let usageSubcommand = AntigravityCLIVersion(major: 1, minor: 5, patch: 22)

    var formatted: String { "\(major).\(minor).\(patch)" }

    static func parse(_ text: String) -> AntigravityCLIVersion? {
        guard let range = text.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression) else { return nil }
        let parts = text[range].split(separator: ".").compactMap { Int($0) }
        return parts.count == 3 ? AntigravityCLIVersion(major: parts[0], minor: parts[1], patch: parts[2]) : nil
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    /// Arguments for the quota read. Without a known version nothing is run:
    /// on an old agy, either command could start a model turn.
    static func usageArguments(for version: AntigravityCLIVersion?) throws -> [String] {
        guard let version else {
            throw AppError(code: .apiInvalidResponse, message: "antigravity.error.version_unknown".localized,
                technicalDetails: "agy --version gave no version", isRecoverable: true)
        }
        if version >= usageSubcommand { return ["usage", "--output-format", "json"] }
        guard version >= minimumSupported else {
            throw AppError(code: .apiInvalidResponse,
                message: "antigravity.error.version".localized(with: version.formatted),
                technicalDetails: "agy \(version.formatted) predates \(minimumSupported.formatted)",
                isRecoverable: true)
        }
        return ["--print", "/usage", "--output-format", "json", "--print-timeout", "20s"]
    }
}

nonisolated struct AntigravityProcessResult: Sendable {
    var exitCode: Int32?
    var stdout: Data
    var stderr: String
    var timedOut: Bool
    var stoppedEarly: Bool
}

/// Runs `agy` on a background queue, never the main thread. Output goes to
/// private temporary files rather than pipes, so a helper process that
/// inherits the descriptors cannot keep a read open. The process is polled,
/// stopped as soon as it asks for a browser sign-in, and stopped at the
/// deadline or when the calling task is cancelled: SIGTERM, then SIGKILL
/// after two seconds. The temporary files are removed once it has exited.
nonisolated enum AntigravityProcessRunner {
    static let maximumOutputBytes = 512 * 1024

    static func run(executable: URL, arguments: [String], environment: [String: String],
                    currentDirectory: URL?, timeout: TimeInterval,
                    stopWhen: @escaping @Sendable (String) -> Bool = { _ in false }) async throws -> AntigravityProcessResult {
        let cancelled = CancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result {
                        try runBlocking(executable: executable, arguments: arguments, environment: environment,
                                        currentDirectory: currentDirectory, timeout: timeout,
                                        stopWhen: stopWhen, cancelled: cancelled)
                    })
                }
            }
        } onCancel: {
            cancelled.set()
        }
    }

    private static func runBlocking(executable: URL, arguments: [String], environment: [String: String],
                                    currentDirectory: URL?, timeout: TimeInterval,
                                    stopWhen: (String) -> Bool,
                                    cancelled: CancellationFlag) throws -> AntigravityProcessResult {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("ClaudeUsage-agy-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        defer { try? fileManager.removeItem(at: directory) }
        let outURL = directory.appendingPathComponent("stdout")
        let errURL = directory.appendingPathComponent("stderr")
        for url in [outURL, errURL] {
            guard fileManager.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let outHandle = try FileHandle(forWritingTo: outURL)
        let errHandle = try FileHandle(forWritingTo: errURL)
        defer { try? outHandle.close(); try? errHandle.close() }

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outHandle
        process.standardError = errHandle
        try process.run()

        let deadline = Date().addingTimeInterval(timeout)
        var timedOut = false, stoppedEarly = false, wasCancelled = false, polls = 0
        while process.isRunning {
            if cancelled.isSet { wasCancelled = true; break }
            if Date() >= deadline { timedOut = true; break }
            polls += 1
            if polls % 3 == 0, stopWhen(readText(errURL)) || stopWhen(readText(outURL)) {
                stoppedEarly = true
                break
            }
            usleep(100_000)
        }
        if process.isRunning { stop(process) }
        if wasCancelled { throw CancellationError() }

        return AntigravityProcessResult(
            exitCode: process.isRunning ? nil : process.terminationStatus,
            stdout: readData(outURL), stderr: readText(errURL),
            timedOut: timedOut, stoppedEarly: stoppedEarly)
    }

    private static func stop(_ process: Process) {
        process.terminate()
        for _ in 0..<20 where process.isRunning { usleep(100_000) }
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        if pid > 0 { kill(pid, SIGKILL) }
        for _ in 0..<20 where process.isRunning { usleep(50_000) }
    }

    private static func readData(_ url: URL) -> Data {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: maximumOutputBytes)) ?? Data()
    }

    private static func readText(_ url: URL) -> String {
        String(decoding: readData(url), as: UTF8.self)
    }
}

nonisolated final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

/// Reads Antigravity quota through the user's own `agy` CLI. `agy` owns the
/// Google login; this service stores no credential. One call serves every
/// Antigravity profile that uses the same executable: concurrent callers
/// share the in-flight read and a result is reused for `maxAge` seconds.
/// Failures are not cached, so the next refresh retries. A read whose
/// callers have all been cancelled is stopped.
@MainActor
final class AntigravityCLIService {
    typealias Runner = (URL, [String], [String: String], URL?, TimeInterval, @escaping @Sendable (String) -> Bool)
        async throws -> AntigravityProcessResult

    static let shared = AntigravityCLIService()

    private struct Read {
        let id: UUID
        let task: Task<AntigravityUsage, Error>
        var waiters: Int
    }

    private let runner: Runner
    private let locate: (String?) -> URL?
    private let now: () -> Date
    private let maxAge: TimeInterval
    private var versions: [String: (modified: Date?, version: AntigravityCLIVersion)] = [:]
    private var cached: [String: AntigravityUsage] = [:]
    private var reads: [String: Read] = [:]

    init(maxAge: TimeInterval = 10, now: @escaping () -> Date = Date.init,
         locate: ((String?) -> URL?)? = nil, runner: Runner? = nil) {
        self.maxAge = maxAge
        self.now = now
        self.locate = locate ?? { AntigravityCLILocator.resolve(configuredPath: $0) }
        self.runner = runner ?? { executable, arguments, environment, directory, timeout, stopWhen in
            try await AntigravityProcessRunner.run(executable: executable, arguments: arguments,
                environment: environment, currentDirectory: directory, timeout: timeout, stopWhen: stopWhen)
        }
    }

    func executable(configuredPath: String?) -> URL? { locate(configuredPath) }

    func version(configuredPath: String?) async -> AntigravityCLIVersion? {
        guard let executable = locate(configuredPath) else { return nil }
        return await version(of: executable)
    }

    /// `forceRefresh` skips the cache and does not join a read already in
    /// progress (it may have started before the user signed in).
    func fetchUsage(configuredPath: String?, forceRefresh: Bool = false) async throws -> AntigravityUsage {
        guard let executable = locate(configuredPath) else {
            throw AppError(code: .providerCredentialsNotFound, message: "antigravity.error.not_found".localized,
                technicalDetails: configuredPath?.nilIfBlank == nil ? "agy not found" : "configured agy is not an executable file",
                isRecoverable: true, recoverySuggestion: "antigravity.error.not_found.suggestion".localized)
        }
        let key = executable.path
        if !forceRefresh, let usage = cached[key], now().timeIntervalSince(usage.lastUpdated) < maxAge {
            return usage
        }
        let read: Read
        if !forceRefresh, var current = reads[key] {
            current.waiters += 1
            reads[key] = current
            read = current
        } else {
            let id = UUID()
            let task = Task { () throws -> AntigravityUsage in
                defer { if self.reads[key]?.id == id { self.reads[key] = nil } }
                let usage = try await self.read(executable)
                self.cached[key] = usage
                return usage
            }
            read = Read(id: id, task: task, waiters: 1)
            reads[key] = read
        }
        return try await withTaskCancellationHandler {
            try await read.task.value
        } onCancel: {
            Task { @MainActor in self.waiterCancelled(key: key, id: read.id, task: read.task) }
        }
    }

    private func waiterCancelled(key: String, id: UUID, task: Task<AntigravityUsage, Error>) {
        guard var current = reads[key], current.id == id else { task.cancel(); return }
        current.waiters -= 1
        if current.waiters <= 0 {
            reads[key] = nil
            task.cancel()
        } else {
            reads[key] = current
        }
    }

    private func read(_ executable: URL) async throws -> AntigravityUsage {
        let arguments = try AntigravityCLIVersion.usageArguments(for: await version(of: executable))
        let result = try await runner(executable, arguments, Self.environment(), Self.workingDirectory(),
                                      30, AntigravityUsageParser.showsInteractivePrompt)
        try Task.checkCancellation()
        LoggingService.shared.logInfo("Antigravity: agy usage exit=\(result.exitCode.map(String.init) ?? "none") "
            + "timedOut=\(result.timedOut) stoppedEarly=\(result.stoppedEarly) "
            + "stdout=\(result.stdout.count)B stderr=\(result.stderr.utf8.count)B")
        do {
            return try AntigravityUsageParser.parse(stdout: result.stdout, stderr: result.stderr, now: now())
        } catch let error as AppError where result.timedOut && error.code != .providerAuthExpired {
            throw AppError(code: .networkTimeout, message: "antigravity.error.timeout".localized,
                technicalDetails: "agy usage did not finish in time", isRecoverable: true)
        }
    }

    /// A version is cached only once parsed, so a slow start after wake or a
    /// failed probe is retried on the next refresh instead of being remembered.
    private func version(of executable: URL) async -> AntigravityCLIVersion? {
        let modified = try? FileManager.default.attributesOfItem(atPath: executable.path)[.modificationDate] as? Date
        if let entry = versions[executable.path], entry.modified == modified { return entry.version }
        guard let result = try? await runner(executable, ["--version"], Self.environment(), Self.workingDirectory(),
                                             5, { _ in false }),
              !result.timedOut,
              let version = AntigravityCLIVersion.parse(String(decoding: result.stdout, as: UTF8.self) + "\n" + result.stderr)
        else { return nil }
        versions[executable.path] = (modified, version)
        return version
    }

    /// Never let a background refresh update agy, open a browser or emit colour codes.
    static func environment(base: [String: String] = ProcessInfo.processInfo.environment,
                            home: String = NSHomeDirectory()) -> [String: String] {
        var environment = base
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        environment["BROWSER"] = "/usr/bin/false"
        environment["NO_COLOR"] = "1"
        let path = base["PATH"]?.nilIfBlank ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        environment["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:\(path)"
        return environment
    }

    /// A fixed directory, so agy does not register a new workspace per call.
    static func workingDirectory() -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let directory = base.appendingPathComponent("Claude Usage/AntigravityProbe", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
