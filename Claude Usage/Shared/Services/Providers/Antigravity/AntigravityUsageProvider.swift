import Foundation

/// `agy` has one Google login, so every Antigravity profile using the same
/// executable reads the same account. Profiles differ only in which quota
/// pool they follow; the shared read is projected onto each profile's pool.
final class AntigravityUsageProvider: UsageProviderService {
    static let shared = AntigravityUsageProvider()
    let provider: Provider = .antigravity
    private let service: AntigravityCLIService

    init(service: AntigravityCLIService? = nil) { self.service = service ?? AntigravityCLIService.shared }

    func hasCredentials(for profile: Profile) -> Bool {
        service.executable(configuredPath: profile.antigravityConfiguration.executablePath) != nil
    }

    func fetchUsage(for profile: Profile) async throws -> ClaudeUsage {
        try await fetchResult(for: profile, active: false).usage
    }

    func fetchResult(for profile: Profile, active: Bool) async throws -> UsageProviderResult {
        let snapshot = try await service.fetchUsage(configuredPath: profile.antigravityConfiguration.executablePath)
        return UsageProviderResult(usage: snapshot.sharedUsage(configuration: profile.antigravityConfiguration),
            projectUsage: { snapshot.sharedUsage(configuration: $0.antigravityConfiguration) })
    }
}
