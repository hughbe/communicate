import Communicate
import CommunicateUI
import SwiftUI

/// A small app that hosts or joins other Communicate devices and exchanges text, photos,
/// videos, sound recordings and files with them.
///
/// On a Mac, run it with `swift run CommunicateDemo`. For an iPhone or iPad, or to use the camera and
/// microphone on a Mac, open `swift/Demo/CommunicateDemo.xcodeproj`, which builds the same files.
@main
struct CommunicateDemoApp: App {
    @State private var session = CommunicationSession.demo()

    init() {
        #if os(macOS)
        // `swift run` starts a bare executable, which macOS doesn't give a Dock icon or
        // keyboard focus unless it asks.
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate()
        #endif
    }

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
    fileprivate static func demo() -> CommunicationSession {
        #if os(macOS)
        // Each run is a new device, so that two copies on one Mac can pair with each other.
        CommunicationSession(serviceType: "communicate-demo", trustedDevices: TrustedDevices(defaults: nil))
        #else
        CommunicationSession(
            serviceType: "communicate-demo",
            name: UIDevice.current.name,
            // Without the keychain the demo still works, but other devices see a new device each time.
            identity: (try? DeviceIdentity.stored(in: "CommunicateDemo")) ?? DeviceIdentity(),
            trustedDevices: TrustedDevices()
        )
        #endif
    }
}
