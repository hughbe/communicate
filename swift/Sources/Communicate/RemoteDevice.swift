/// The device at the other end of a connection.
public struct RemoteDevice: Sendable, Hashable {
    /// The name the device gave, on one line and cut to 64 characters so that it is safe to show.
    /// Any device can claim any name.
    public let name: String
    /// The public key that the device proved to have.
    public let identity: PublicIdentity

    /// Creates a description of a device, for example for a preview.
    public init(name: String, identity: PublicIdentity) {
        self.name = safeDeviceName(name)
        self.identity = identity
    }
}

/// `name` without line breaks or invisible characters, cut to 64 characters. A device can send any
/// text as its name.
func safeDeviceName(_ name: String) -> String {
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
