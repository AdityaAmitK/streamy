import SwiftUI
#if os(macOS)
import AppKit
#endif

// Shared by the Mac and iOS apps (listed explicitly in ios/project.yml).

/// "Play On": sends the title to another device signed in to the same account. The Mac opens it in Streamy; an iPhone
/// or iPad opens it in that service's app. Hidden until another device has signed in.
struct PlayOnDeviceMenu: View {
    let title: String
    let url: URL
    private var devices: [StreamyDevice] { DeviceDirectory.shared.others }

    var body: some View {
        if !devices.isEmpty {
            Menu("Play On", systemImage: "arrow.up.forward.app") {
                ForEach(devices) { device in
                    Button(device.name, systemImage: device.symbol) { send(to: device) }
                }
            }
        }
    }

    private func send(to device: StreamyDevice) {
        Task {
            do { try await PlayRequests.send(title: title, url: url, to: device) }
            catch {
                #if os(macOS)
                let alert = NSAlert()
                alert.messageText = "Couldn’t send to \(device.name)"
                alert.informativeText = error.localizedDescription
                alert.runModal()
                #else
                AccountSync.log.error("Play On failed: \(error.localizedDescription, privacy: .public)")
                #endif
            }
        }
    }
}
