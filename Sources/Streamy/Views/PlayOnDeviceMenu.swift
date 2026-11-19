import SwiftUI

/// "Play on iPhone/iPad" for a saved title: sends a notification to the chosen device, which opens the title in that
/// device's own streaming app when tapped. Hidden until a device running Streamy has synced in.
struct PlayOnDeviceMenu: View {
    let title: String
    let url: URL
    private var devices: [StreamyDevice] { DeviceDirectory.shared.devices.sorted { $0.lastSeen > $1.lastSeen } }

    var body: some View {
        if !devices.isEmpty {
            Menu("Play On", systemImage: "iphone.and.arrow.forward") {
                ForEach(devices) { device in
                    Button(device.name) {
                        Task {
                            do { try await PlayRequests.send(title: title, url: url, to: device) }
                            catch {
                                let alert = NSAlert()
                                alert.messageText = "Couldn't send to \(device.name)"
                                alert.informativeText = error.localizedDescription
                                alert.runModal()
                            }
                        }
                    }
                }
            }
        }
    }
}
