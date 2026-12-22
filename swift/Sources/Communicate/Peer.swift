import Network

/// A device that ``Communicator/browse()`` found on the local network.
public struct Peer: Sendable, Hashable, Identifiable, CustomStringConvertible {
    /// The name the peer published, such as the device name, made safe to show in the same way as
    /// ``RemoteDevice/name``.
    public let name: String
    /// The Bonjour service type the peer published.
    public let serviceType: String
    /// The Bonjour domain the peer was found in.
    public let domain: String
    /// The key-value pairs the peer published in its TXT record.
    public let txtRecord: [String: String]
    /// The network endpoint to connect to.
    public let endpoint: NWEndpoint
    /// The name exactly as it was published.
    private let publishedName: String

    /// Creates a peer from its Bonjour details. ``Communicator/browse()`` creates peers for
    /// you; this initializer is for tests and previews.
    public init(name: String, serviceType: String, domain: String, txtRecord: [String: String] = [:], endpoint: NWEndpoint) {
        self.name = safeDeviceName(name)
        publishedName = name
        self.serviceType = serviceType
        self.domain = domain
        self.txtRecord = txtRecord
        self.endpoint = endpoint
    }

    init(_ endpoint: Bonjour.Endpoint) {
        self.init(
            name: endpoint.name,
            serviceType: endpoint.type,
            domain: endpoint.domain,
            txtRecord: endpoint.txtRecord.dictionary,
            endpoint: endpoint.nwEndpoint
        )
    }

    /// Identifies the peer by its name, type and domain, which Bonjour keeps unique.
    public var id: String {
        "\(publishedName).\(serviceType).\(domain)"
    }

    /// The peer's name.
    public var description: String {
        name
    }
}
