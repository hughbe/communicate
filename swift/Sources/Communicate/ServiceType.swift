import Foundation

/// A Bonjour service type that identifies the communicators of one app, such as `_myapp._tcp`.
///
/// Communicators only find and connect to peers that use the same service type. On iOS and
/// visionOS, list the type under `NSBonjourServices` in the app's Info.plist and add an
/// `NSLocalNetworkUsageDescription`.
public struct ServiceType: Sendable, Hashable, ExpressibleByStringLiteral, CustomStringConvertible {
    /// The service name without the leading underscore or the transport, such as `myapp`.
    public var name: String
    /// The Bonjour domain, or `nil` for the default domains (normally `local.`).
    public var domain: String?

    /// Creates a service type.
    ///
    /// - Parameters:
    ///   - name: Either a bare name such as `myapp`, or a full type such as `_myapp._tcp`.
    ///     A trailing domain or dot is ignored.
    ///   - domain: The Bonjour domain, or `nil` for the default domains.
    public init(_ name: String, domain: String? = nil) {
        var trimmed = name
        if trimmed.hasPrefix("_") { trimmed.removeFirst() }
        if let range = trimmed.range(of: "._tcp") {
            trimmed = String(trimmed[..<range.lowerBound])
        }
        self.name = trimmed
        self.domain = domain
    }

    /// Creates a service type from a string literal, in either form that ``init(_:domain:)``
    /// accepts.
    public init(stringLiteral value: String) {
        self.init(value)
    }

    /// The type string Bonjour uses, such as `_myapp._tcp`.
    public var bonjourType: String {
        "_\(name)._tcp"
    }

    /// The Bonjour type, such as `_myapp._tcp`.
    public var description: String {
        bonjourType
    }
}
