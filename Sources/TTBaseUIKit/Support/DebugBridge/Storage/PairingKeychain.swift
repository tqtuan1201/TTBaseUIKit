//
//  PairingKeychain.swift
//  TTBaseUIKit — DebugBridge 3.0
//
//  Pairing secrets per `macId` and the device's own `deviceId` (PROTOCOL.md §6.1, §6.4).
//  Items are `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (AC-26): never synced,
//  never in backups, readable in the background once the device was unlocked after boot.
//
//  EC-14: before the first unlock after boot the Keychain answers
//  `errSecInteractionNotAllowed`. The store then keeps what it has in RAM and writes it
//  out on a later call once the Keychain answers again, so a USB handshake still works.
//
//  Thread-safe (one lock). Never blocks on the network.
//

#if canImport(UIKit) && !os(watchOS)
import Foundation
import Security

// MARK: - Backend

/// The few Keychain calls the store needs. A protocol so tests can fake "locked" (EC-14).
protocol KeychainBackend: AnyObject {
    /// `nil` = no such item.
    func read(service: String, account: String) throws -> Data?
    /// Adds or replaces.
    func write(_ data: Data, service: String, account: String) throws
    func delete(service: String, account: String) throws
    /// account → data for every item of `service`.
    func all(service: String) throws -> [String: Data]
}

enum KeychainFailure: Error, Equatable {
    /// Locked since boot (`errSecInteractionNotAllowed`) or no Keychain access at all
    /// (`errSecMissingEntitlement` in a host-less test bundle). Use RAM, retry later.
    case unavailable(OSStatus)
    case failed(OSStatus)

    init(_ status: OSStatus) {
        switch status {
        case errSecInteractionNotAllowed, errSecMissingEntitlement, errSecNotAvailable:
            self = .unavailable(status)
        default:
            self = .failed(status)
        }
    }
}

/// `SecItem*` on generic passwords.
final class SystemKeychain: KeychainBackend {
    static let shared = SystemKeychain()

    private func base(_ service: String, _ account: String?) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        if let account { q[kSecAttrAccount as String] = account }
        return q
    }

    func read(service: String, account: String) throws -> Data? {
        var q = base(service, account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainFailure(status) }
        return out as? Data
    }

    func write(_ data: Data, service: String, account: String) throws {
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(base(service, account) as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var add = base(service, account)
            attrs.forEach { add[$0.key] = $0.value }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainFailure(status) }
    }

    func delete(service: String, account: String) throws {
        let status = SecItemDelete(base(service, account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainFailure(status) }
    }

    func all(service: String) throws -> [String: Data] {
        var q = base(service, nil)
        q[kSecReturnData as String] = true
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return [:] }
        guard status == errSecSuccess else { throw KeychainFailure(status) }
        var result: [String: Data] = [:]
        for item in (out as? [[String: Any]]) ?? [] {
            if let account = item[kSecAttrAccount as String] as? String, let data = item[kSecValueData as String] as? Data {
                result[account] = data
            }
        }
        return result
    }
}

/// Dictionary-backed Keychain for tests. `isAvailable = false` behaves like a device
/// that was not unlocked since boot (EC-14).
final class MemoryKeychain: KeychainBackend {
    private let lock = NSLock()
    private var items: [String: [String: Data]] = [:]
    private var _available = true

    init(available: Bool = true) { _available = available }

    var isAvailable: Bool {
        get { lock.locked { _available } }
        set { lock.locked { _available = newValue } }
    }

    /// What is actually "on disk", bypassing availability.
    func stored(service: String) -> [String: Data] { lock.locked { items[service] ?? [:] } }

    private func check() throws {
        guard _available else { throw KeychainFailure.unavailable(errSecInteractionNotAllowed) }
    }

    func read(service: String, account: String) throws -> Data? {
        try lock.locked { try check(); return items[service]?[account] }
    }

    func write(_ data: Data, service: String, account: String) throws {
        try lock.locked { try check(); items[service, default: [:]][account] = data }
    }

    func delete(service: String, account: String) throws {
        try lock.locked { try check(); items[service]?[account] = nil }
    }

    func all(service: String) throws -> [String: Data] {
        try lock.locked { try check(); return items[service] ?? [:] }
    }
}

// MARK: - Store

/// Secrets per `macId` + `deviceId`, with the RAM fallback of EC-14.
final class PairingStore: @unchecked Sendable {
    static let pairingService = "vn.ttbase.debugbridge.pairing"
    static let deviceService = "vn.ttbase.debugbridge.device"
    static let deviceAccount = "deviceId"

    struct Entry: Codable, Equatable {
        var macId: UUID
        var macName: String
        var secret: Data
        /// Unix ms (Date's `==` is ambiguous in this module).
        var pairedAtMs: Int64
        /// True once this Mac was paired by QR (B9): only then may it reach the device over
        /// LAN (PROTOCOL.md §2). Optional so entries written before B9 still decode.
        var viaQR: Bool?
        /// Relay address carried in the QR (`r=`), if any (§8).
        var relay: URL?

        var isQRPaired: Bool { viaQR == true }

        var pairedMac: TTDebugBridge.PairedMac {
            TTDebugBridge.PairedMac(macId: macId, macName: macName,
                                    pairedAt: Date(timeIntervalSince1970: TimeInterval(pairedAtMs) / 1000))
        }
    }

    private enum Pending: Equatable {
        case save(Entry)
        case remove(UUID)
    }

    private let backend: KeychainBackend
    private let lock = NSLock()
    /// Mirror of the Keychain plus not-yet-written changes.
    private var cache: [UUID: Entry] = [:]
    private var loaded = false
    /// Changes the Keychain refused (locked); replayed on the next call that finds it open.
    private var pending: [UUID: Pending] = [:]
    private var _deviceId: UUID?
    private var deviceIdPersisted = false

    init(backend: KeychainBackend = SystemKeychain.shared) {
        self.backend = backend
    }

    /// The store the bridge uses in an app.
    static let shared = PairingStore()

    // MARK: Pairing

    func entry(for macId: UUID) -> Entry? {
        lock.locked { syncLocked(); return cache[macId] }
    }

    func secret(for macId: UUID) -> Data? { entry(for: macId)?.secret }

    /// Saves (or replaces) the secret for a Mac. Always succeeds: if the Keychain is not
    /// readable yet the entry lives in RAM until it is (EC-14).
    /// - Parameters:
    ///   - viaQR: a QR pairing. A later USB re-pair (`false`) keeps the QR mark and relay of
    ///     the entry it replaces, so plugging the cable in does not switch LAN off.
    ///   - relay: the QR's relay address; `nil` from QR clears an old one.
    @discardableResult
    func save(secret: Data, macId: UUID, macName: String, now: Date = Date(),
              viaQR: Bool = false, relay: URL? = nil) -> Entry {
        lock.locked {
            syncLocked()
            let old = cache[macId]
            var entry = Entry(macId: macId, macName: macName, secret: secret, pairedAtMs: Wire.nowMs(now))
            if viaQR {
                entry.viaQR = true
                entry.relay = relay
            } else {
                entry.viaQR = old?.viaQR
                entry.relay = old?.relay
            }
            cache[macId] = entry
            pending[macId] = .save(entry)
            flushLocked()
            return entry
        }
    }

    func remove(macId: UUID) {
        lock.locked {
            syncLocked()
            cache[macId] = nil
            pending[macId] = .remove(macId)
            flushLocked()
        }
    }

    var entries: [Entry] {
        lock.locked {
            syncLocked()
            return cache.values.sorted { $0.pairedAtMs < $1.pairedAtMs }
        }
    }

    /// Entries still only in RAM (tests, diagnostics).
    var pendingCount: Int { lock.locked { pending.count } }

    /// Writes out RAM-only changes if the Keychain is open now.
    func flush() { lock.locked { syncLocked(); flushLocked() } }

    // MARK: Device id

    /// Generated once and kept in the Keychain (not `identifierForVendor`, PROTOCOL.md §6.1).
    /// While the Keychain is locked a RAM id is used; once it opens, an id already stored
    /// there wins so the Mac keeps seeing the same device.
    var deviceId: UUID {
        lock.locked {
            if let id = _deviceId, deviceIdPersisted { return id }
            do {
                if let data = try backend.read(service: Self.deviceService, account: Self.deviceAccount),
                   let s = String(data: data, encoding: .utf8), let id = UUID(uuidString: s) {
                    _deviceId = id
                    deviceIdPersisted = true
                    return id
                }
                let id = _deviceId ?? UUID()
                try backend.write(Data(id.uuidString.utf8), service: Self.deviceService, account: Self.deviceAccount)
                _deviceId = id
                deviceIdPersisted = true
                return id
            } catch {
                let id = _deviceId ?? UUID()
                _deviceId = id
                return id
            }
        }
    }

    // MARK: Tests

    /// Removes everything this store wrote. Tests only.
    func removeAllForTesting() {
        lock.locked {
            for (account, _) in (try? backend.all(service: Self.pairingService)) ?? [:] {
                try? backend.delete(service: Self.pairingService, account: account)
            }
            try? backend.delete(service: Self.deviceService, account: Self.deviceAccount)
            cache = [:]
            pending = [:]
            loaded = false
            _deviceId = nil
            deviceIdPersisted = false
        }
    }

    // MARK: Private (lock held)

    /// Loads the Keychain once it can be read; RAM entries (pending) win over stored ones.
    private func syncLocked() {
        guard !loaded else { return }
        guard let stored = try? backend.all(service: Self.pairingService) else { return }
        var merged: [UUID: Entry] = [:]
        for (_, data) in stored {
            if let e = try? Wire.decoder.decode(Entry.self, from: data) { merged[e.macId] = e }
        }
        for (macId, change) in pending {
            switch change {
            case .save(let e): merged[macId] = e
            case .remove: merged[macId] = nil
            }
        }
        cache = merged
        loaded = true
    }

    private func flushLocked() {
        for (macId, change) in pending {
            do {
                switch change {
                case .save(let e):
                    try backend.write(try Wire.encode(e), service: Self.pairingService, account: macId.uuidString)
                case .remove:
                    try backend.delete(service: Self.pairingService, account: macId.uuidString)
                }
                pending[macId] = nil
            } catch {
                return // still locked; keep the rest for later
            }
        }
    }
}
#endif
