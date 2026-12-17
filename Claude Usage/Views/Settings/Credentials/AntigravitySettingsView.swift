import SwiftUI

@MainActor
struct AntigravitySettingsView: View {
    @StateObject private var manager = ProfileManager.shared
    /// Pools from the last reading, kept while a pool change refetches.
    @State private var knownPools: [(id: String, label: String)] = []

    var body: some View {
        if let profile = manager.activeProfile, profile.provider == .antigravity {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    SettingsPageHeader(title: "antigravity.title".localized, subtitle: "antigravity.subtitle".localized)
                    AntigravityConnectionEditor(profileID: profile.id)
                        .id(profile.id)
                    if !currentPools(profile).isEmpty {
                        SettingsSectionCard(title: "antigravity.pool".localized) {
                            Picker("antigravity.pool".localized, selection: Binding(
                                get: { profile.antigravityConfiguration.selectedPoolID ?? "" },
                                set: { selected in select(pool: selected.nilIfBlank, profileID: profile.id) }
                            )) {
                                Text("antigravity.pool.automatic".localized).tag("")
                                ForEach(currentPools(profile), id: \.id) { Text($0.label).tag($0.id) }
                            }
                            .labelsHidden()
                            Text("antigravity.pool.help".localized)
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if let usage = profile.claudeUsage {
                                Text(usage.lastUpdated.formatted(date: .abbreviated, time: .standard))
                                    .font(.caption).foregroundStyle(.secondary)
                            } else {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                }
                .padding()
            }
            .onAppear { remember(profile) }
            .onChangeCompat(of: profile.claudeUsage?.lastUpdated) { _ in remember(profile) }
        }
    }

    private func currentPools(_ profile: Profile) -> [(id: String, label: String)] {
        let pools = pools(in: profile.claudeUsage?.quotaWindows ?? [])
        return pools.isEmpty ? knownPools : pools
    }

    private func remember(_ profile: Profile) {
        let pools = pools(in: profile.claudeUsage?.quotaWindows ?? [])
        if !pools.isEmpty { knownPools = pools }
    }

    private func pools(in quotas: [UsageQuota]) -> [(id: String, label: String)] {
        var seen = Set<String>()
        return quotas.compactMap { quota in
            guard quota.role != .other, seen.insert(quota.bucketID).inserted else { return nil }
            return (quota.bucketID, quota.label)
        }
    }

    private func select(pool: String?, profileID: UUID) {
        guard var current = manager.profiles.first(where: { $0.id == profileID }) else { return }
        current.antigravityConfiguration.selectedPoolID = pool
        // The cached reading belongs to the previous pool; refetch rather
        // than let its reset times stand in for the new pool's.
        current.claudeUsage = nil
        if manager.updateProfile(current) {
            NotificationCenter.default.post(name: .credentialsChanged, object: nil)
        }
    }
}

@MainActor
struct AntigravitySetupView: View {
    let onDone: () -> Void
    let onBack: () -> Void
    @StateObject private var manager = ProfileManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            SettingsPageHeader(title: "antigravity.title".localized, subtitle: "antigravity.subtitle".localized)
            if let id = manager.activeProfile?.id {
                AntigravityConnectionEditor(profileID: id, onSaved: onDone).id(id)
            }
            Spacer()
            Button("common.back".localized, action: onBack)
        }
        .padding(32).frame(width: 580, height: 680)
    }
}

/// Finds `agy`, tests a quota read, and only then binds the profile to Antigravity.
@MainActor
private struct AntigravityConnectionEditor: View {
    let profileID: UUID
    var onSaved: () -> Void = {}
    @StateObject private var manager = ProfileManager.shared
    @State private var executablePath = ""
    @State private var detected: URL?
    @State private var version: AntigravityCLIVersion?
    @State private var errorMessage: String?
    @State private var busy = false
    @State private var operation: Task<Void, Never>?
    @State private var detection: Task<Void, Never>?

    private var profile: Profile? { manager.profiles.first { $0.id == profileID } }
    private let service = AntigravityCLIService.shared

    var body: some View {
        SettingsSectionCard(title: "antigravity.connection".localized) {
            VStack(alignment: .leading, spacing: 12) {
                if let detected {
                    Label(detected.path, systemImage: "checkmark.circle.fill")
                        .font(.caption).foregroundStyle(.green).textSelection(.enabled)
                    if let version {
                        Text("antigravity.version".localized(with: version.formatted))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Label("antigravity.error.not_found".localized, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                }
                DisclosureGroup("antigravity.path.options".localized) {
                    TextField("antigravity.path".localized, text: $executablePath)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(detect)
                }
                HStack {
                    Button("antigravity.test".localized, action: testAndSave)
                        .buttonStyle(.borderedProminent)
                        .disabled(detected == nil)
                    if busy { ProgressView().controlSize(.small) }
                }
                if let message = errorMessage ?? MenuBarManager.current?.providerErrors[profileID] {
                    Text(message).font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("antigravity.help".localized).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .disabled(busy)
        }
        .onAppear {
            executablePath = profile?.antigravityConfiguration.executablePath ?? ""
            detect()
        }
        .onChangeCompat(of: executablePath) { _ in detect() }
        .onDisappear { operation?.cancel(); detection?.cancel() }
    }

    private func detect() {
        let path = executablePath.nilIfBlank
        detected = service.executable(configuredPath: path)
        version = nil
        detection?.cancel()
        guard detected != nil else { return }
        detection = Task {
            let found = await service.version(configuredPath: path)
            if !Task.isCancelled, executablePath.nilIfBlank == path { version = found }
        }
    }

    private func testAndSave() {
        guard let original = profile else { return }
        let path = executablePath.nilIfBlank
        busy = true
        errorMessage = nil
        operation = Task {
            defer { busy = false }
            do {
                let snapshot = try await service.fetchUsage(configuredPath: path, forceRefresh: true)
                try Task.checkCancellation()
                guard var current = profile, current.id == original.id, current.provider == original.provider,
                      executablePath.nilIfBlank == path else { return }
                current.provider = .antigravity
                current.antigravityConfiguration.executablePath = path
                current.claudeUsage = snapshot.sharedUsage(configuration: current.antigravityConfiguration)
                guard manager.updateProfile(current) else {
                    errorMessage = manager.storageError
                    return
                }
                NotificationCenter.default.post(name: .credentialsChanged, object: nil)
                onSaved()
            } catch is CancellationError {} catch { errorMessage = error.localizedDescription }
        }
    }
}
