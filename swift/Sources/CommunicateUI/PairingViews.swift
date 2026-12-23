import Communicate
import SwiftUI

/// Asks for the code that another device is showing. ``SwiftUICore/View/pairingPrompt(_:)`` shows
/// it in a sheet.
public struct PairingCodeEntry: View {
    private let prompt: PairingPrompt
    private let request: CodeRequest
    @State private var code = ""
    @FocusState private var isFocused: Bool

    /// Creates a view that answers `request` with `prompt`.
    public init(prompt: PairingPrompt, request: CodeRequest) {
        self.prompt = prompt
        self.request = request
    }

    public var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "lock.shield")
                .font(.largeTitle)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(spacing: 8) {
                Text("Pair with \(request.device.name)")
                    .font(.headline)
                Text("Enter the code shown on the other device.")
                    .foregroundStyle(.secondary)
            }
            TextField("Code", text: $code)
                .font(.title.monospacedDigit())
                .multilineTextAlignment(.center)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 200)
                .focused($isFocused)
                .disabled(prompt.isChecking)
                #if os(iOS)
                // On an iPad, the number pad is a popover that covers part of this view.
                .keyboardType(UIDevice.current.userInterfaceIdiom == .pad ? .numbersAndPunctuation : .numberPad)
                #elseif os(visionOS)
                .keyboardType(.numberPad)
                #endif
                .onSubmit(submit)
                .onChange(of: code) {
                    let digits = String(Pairing.digits(in: code).prefix(Pairing.codeLength))
                    if digits != code { code = digits }
                    // Keyboards without a Return key have no other way to finish.
                    if digits.count == Pairing.codeLength { submit() }
                }
            Group {
                if prompt.isChecking {
                    ProgressView()
                        .controlSize(.small)
                } else if request.isRetry {
                    Text("That code wasn’t right. ^[\(request.attemptsLeft) try](inflect: true) left.")
                        .foregroundStyle(.red)
                }
            }
            .frame(minHeight: 24)
            HStack {
                Button("Cancel", role: .cancel) { prompt.cancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Pair", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(code.count < Pairing.codeLength)
            }
            .disabled(prompt.isChecking)
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .onAppear { isFocused = true }
        .onChange(of: request) {
            code = ""
            isFocused = true
        }
    }

    private func submit() {
        guard code.count == Pairing.codeLength else { return }
        prompt.submit(code)
    }
}

/// Shows the code for a device that wants to connect to this one.
/// ``SwiftUICore/View/pairingRequests(_:)`` shows it in a sheet.
public struct PairingCodeView: View {
    private let host: PairingHost
    private let request: PairingHost.Request

    /// Creates a view that shows the code of `request`, with a button that declines it.
    public init(host: PairingHost, request: PairingHost.Request) {
        self.host = host
        self.request = request
    }

    public var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 8) {
                Text("“\(request.device.name)” wants to connect")
                    .font(.headline)
                Text("To allow it, enter this code on that device.")
                    .foregroundStyle(.secondary)
            }
            Text(request.code)
                .font(.system(.largeTitle, design: .monospaced, weight: .semibold))
                .kerning(6)
                .textSelection(.enabled)
                // Otherwise the code is read out as one large number.
                .accessibilityLabel(request.code.map(String.init).joined(separator: " "))
            Button("Don’t Allow", role: .cancel) { host.decline(request) }
                .keyboardShortcut(.cancelAction)
        }
        .multilineTextAlignment(.center)
        .padding(24)
    }
}

extension View {
    /// Shows a sheet that asks for a code whenever `prompt` needs one.
    public func pairingPrompt(_ prompt: PairingPrompt) -> some View {
        sheet(isPresented: Binding(get: { prompt.request != nil }, set: { if !$0 { prompt.cancel() } })) {
            if let request = prompt.request {
                PairingCodeEntry(prompt: prompt, request: request)
                    .presentationDetents([.medium])
                    .interactiveDismissDisabled()
            }
        }
    }

    /// Shows a sheet with the code whenever a device asks `host` to pair.
    public func pairingRequests(_ host: PairingHost) -> some View {
        sheet(item: Binding(get: { host.requests.first }, set: { _ in })) { request in
            PairingCodeView(host: host, request: request)
                .presentationDetents([.medium])
                .interactiveDismissDisabled()
        }
    }

    /// Shows the sheets that `session` needs to pair devices.
    @ViewBuilder
    public func pairing(for session: CommunicationSession) -> some View {
        if let host = session.pairingHost {
            pairingPrompt(session.pairingPrompt)
                // A view shows only one of its own sheets at a time.
                .background { Color.clear.pairingRequests(host) }
        } else {
            self
        }
    }
}
