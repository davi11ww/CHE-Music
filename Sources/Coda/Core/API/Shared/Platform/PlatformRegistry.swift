import Foundation

/// The one place that maps a `MusicProvider` to its adapter. Every platform
/// comes from an installed plugin, registered at run time. A platform nobody
/// serves answers with a placeholder that offers nothing (`UnavailablePlatform`),
/// so stored songs and accounts of an uninstalled platform stay readable.
enum PlatformRegistry {
    private final class Storage: @unchecked Sendable {
        let lock = NSLock()
        /// Plugin platforms, by id, in registration order.
        var registered: [MusicProvider: PlatformDescriptor] = [:]
        var order: [MusicProvider] = []
    }

    private static let storage = Storage()
    @MainActor private static var instances: [MusicProvider: any MusicPlatform] = [:]
    @MainActor private static var placeholders: [MusicProvider: UnavailablePlatform] = [:]

    /// Posted on the main actor whenever the set of platforms changes.
    static let didChange = Notification.Name("PlatformRegistry.didChange")

    @MainActor private static var changePostPending = false

    /// Eight plugins registering in the same second used to post (and
    /// invalidate every observer) once per registration, several times
    /// per source. Coalesce a burst into one post.
    @MainActor
    private static func postChange() {
        guard !changePostPending else { return }
        changePostPending = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            changePostPending = false
            NotificationCenter.default.post(name: didChange, object: nil)
        }
    }

    /// Every platform currently served by a plugin, in registration order.
    static var providers: [MusicProvider] {
        storage.lock.withLock { storage.order }
    }

    static func isServed(_ provider: MusicProvider) -> Bool {
        storage.lock.withLock { storage.registered[provider] != nil }
    }

    static func descriptor(for provider: MusicProvider) -> PlatformDescriptor {
        storage.lock.withLock {
            storage.registered[provider] ?? UnavailablePlatform.descriptor(for: provider)
        }
    }

    @MainActor
    static func platform(for provider: MusicProvider) -> any MusicPlatform {
        if let platform = instances[provider] { return platform }
        if let placeholder = placeholders[provider] { return placeholder }
        let placeholder = UnavailablePlatform(provider: provider)
        placeholders[provider] = placeholder
        return placeholder
    }

    /// Adds a plugin's platform, replacing any other with its id.
    @MainActor
    static func register(_ platform: any MusicPlatform) {
        let provider = platform.provider
        instances[provider] = platform
        storage.lock.withLock {
            if storage.registered[provider] == nil { storage.order.append(provider) }
            storage.registered[provider] = platform.descriptor
        }
        postChange()
    }

    /// Re-reads a registered platform's descriptor after its capabilities changed.
    @MainActor
    static func refresh(_ platform: any MusicPlatform) {
        let provider = platform.provider
        guard instances[provider] === platform else { return }
        storage.lock.withLock { storage.registered[provider] = platform.descriptor }
        postChange()
    }

    @MainActor
    static func unregister(_ provider: MusicProvider) {
        instances[provider] = nil
        storage.lock.withLock {
            storage.registered[provider] = nil
            storage.order.removeAll { $0 == provider }
        }
        postChange()
    }
}

extension MusicProvider {
    var descriptor: PlatformDescriptor { PlatformRegistry.descriptor(for: self) }
    var name: String { descriptor.name }
    var shortName: String { descriptor.shortName }
    /// Whether an installed plugin currently serves it.
    var isAvailable: Bool { PlatformRegistry.isServed(self) }
    @MainActor var platform: any MusicPlatform { PlatformRegistry.platform(for: self) }
}

/// A platform that no installed plugin serves: its stored songs and accounts
/// stay, it offers no feature, and it never signs in.
@MainActor
final class UnavailablePlatform: MusicPlatform {
    nonisolated let descriptor: PlatformDescriptor

    init(provider: MusicProvider) {
        descriptor = Self.descriptor(for: provider)
    }

    nonisolated static func descriptor(for provider: MusicProvider) -> PlatformDescriptor {
        PlatformDescriptor(provider: provider, name: provider.rawValue, shortName: provider.rawValue,
                           palette: [0x8E8E93, 0xAEAEB2, 0x636366, 0xC7C7CC], endpoints: [:])
    }

    var hasSession: Bool { false }
    func sessionUserID(among saved: [MusicAccount]) -> String { "" }
    var activeUserID: String { "" }
    var sessionCredentials: [String: String] { [:] }
    var sessionProfile: PlatformProfile? { nil }
    func restoreSession(_ account: MusicAccount) throws {}
    func clearSession() throws {}
    func identify(credentials: [String: String], nickname: String, readsProfile: Bool) async throws -> PlatformProfile {
        throw MusicProviderError.unsupported
    }
    func acceptsImported(_ account: MusicAccount) -> Bool { false }
    func validity(of account: MusicAccount) async throws -> MusicAccountValidity { throw MusicProviderError.unsupported }
    func membership(of account: MusicAccount) async throws -> (MusicMembership, PlatformProfile?) {
        throw MusicProviderError.unsupported
    }
}
