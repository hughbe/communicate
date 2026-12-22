import Network

/// A communicator found on the local network.
public struct Peer: Sendable, Hashable, Identifiable, CustomStringConvertible {
    /// The name the peer published, such as the device name.
    public var name: String
    /// The Bonjour service type the peer published.
    public var serviceType: String
    /// The Bonjour domain the peer was found in.
    public var domain: String
    /// The key-value pairs the peer published in its TXT record.
    public var txtRecord: [String: String]
    /// The network endpoint to connect to.
    public var endpoint: NWEndpoint

    /// Creates a peer from its Bonjour details. ``Communicator/peers()`` creates peers for
    /// you; this initializer is for tests and previews.
    public init(name: String, serviceType: String, domain: String, txtRecord: [String: String] = [:], endpoint: NWEndpoint) {
        self.name = name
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
        "\(name).\(serviceType).\(domain)"
    }

    /// The peer's name.
    public var description: String {
        name
    }
}
