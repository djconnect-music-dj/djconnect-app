import Foundation

public protocol DJConnectTokenStore: Sendable {
    func loadToken() throws -> String?
    func saveToken(_ token: String) throws
    func clearToken() throws
}

public final class DJConnectInMemoryTokenStore: DJConnectTokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?

    public init(token: String? = nil) {
        self.token = token
    }

    public func loadToken() throws -> String? {
        lock.withLock { token }
    }

    public func saveToken(_ token: String) throws {
        lock.withLock {
            self.token = token
        }
    }

    public func clearToken() throws {
        lock.withLock {
            token = nil
        }
    }
}

public final class DJConnectUserDefaultsTokenStore: DJConnectTokenStore, @unchecked Sendable {
    private struct Recovery: Codable, Equatable {
        let scope: DJConnectPairRecoveryCredentialStage.Scope
        let generation: UUID
    }

    private struct ProtectedCredential: Codable, Equatable {
        let version: Int
        let token: String?
        let recovery: Recovery?
        var widgetOptInPending: Bool? = nil
    }

    private let defaults: UserDefaults
    private let key: String
    private let protectedStorage: (any RendezvousRepairStorage)?
    private let lock = NSLock()

    public convenience init(
        defaults: UserDefaults = .standard,
        key: String = "DJConnectDeviceToken",
        supportsWidgetPairRecovery: Bool = false
    ) {
        let storage = supportsWidgetPairRecovery ? RendezvousRepairKeychainStorage(
            service: RendezvousBuildProfile.storageNamespace + ".native-pair-recovery",
            account: "active-ordinary-pairing-v1",
            availableAfterFirstUnlock: true
        ) : nil
        self.init(defaults: defaults, key: key, protectedStorage: storage)
    }

    init(defaults: UserDefaults, key: String, protectedStorage: (any RendezvousRepairStorage)?) {
        self.defaults = defaults
        self.key = key
        self.protectedStorage = protectedStorage
    }

    public func loadToken() throws -> String? {
        try lock.withLock {
            if let protected = try readProtected() { return protected.token }
            return defaults.string(forKey: key)
        }
    }

    public func saveToken(_ token: String) throws {
        try lock.withLock {
            if try readProtected() != nil {
                try persist(.init(version: 1, token: token, recovery: nil))
            } else {
                defaults.set(token, forKey: key)
            }
        }
    }

    public func clearToken() throws {
        try lock.withLock {
            if try readProtected() != nil {
                try persist(.init(version: 1, token: nil, recovery: nil))
            }
            defaults.removeObject(forKey: key)
        }
    }

    public var supportsWidgetPairRecovery: Bool { protectedStorage != nil }

    /// The old credential is compared under the same lock as normal app writes.
    /// After promotion, ordinary requests read the device-only Keychain item.
    func promoteWidgetPairRecovery(
        scope: DJConnectPairRecoveryCredentialStage.Scope,
        generation: UUID,
        replacement: String,
        replacing original: String
    ) throws {
        try lock.withLock {
            guard protectedStorage != nil, scope.isValid,
                  DJConnectPairRecoveryCredentialStage.Scope.isGeneration(generation),
                  generation != scope.originalGeneration, !original.isEmpty
            else { throw DJConnectPairRecoveryCredentialStage.Failure.invalidData }
            let desired = ProtectedCredential(version: 1, token: replacement,
                recovery: Recovery(scope: scope, generation: generation), widgetOptInPending: true)
            let current = try readProtected()
            if current?.token != desired.token || current?.recovery != desired.recovery {
                let active = current == nil ? defaults.string(forKey: key) : current?.token
                guard active == original, original != replacement else {
                    throw DJConnectPairRecoveryCredentialStage.Failure.differentOperation
                }
                try persist(desired)
            }
            defaults.removeObject(forKey: key)
        }
    }

    func activeWidgetPairRecoveryGeneration(scope: DJConnectPairRecoveryCredentialStage.Scope) throws -> UUID? {
        try lock.withLock {
            guard let protected = try readProtected(), protected.token != nil,
                  let recovery = protected.recovery, recovery.scope == scope else { return nil }
            return recovery.generation
        }
    }

    public var recoveredWidgetNeedsOptIn: Bool {
        lock.withLock {
            do { return try readProtected()?.widgetOptInPending == true }
            catch { return protectedStorage != nil }
        }
    }

    public func allowRecoveredWidgetOptIn() throws {
        try lock.withLock {
            guard var current = try readProtected(), current.widgetOptInPending == true else { return }
            current.widgetOptInPending = false
            try persist(current)
        }
    }

    private func readProtected() throws -> ProtectedCredential? {
        guard let bytes = try protectedStorage?.read() else { return nil }
        guard bytes.count <= 8192,
              let decoded = try? JSONDecoder().decode(ProtectedCredential.self, from: bytes),
              decoded.version == 1
        else { throw DJConnectPairRecoveryCredentialStage.Failure.invalidData }
        return decoded
    }

    private func persist(_ credential: ProtectedCredential) throws {
        guard let protectedStorage else { throw DJConnectPairRecoveryCredentialStage.Failure.unavailable }
        let bytes = try JSONEncoder().encode(credential)
        guard bytes.count <= 8192 else { throw DJConnectPairRecoveryCredentialStage.Failure.invalidData }
        try protectedStorage.write(bytes)
        guard try readProtected() == credential else { throw DJConnectPairRecoveryCredentialStage.Failure.unavailable }
    }
}
