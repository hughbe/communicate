import Foundation
import Observation

/// A device that this one has paired with.
public struct TrustedDevice: Codable, Sendable, Hashable, Identifiable {
    /// The public key that the device proves to have each time it connects.
    public var identity: PublicIdentity
    /// The name the device gave the last time it connected, made safe to show.
    public var name: String
    /// When the devices last paired with a code.
    public var pairedAt: Date
    /// When the device was last recognized.
    public var lastConnectedAt: Date?

    /// The device's identity. A device that makes a new ``DeviceIdentity`` counts as another device.
    public var id: PublicIdentity { identity }

    /// Creates a record of a device.
    public init(identity: PublicIdentity, name: String, pairedAt: Date = .now, lastConnectedAt: Date? = nil) {
        self.identity = identity
        self.name = name
        self.pairedAt = pairedAt
        self.lastConnectedAt = lastConnectedAt
    }
}

/// The devices that this one has paired with. They can connect again without a code.
///
/// ``PairingHost/admit(_:)`` and ``Connection/pair(using:code:)`` read the list and add to it. Show
/// ``all`` to the user and let them remove devices with ``remove(_:)``.
///
/// The list holds public keys and names, which aren't secret, so it is kept in the app's settings
/// and not in the keychain.
@Observable
@MainActor
public final class TrustedDevices {
    /// Every trusted device, in the order they were paired.
    public private(set) var all: [TrustedDevice]

    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let key: String

    /// Creates a list that is saved in `defaults` under `key`.
    ///
    /// - Parameters:
    ///   - defaults: Where to save the list. Pass `nil` to keep it only in memory.
    ///   - key: The name of the setting. Use a different one for each list.
    public init(defaults: UserDefaults? = .standard, key: String = "trustedDevices") {
        self.defaults = defaults
        self.key = key
        all = defaults?.data(forKey: key)
            .flatMap { try? JSONDecoder().decode([TrustedDevice].self, from: $0) } ?? []
    }

    /// Whether the device with this identity is trusted.
    public func contains(_ identity: PublicIdentity) -> Bool {
        all.contains { $0.identity == identity }
    }

    /// Stops trusting a device, which must then pair again. A connection that is already open
    /// stays open, so close it too.
    public func remove(_ device: TrustedDevice) {
        all.removeAll { $0.identity == device.identity }
        save()
    }

    /// Trusts a device, replacing what was saved about it before.
    ///
    /// Pairing calls this for you. Call it only if you have checked in some other way whose device
    /// has this identity.
    @discardableResult
    public func add(_ device: TrustedDevice) -> TrustedDevice {
        all.removeAll { $0.identity == device.identity }
        all.append(device)
        save()
        return device
    }

    /// Notes that a trusted device connected, and the name it gave. Returns `nil` if the device
    /// isn't trusted.
    func recognize(_ device: Connection.RemoteDevice) -> TrustedDevice? {
        guard let index = all.firstIndex(where: { $0.identity == device.identity }) else { return nil }
        all[index].name = device.displayName
        all[index].lastConnectedAt = .now
        save()
        return all[index]
    }

    /// Trusts a device whose code was right.
    func trust(_ device: Connection.RemoteDevice) -> TrustedDevice {
        add(TrustedDevice(identity: device.identity, name: device.displayName, lastConnectedAt: .now))
    }

    private func save() {
        defaults?.set(try? JSONEncoder().encode(all), forKey: key)
    }
}

extension Connection.RemoteDevice {
    /// The name on one line and cut to 64 characters. A device can send any text as its name, so
    /// show this and not ``name``.
    public var displayName: String {
        let visible = name.unicodeScalars.map { scalar -> Character in
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: " "
            // Characters that reverse the direction of text can disguise a name. The joiner that
            // some emoji need is in the same category.
            case .format where scalar != "\u{200D}": " "
            default: Character(scalar)
            }
        }
        // Joining the scalars again puts combined characters back together.
        let words = visible.map(String.init).joined().split(separator: " ")
        let shown = String(words.joined(separator: " ").prefix(64))
        return shown.isEmpty ? "Unnamed device" : shown
    }
}
