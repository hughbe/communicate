import Communicate
import CommunicateUI
import SwiftUI

/// A small app that hosts or joins other Communicate devices and exchanges text, photos,
/// videos, sound recordings and files with them.
///
/// To run it on an iPhone, iPad or Mac, open `swift/Demo/CommunicateDemo.xcodeproj` in Xcode.
@main
struct CommunicateDemoApp: App {
    @State private var session = CommunicationSession.demo()

    var body: some Scene {
        WindowGroup("Communicate") {
            ContentView(session: session)
                #if os(macOS)
                .frame(minWidth: 640, minHeight: 420)
                #endif
        }
    }
}

extension CommunicationSession {
    /// Big enough for long videos. Each message is held in memory.
    private static let maximumMessageSize = 2_000_000_000

    fileprivate static func demo() -> CommunicationSession {
        #if os(macOS)
        // Each run is a new device, so that two copies on one Mac can pair with each other.
        CommunicationSession(
            serviceType: "communicate-demo",
            identity: DeviceIdentity(),
            trustedDevices: TrustedDevices(defaults: nil),
            maximumMessageSize: maximumMessageSize
        )
        #else
        CommunicationSession(
            serviceType: "communicate-demo",
            name: UIDevice.current.name,
            // Without the keychain the demo still works, but other devices see a new device each time.
            identity: (try? DeviceIdentity.stored(in: "CommunicateDemo")) ?? DeviceIdentity(),
            trustedDevices: TrustedDevices(),
            maximumMessageSize: maximumMessageSize
        )
        #endif
    }
}
