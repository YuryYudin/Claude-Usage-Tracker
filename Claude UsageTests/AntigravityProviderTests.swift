import XCTest
@testable import Claude_Usage

@MainActor
final class AntigravityProviderTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_793_600_000) // 2026-11-02T08:53:20Z

    /// Shape observed from `agy --print /usage --output-format json` (agy 1.5.x).
    private let fixture = Data(#"""
    {"conversation_id":"","status":"SUCCESS","response":"someone@example.com","num_turns":0,
     "usage":{"input_tokens":0,"output_tokens":0,"total_tokens":0},
     "command":{"name":"usage","data":{"description":"Quota","groups":[
       {"name":"Claude and GPT models","buckets":[
         {"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.6,"reset_time":"2026-11-05T00:00:00Z"},
         {"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.75,"reset_time":"2026-11-02T11:00:00.250Z"}]},
       {"name":"Gemini models","buckets":[
         {"id":"gemini-weekly","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},
         {"id":"gemini-argon-wtu-weekly","name":"Argon weekly","window":"weekly","remaining_fraction":0.9,"reset_time":"2026-11-06T00:00:00Z"},
         {"id":"gemini-broken","window":"5h","remaining_fraction":"n/a"},
         {"id":"gemini-off","window":"5h","remaining_fraction":0.1,"disabled":true}]}]}}}
    """#.utf8)

    // MARK: - Parsing and mapping

    func testDefaultPoolDrivesSessionWeeklyAndListsEveryQuota() throws {
        let usage = try AntigravityUsageParser.parse(stdout: fixture, now: date).sharedUsage(configuration: .init())
        XCTAssertEqual(usage.quotaWindows?.map(\.id), ["3p-5h", "3p-weekly", "gemini-weekly", "gemini-argon-wtu-weekly"])
        XCTAssertEqual(usage.quotaWindows?.map(\.role), [.session, .weekly, .weekly, .other])
        XCTAssertEqual(usage.quotaWindows?.map(\.bucketID), ["3p", "3p", "gemini", "gemini"])
        XCTAssertEqual(usage.sessionPercentage, 25, accuracy: 0.001)
        XCTAssertEqual(usage.weeklyPercentage, 40, accuracy: 0.001)
        XCTAssertEqual(usage.sessionAvailable, true)
        XCTAssertEqual(usage.weeklyAvailable, true)
        XCTAssertEqual(usage.selectedQuotaID, "3p-5h")
        XCTAssertEqual(usage.primaryQuota?.durationMinutes, 300)
        XCTAssertEqual(usage.sessionResetTime, AntigravityUsageParser.parseDate("2026-11-02T11:00:00.250Z"))
        XCTAssertEqual(usage.weeklyLimit, 0)
        XCTAssertEqual(usage.lastUpdated, date)
        XCTAssertEqual(usage.quotaWindows?.first?.label, "antigravity.pool.third_party".localized)
        XCTAssertTrue(usage.quotaWindows?.last?.label.hasSuffix("Argon weekly") ?? false)
    }

    /// `agy usage --output-format json` from agy 1.6.0 (2026-12-17), account text removed.
    func testAgy160UsageSubcommandOutput() throws {
        let data = Data(#"{"conversation_id":"","status":"SUCCESS","response":"<removed>","duration_seconds":0,"num_turns":0,"usage":{"input_tokens":0,"output_tokens":0,"thinking_tokens":0,"cache_read_tokens":0,"total_tokens":0},"command":{"name":"usage","data":{"description":"Within each group, models share a weekly limit and a 5-hour limit.","groups":[{"name":"Gemini Models","description":"Models within this group: Gemini 4 Neon","buckets":[{"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.9992534518241882,"reset_time":"2026-11-09T08:00:00Z"},{"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.9970139861106873,"reset_time":"2026-11-02T13:00:00Z"}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1},{"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1}]}]}}}"#.utf8)
        let snapshot = try AntigravityUsageParser.parse(stdout: data, now: date)
        XCTAssertEqual(snapshot.poolIDs, ["gemini", "3p"])

        let claude = snapshot.sharedUsage(configuration: .init())
        XCTAssertEqual(claude.quotaWindows?.map(\.id), ["3p-5h", "3p-weekly", "gemini-5h", "gemini-weekly"])
        XCTAssertEqual(claude.selectedQuotaID, "3p-5h")
        XCTAssertEqual(claude.sessionPercentage, 0)
        XCTAssertEqual(claude.sessionResetTime, .distantFuture)
        XCTAssertNil(claude.primaryQuota?.resetTime)

        let gemini = snapshot.sharedUsage(configuration: .init(selectedPoolID: "gemini"))
        XCTAssertEqual(gemini.selectedQuotaID, "gemini-5h")
        XCTAssertEqual(gemini.sessionPercentage, 0.30, accuracy: 0.01)
        XCTAssertEqual(gemini.weeklyPercentage, 0.07, accuracy: 0.01)
        XCTAssertEqual(gemini.sessionResetTime, AntigravityUsageParser.parseDate("2026-11-02T13:00:00Z"))
        XCTAssertEqual(gemini.quotaWindows?.first?.label, "antigravity.pool.gemini".localized)
    }

    func testGeminiPoolHasNoSessionAndUnstartedWindowHasNoReset() throws {
        let snapshot = try AntigravityUsageParser.parse(stdout: fixture, now: date)
        let usage = snapshot.sharedUsage(configuration: .init(selectedPoolID: "gemini"))
        XCTAssertEqual(usage.quotaWindows?.first?.id, "gemini-weekly")
        XCTAssertEqual(usage.sessionAvailable, false)
        XCTAssertEqual(usage.weeklyAvailable, true)
        XCTAssertEqual(usage.weeklyPercentage, 0)
        XCTAssertEqual(usage.weeklyResetTime, .distantFuture)
        XCTAssertNil(usage.primaryQuota?.resetTime)
        XCTAssertEqual(usage.selectedQuotaID, "gemini-weekly")
        // The model-specific weekly limit never replaces the pool's own.
        XCTAssertEqual(usage.quotaWindows?.first { $0.id == "gemini-argon-wtu-weekly" }?.role, .other)
    }

    func testRollingResetOfUnusedWindowIsNotTracked() throws {
        let data = Data(#"{"command":{"data":{"groups":[{"name":"Claude and GPT models","buckets":[{"id":"3p-5h","window":"5h","remaining_fraction":1,"reset_time":"2026-11-02T13:53:20Z"}]}]}}}"#.utf8)
        let usage = try AntigravityUsageParser.parse(stdout: data, now: date).sharedUsage(configuration: .init())
        XCTAssertNil(usage.quotaWindows?.first?.resetTime)
        XCTAssertEqual(usage.sessionResetTime, .distantFuture)
        XCTAssertEqual(usage.weeklyAvailable, false)
    }

    func testUnknownSelectedPoolFallsBackAndUnknownPoolsKeepTheirName() throws {
        let data = Data(#"{"groups":[{"name":"Future models","buckets":[{"id":"future-5h","window":"5h","remaining_fraction":0.5,"reset_time":"2026-11-02T10:00:00Z"}]}]}"#.utf8)
        let usage = try AntigravityUsageParser.parse(stdout: data, now: date).sharedUsage(configuration: .init(selectedPoolID: "3p"))
        XCTAssertEqual(usage.selectedQuotaID, "future-5h")
        XCTAssertEqual(usage.quotaWindows?.first?.label, "Future models")
        XCTAssertEqual(usage.sessionPercentage, 50)
    }

    func testJSONLinesOutputIsAccepted() throws {
        let lines = "progress text\n" + String(decoding: fixture, as: UTF8.self).replacingOccurrences(of: "\n", with: "") + "\n"
        let usage = try AntigravityUsageParser.parse(stdout: Data(lines.utf8), now: date)
        XCTAssertEqual(usage.poolIDs, ["3p", "gemini"])
    }

    func testFailuresAreClassifiedWithoutLeakingAccountDetails() {
        let eligibility = "Error: Eligibility check failed: Your current account is not eligible for Antigravity. Verify your account to continue.\n\nPlease verify your account in your browser to continue:\nhttps://accounts.google.com/v3/signin/continue?plt=SECRET&authuser"
        assertFailure(stdout: Data(), stderr: eligibility, code: .providerAuthExpired, message: "antigravity.error.verify")
        let envelope = #"{"conversation_id":"","status":"ERROR","error":"Eligibility check failed: someone@example.com https://accounts.google.com/x?plt=SECRET","num_turns":0}"#
        assertFailure(stdout: Data(envelope.utf8), stderr: "", code: .providerAuthExpired, message: "antigravity.error.verify")
        assertFailure(stdout: Data(), stderr: "Authentication required. Please visit the URL to sign in: https://x/?code=SECRET",
                      code: .providerAuthExpired, message: "antigravity.error.sign_in")
        assertFailure(stdout: Data(#"{"status":"ERROR","error":"quota service unavailable"}"#.utf8), stderr: "",
                      code: .apiGenericError, message: "antigravity.error.failed")
        assertFailure(stdout: Data("not json".utf8), stderr: "", code: .apiParsingFailed, message: "antigravity.error.output")
        assertFailure(stdout: Data(#"{"status":"SUCCESS","command":{"data":{"groups":[{"name":"x","buckets":[]}]}}}"#.utf8),
                      stderr: "", code: .apiParsingFailed, message: "antigravity.error.output")
    }

    func testModelTurnIsRefusedEvenWithQuotaData() {
        let original = String(decoding: fixture, as: UTF8.self)
        let replacements = [(#""num_turns":0"#, #""num_turns":1"#),
                            (#""conversation_id":"","#, #""conversation_id":"abc","#),
                            (#""num_turns":0"#, #""num_turns":0,"denied_actions":["x"]"#),
                            (#""total_tokens":0"#, #""total_tokens":12"#)]
        for (old, new) in replacements {
            let text = original.replacingOccurrences(of: old, with: new)
            XCTAssertNotEqual(text, original)
            assertFailure(stdout: Data(text.utf8), stderr: "", code: .apiInvalidResponse, message: "antigravity.error.model_turn")
        }
    }

    func testInteractivePromptDetection() {
        XCTAssertTrue(AntigravityUsageParser.showsInteractivePrompt("Authentication required. Please visit the URL"))
        XCTAssertTrue(AntigravityUsageParser.showsInteractivePrompt("Verify your account to continue"))
        XCTAssertFalse(AntigravityUsageParser.showsInteractivePrompt("Fetching quota..."))
    }

    private func assertFailure(stdout: Data, stderr: String, code: ErrorCode, message: String,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try AntigravityUsageParser.parse(stdout: stdout, stderr: stderr, now: date), file: file, line: line) { error in
            let appError = error as? AppError
            XCTAssertEqual(appError?.code, code, file: file, line: line)
            XCTAssertEqual(appError?.message, message.localized, file: file, line: line)
            let details = appError?.technicalDetails ?? ""
            XCTAssertFalse(details.contains("SECRET") || details.contains("@example.com") || details.contains("https://"),
                           "leaked: \(details)", file: file, line: line)
        }
    }

    // MARK: - Versions and locator

    func testVersionSelectsANonBillingCommand() throws {
        XCTAssertEqual(AntigravityCLIVersion.parse("agy 1.6.0 (abc)"), AntigravityCLIVersion(major: 1, minor: 6, patch: 0))
        XCTAssertEqual(try AntigravityCLIVersion.usageArguments(for: .init(major: 1, minor: 6, patch: 0)),
                       ["usage", "--output-format", "json"])
        XCTAssertEqual(try AntigravityCLIVersion.usageArguments(for: .init(major: 1, minor: 5, patch: 22)).first, "usage")
        XCTAssertEqual(try AntigravityCLIVersion.usageArguments(for: .init(major: 1, minor: 5, patch: 21)),
                       ["--print", "/usage", "--output-format", "json", "--print-timeout", "20s"])
        // Without a known version nothing is run: an old agy could start a model turn.
        XCTAssertThrowsError(try AntigravityCLIVersion.usageArguments(for: nil))
        XCTAssertThrowsError(try AntigravityCLIVersion.usageArguments(for: .init(major: 1, minor: 1, patch: 10)))
    }

    func testLocatorOrderConfiguredPathAndT3Fallback() throws {
        let home = try temporaryDirectory()
        let t3 = home.appendingPathComponent(".t3/tools/antigravity-acp/darwin-\(Self.arch)/versions")
        let older = try makeExecutable(t3.appendingPathComponent("old/antigravity"))
        let newer = try makeExecutable(t3.appendingPathComponent("new/antigravity"))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: older.path)
        let env = ["PATH": "/nonexistent"]
        XCTAssertEqual(AntigravityCLILocator.resolve(configuredPath: nil, environment: env, home: home.path)?
            .resolvingSymlinksInPath().path, newer.resolvingSymlinksInPath().path)

        let local = try makeExecutable(home.appendingPathComponent(".local/bin/agy"))
        XCTAssertEqual(AntigravityCLILocator.resolve(configuredPath: nil, environment: env, home: home.path)?.path, local.path)
        let explicit = try makeExecutable(home.appendingPathComponent("custom/agy"))
        XCTAssertEqual(AntigravityCLILocator.resolve(configuredPath: nil, environment: ["AGY_BIN": explicit.path], home: home.path)?.path, explicit.path)
        XCTAssertEqual(AntigravityCLILocator.resolve(configuredPath: explicit.path, environment: env, home: home.path)?.path, explicit.path)
        // A configured path that is missing never silently falls back to another agy.
        XCTAssertNil(AntigravityCLILocator.resolve(configuredPath: home.appendingPathComponent("missing").path,
                                                   environment: env, home: home.path))
    }

    func testEnvironmentDisablesUpdatesAndBrowser() {
        let environment = AntigravityCLIService.environment(base: ["PATH": "/usr/bin", "HOME": "/h"], home: "/h")
        XCTAssertEqual(environment["AGY_CLI_DISABLE_AUTO_UPDATE"], "true")
        XCTAssertEqual(environment["BROWSER"], "/usr/bin/false")
        XCTAssertEqual(environment["PATH"], "/h/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin")
    }

    // MARK: - Process runner

    func testRunnerCapturesOutputAndStopsInteractivePrompts() async throws {
        let ok = try script("echo '{\"ok\":true}'; echo warn >&2; exit 3")
        let result = try await AntigravityProcessRunner.run(executable: ok, arguments: [], environment: [:],
                                                             currentDirectory: nil, timeout: 5)
        XCTAssertEqual(result.exitCode, 3)
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "{\"ok\":true}\n")
        XCTAssertEqual(result.stderr, "warn\n")
        XCTAssertFalse(result.timedOut)

        let prompt = try script("echo 'Authentication required. Please visit the URL' >&2; sleep 30")
        let start = Date()
        let stopped = try await AntigravityProcessRunner.run(executable: prompt, arguments: [], environment: [:],
            currentDirectory: nil, timeout: 20, stopWhen: AntigravityUsageParser.showsInteractivePrompt)
        XCTAssertTrue(stopped.stoppedEarly)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testRunnerKillsAtDeadlineEvenWhenTermIsIgnoredAndCapsOutput() async throws {
        let stubborn = try script("trap '' TERM; yes a | head -c 700000; sleep 30")
        let start = Date()
        let result = try await AntigravityProcessRunner.run(executable: stubborn, arguments: [], environment: [:],
                                                             currentDirectory: nil, timeout: 1)
        XCTAssertTrue(result.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(start), 8)
        XCTAssertEqual(result.stdout.count, AntigravityProcessRunner.maximumOutputBytes)
    }

    // MARK: - Service and provider

    func testConcurrentProfilesShareOneCallAndProjectTheirOwnPool() async throws {
        var calls = 0
        let fixture = self.fixture
        let service = AntigravityCLIService(maxAge: 10, now: { self.date },
            locate: { _ in URL(fileURLWithPath: "/stub/agy") },
            runner: { _, arguments, _, _, _, _ in
                if arguments == ["--version"] {
                    return AntigravityProcessResult(exitCode: 0, stdout: Data("1.6.0".utf8), stderr: "", timedOut: false, stoppedEarly: false)
                }
                XCTAssertEqual(arguments, ["usage", "--output-format", "json"])
                calls += 1
                try await Task.sleep(nanoseconds: 50_000_000)
                return AntigravityProcessResult(exitCode: 0, stdout: fixture, stderr: "", timedOut: false, stoppedEarly: false)
            })
        let provider = AntigravityUsageProvider(service: service)
        let claude = Profile(name: "AG Claude", provider: .antigravity)
        let gemini = Profile(name: "AG Gemini", provider: .antigravity,
                             antigravityConfiguration: .init(selectedPoolID: "gemini"))
        async let first = provider.fetchResult(for: claude, active: true)
        async let second = provider.fetchResult(for: gemini, active: false)
        let (a, b) = try await (first, second)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(a.usage.selectedQuotaID, "3p-5h")
        XCTAssertEqual(b.usage.selectedQuotaID, "gemini-weekly")
        XCTAssertEqual(b.projectUsage?(claude).selectedQuotaID, "3p-5h")
        _ = try await provider.fetchResult(for: claude, active: true)
        XCTAssertEqual(calls, 1, "a fresh cached reading is reused")
        _ = try await service.fetchUsage(configuredPath: nil, forceRefresh: true)
        XCTAssertEqual(calls, 2)
    }

    func testFailuresAreNotCachedAndMissingCLIIsACredentialError() async throws {
        var fail = true
        let fixture = self.fixture
        let service = AntigravityCLIService(now: { self.date }, locate: { _ in URL(fileURLWithPath: "/stub/agy") },
            runner: { _, arguments, _, _, _, _ in
                if arguments == ["--version"] {
                    return AntigravityProcessResult(exitCode: 0, stdout: Data("1.6.0".utf8), stderr: "", timedOut: false, stoppedEarly: false)
                }
                return fail
                    ? AntigravityProcessResult(exitCode: 1, stdout: Data(), stderr: "Verify your account to continue", timedOut: false, stoppedEarly: true)
                    : AntigravityProcessResult(exitCode: 0, stdout: fixture, stderr: "", timedOut: false, stoppedEarly: false)
            })
        do { _ = try await service.fetchUsage(configuredPath: nil); XCTFail("expected failure") }
        catch { XCTAssertEqual((error as? AppError)?.code, .providerAuthExpired) }
        fail = false
        let usage = try await service.fetchUsage(configuredPath: nil)
        XCTAssertEqual(usage.poolIDs, ["3p", "gemini"])

        let missing = AntigravityCLIService(locate: { _ in nil }, runner: { _, _, _, _, _, _ in
            XCTFail("must not run"); throw CancellationError()
        })
        do { _ = try await missing.fetchUsage(configuredPath: nil); XCTFail("expected failure") }
        catch { XCTAssertEqual((error as? AppError)?.code, .providerCredentialsNotFound) }
    }

    // MARK: - Profiles and widgets

    func testProfileCodecIdentityAndRollbackPreservation() throws {
        var profile = Profile(name: "AG", provider: .antigravity,
                              antigravityConfiguration: .init(executablePath: "/opt/agy", selectedPoolID: "gemini"))
        let decoded = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(profile))
        XCTAssertEqual(decoded.provider, .antigravity)
        XCTAssertEqual(decoded.antigravityConfiguration, profile.antigravityConfiguration)

        let identity = ProfileAccountIdentity(profile)
        profile.antigravityConfiguration.selectedPoolID = "3p"
        XCTAssertEqual(ProfileAccountIdentity(profile), identity, "a pool change is presentation only")
        profile.antigravityConfiguration.executablePath = "/other/agy"
        XCTAssertNotEqual(ProfileAccountIdentity(profile), identity)

        let claude = Profile(name: "C", provider: .anthropic)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(claude), as: UTF8.self).contains("antigravityConfiguration"))
        XCTAssertEqual(Provider(rawValue: "antigravity"), .antigravity)
        XCTAssertEqual(Provider.allCases.last, .antigravity)
    }

    func testWidgetShowsSelectedPoolSessionAndWeekly() throws {
        let snapshot = try AntigravityUsageParser.parse(stdout: fixture, now: date)
        let usage = snapshot.sharedUsage(configuration: .init())
        let agy = try makeExecutable(try temporaryDirectory().appendingPathComponent("agy"))
        let profile = Profile(name: "Antigravity", provider: .antigravity,
                              antigravityConfiguration: .init(executablePath: agy.path), claudeUsage: usage)
        XCTAssertTrue(profile.hasAnyCredentials)
        var published: WidgetSnapshot?
        let service = WidgetSnapshotService(now: { self.date }, writeSnapshot: { published = $0 }, requestReload: {})
        service.publish(profiles: [profile], activeProfileId: profile.id)
        let row = try XCTUnwrap(published?.profiles.first)
        XCTAssertEqual(row.provider, .antigravity)
        XCTAssertEqual(row.sessionPercentage, 25, accuracy: 0.001)
        XCTAssertEqual(row.weeklyPercentage ?? -1, 40, accuracy: 0.001)
        XCTAssertEqual(row.primaryLabel, "widget.session")
        XCTAssertEqual(row.secondaryLabel, "widget.weekly")
        let decoded = try JSONDecoder().decode(WidgetSnapshot.self, from: JSONEncoder().encode(published!))
        XCTAssertEqual(decoded.profiles.first?.provider, .antigravity)
    }

    // MARK: - Review regressions

    func testLocatorRejectsDirectories() throws {
        let home = try temporaryDirectory()
        let directory = home.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: directory.path), "precondition: macOS reports directories as executable")
        XCTAssertNil(AntigravityCLILocator.resolve(configuredPath: directory.path, environment: [:], home: home.path))
        XCTAssertNil(AntigravityCLILocator.resolve(configuredPath: nil, environment: ["AGY_BIN": directory.path, "PATH": ""], home: home.path))
        let agyDirectory = home.appendingPathComponent("tools/agy")
        try FileManager.default.createDirectory(at: agyDirectory, withIntermediateDirectories: true)
        XCTAssertNil(AntigravityCLILocator.resolve(configuredPath: nil,
            environment: ["PATH": agyDirectory.deletingLastPathComponent().path], home: home.path))
    }

    func testFailedVersionProbeIsRetriedNotCached() async throws {
        var probes = 0
        var slow = true
        let fixture = self.fixture
        let service = AntigravityCLIService(now: { self.date }, locate: { _ in URL(fileURLWithPath: "/stub/agy") },
            runner: { _, arguments, _, _, _, _ in
                if arguments == ["--version"] {
                    probes += 1
                    return AntigravityProcessResult(exitCode: nil, stdout: Data(), stderr: "", timedOut: slow, stoppedEarly: false)
                        .with(stdout: slow ? Data() : Data("1.5.21".utf8))
                }
                XCTAssertEqual(arguments.first, "--print", "1.5.21 needs print mode")
                return AntigravityProcessResult(exitCode: 0, stdout: fixture, stderr: "", timedOut: false, stoppedEarly: false)
            })
        do { _ = try await service.fetchUsage(configuredPath: nil); XCTFail("an unknown version must not run a command") }
        catch { XCTAssertEqual((error as? AppError)?.message, "antigravity.error.version_unknown".localized) }
        slow = false
        _ = try await service.fetchUsage(configuredPath: nil)
        _ = try await service.fetchUsage(configuredPath: nil, forceRefresh: true)
        XCTAssertEqual(probes, 2, "a parsed version is cached; a failed probe is not")
    }

    func testCancellingTheOnlyCallerStopsAgy() async throws {
        let marker = try temporaryDirectory().appendingPathComponent("finished")
        let stub = try script("[ \"$1\" = --version ] && { echo 1.6.0; exit 0; }; sleep 20; touch '\(marker.path)'")
        let service = AntigravityCLIService(maxAge: 0, locate: { _ in stub })
        let start = Date()
        let task = Task { try await service.fetchUsage(configuredPath: nil) }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        task.cancel()
        do { _ = try await task.value; XCTFail("expected cancellation") } catch {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 6)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        // The cancelled read is gone, so the next call starts a new one.
        let next = Task { try await service.fetchUsage(configuredPath: nil) }
        try await Task.sleep(nanoseconds: 300_000_000)
        next.cancel()
        do { _ = try await next.value; XCTFail("expected cancellation") } catch {}
    }

    func testRunnerCancellationStillTerminatesBeforeKill() async throws {
        let log = try temporaryDirectory().appendingPathComponent("term")
        let stub = try script("trap 'touch \(log.path); exit 0' TERM; while :; do sleep 0.1; done")
        let task = Task {
            try await AntigravityProcessRunner.run(executable: stub, arguments: [], environment: [:],
                                                   currentDirectory: nil, timeout: 20)
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        task.cancel()
        do { _ = try await task.value; XCTFail("expected cancellation") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: log.path), "SIGTERM is delivered with a grace period")
    }

    func testPlainTextPromptOnStdoutAndBooleanFractions() {
        assertFailure(stdout: Data("Authentication required. Please visit the URL to sign in: https://x/?code=SECRET\n".utf8),
                      stderr: "", code: .providerAuthExpired, message: "antigravity.error.sign_in")
        let data = Data(#"{"groups":[{"name":"g","buckets":[{"id":"g-5h","window":"5h","remaining_fraction":true},{"id":"g-weekly","window":"weekly","remaining_fraction":0.5}]}]}"#.utf8)
        XCTAssertEqual(try AntigravityUsageParser.parse(stdout: data, now: date).buckets.map(\.id), ["g-weekly"])
        XCTAssertEqual(AntigravityUsageParser.sanitized("see HTTPS://EXAMPLE.COM/x?t=SECRET now"), "see <url> now")
    }

    func testWeeklyOnlyPoolHasNoSessionLimit() throws {
        let data = Data(#"{"groups":[{"name":"Gemini models","buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.5,"reset_time":"2026-11-05T00:00:00Z"}]}]}"#.utf8)
        let usage = try AntigravityUsageParser.parse(stdout: data, now: date).sharedUsage(configuration: .init())
        XCTAssertFalse(usage.hasSessionLimit)
        XCTAssertEqual(usage.primaryQuota?.id, "gemini-weekly")
        XCTAssertEqual(usage.primaryQuota?.usedPercentage, 50)
        XCTAssertTrue(try AntigravityUsageParser.parse(stdout: fixture, now: date).sharedUsage(configuration: .init()).hasSessionLimit)
    }

    func testResetDetectionAcrossNotStartedWindows() {
        let now = date
        let past = now.addingTimeInterval(-60), future = now.addingTimeInterval(3600), later = now.addingTimeInterval(5 * 3600)
        // First sighting and a window starting from "not started" only remember the reset.
        XCTAssertFalse(ResetDetection.evaluate(lastKnown: nil, new: future, hasPreviousSample: true, now: now).isReset)
        XCTAssertEqual(ResetDetection.evaluate(lastKnown: .distantFuture, new: future, hasPreviousSample: true, now: now).nextKnown, future)
        XCTAssertFalse(ResetDetection.evaluate(lastKnown: .distantFuture, new: future, hasPreviousSample: true, now: now).isReset)
        // A used window that expired back to "not started" is a reset, recorded once.
        let expired = ResetDetection.evaluate(lastKnown: past, new: .distantFuture, hasPreviousSample: true, now: now)
        XCTAssertTrue(expired.isReset)
        XCTAssertEqual(expired.nextKnown, .distantFuture)
        XCTAssertFalse(ResetDetection.evaluate(lastKnown: .distantFuture, new: .distantFuture, hasPreviousSample: true, now: now).isReset)
        // A window still running that briefly reports no reset is kept, not reset.
        let transient = ResetDetection.evaluate(lastKnown: future, new: .distantFuture, hasPreviousSample: true, now: now)
        XCTAssertFalse(transient.isReset)
        XCTAssertEqual(transient.nextKnown, future)
        // Ordinary resets and jitter are unchanged.
        XCTAssertTrue(ResetDetection.evaluate(lastKnown: past, new: later, hasPreviousSample: true, now: now).isReset)
        XCTAssertFalse(ResetDetection.evaluate(lastKnown: future, new: future.addingTimeInterval(30), hasPreviousSample: true, now: now).isReset)
        // Without a previous reading (e.g. after switching pools) nothing is recorded.
        XCTAssertFalse(ResetDetection.evaluate(lastKnown: past, new: later, hasPreviousSample: false, now: now).isReset)
    }

    // MARK: - Live check (opt-in)

    /// Reads real quota through the installed agy. Run with
    /// `TEST_RUNNER_ANTIGRAVITY_LIVE=1 xcodebuild test -only-testing:'Claude UsageTests/AntigravityProviderTests/testLiveAgyWhenRequested'`.
    /// Prints only pool ids and percentages, never account details.
    func testLiveAgyWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["ANTIGRAVITY_LIVE"] == "1" else {
            throw XCTSkip("Set TEST_RUNNER_ANTIGRAVITY_LIVE=1 to read real Antigravity quota")
        }
        let service = AntigravityCLIService(maxAge: 0)
        guard let executable = service.executable(configuredPath: nil) else { throw XCTSkip("agy is not installed") }
        let version = await service.version(configuredPath: nil)
        print("LIVE agy: \(executable.path) version \(version?.formatted ?? "unknown")")
        do {
            let usage = try await service.fetchUsage(configuredPath: nil, forceRefresh: true)
            let shared = usage.sharedUsage(configuration: .init())
            print("LIVE quotas: " + (shared.quotaWindows ?? []).map {
                "\($0.id)[\($0.role.rawValue)]=\(Int($0.usedPercentage.rounded()))% reset=\($0.resetTime.map { "\($0)" } ?? "none")"
            }.joined(separator: ", "))
            XCTAssertFalse(usage.buckets.isEmpty)
            XCTAssertNotNil(shared.primaryQuota)
        } catch let error as AppError {
            print("LIVE error: \(error.code.rawValue) \(error.message) | \(error.technicalDetails ?? "")")
            XCTAssertFalse((error.technicalDetails ?? "").contains("https://"))
            if error.code == .providerAuthExpired { throw XCTSkip("agy account needs attention: \(error.message)") }
            throw error
        }
    }

    // MARK: - Helpers

    private static var arch: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x64"
        #endif
    }

    private func temporaryDirectory() throws -> URL {
        var url = FileManager.default.temporaryDirectory.appendingPathComponent("ag-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        url = url.resolvingSymlinksInPath()
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeExecutable(_ url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\nexit 0\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func script(_ body: String) throws -> URL {
        let url = try temporaryDirectory().appendingPathComponent("stub.sh")
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }
}

private extension AntigravityProcessResult {
    func with(stdout: Data) -> AntigravityProcessResult {
        var copy = self
        copy.stdout = stdout
        return copy
    }
}
