import ReplayKit
import RemoteCareKit
import SwiftUI

@main
struct RemoteCareAgentApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

final class AgentModel: ObservableObject {
    let config = AgentConfig()
    lazy var client: AgentClient = {
        let c = AgentClient(config: config, role: .app)
        c.onStatus = { [weak self] s in self?.status = s }
        return c
    }()
    @Published var status = "Stopped"
    @Published var connected = false

    func toggle() {
        if connected { client.stop() } else { client.start() }
        connected.toggle()
    }
}

/// Wraps the system broadcast picker; the user starts/stops screen sharing with it.
struct BroadcastPicker: UIViewRepresentable {
    /// Bundle id of the Broadcast Upload Extension target (see project.yml).
    static let extensionBundleId = "com.example.remotecare.agent.broadcast"

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let v = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 60, height: 60))
        v.preferredExtension = Self.extensionBundleId
        v.showsMicrophoneButton = false
        return v
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}

struct ContentView: View {
    @StateObject private var model = AgentModel()
    @State private var code = ""
    @State private var name = ""
    @State private var message = ""

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Status")) {
                    Text(model.status)
                    Button(model.connected ? "Disconnect" : "Connect") { model.toggle() }
                        .disabled(!model.config.isConfigured)
                }
                Section(header: Text("Enrollment"),
                        footer: Text(model.config.isConfigured ? "Console: \(model.config.server)" : "Not enrolled")) {
                    TextField("Paste enrollment code (RC1-...)", text: $code)
                        .autocapitalization(.none).disableAutocorrection(true)
                    TextField("Device name", text: $name)
                    Button("Save") {
                        do {
                            if !code.isEmpty { try model.config.apply(enrollmentCode: code) }
                            if !name.isEmpty { model.config.name = name }
                            code = ""
                            message = "Saved"
                        } catch {
                            message = error.localizedDescription
                        }
                    }
                    if !message.isEmpty { Text(message).font(.footnote) }
                }
                Section(header: Text("Share my screen"),
                        footer: Text("Tap the button and choose 'Start Broadcast'. Your support team can then VIEW "
                                     + "your screen. Stop at any time from here or from Control Center. "
                                     + "iOS does not allow remote control.")) {
                    HStack {
                        BroadcastPicker().frame(width: 60, height: 60)
                        Text("Start / stop screen sharing")
                    }
                }
                Section(header: Text("Files")) {
                    Text("Put files you want to share in Files > On My iPhone > RemoteCare. "
                         + "Support can only see that folder.")
                        .font(.footnote)
                }
            }
            .navigationTitle("RemoteCare")
            .onAppear { name = model.config.name }
        }
    }
}
