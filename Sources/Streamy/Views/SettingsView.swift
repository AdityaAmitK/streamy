import SwiftUI
import WebKit

struct SettingsView: View {
    @AppStorage("defaultStartService") private var defaultStartService = "home"
    @AppStorage("visibleServices") private var visibleServices = StreamingService.allCases.map(\.rawValue).joined(separator: ",")
    @State private var pendingClear: StreamingService?
    @State private var clearMessage: String?

    private var visibleSet: Set<String> { Set(visibleServices.split(separator: ",").map(String.init)) }

    var body: some View {
        Form {
            Section("On launch") {
                Picker("Open on launch", selection: $defaultStartService) {
                    Text("Home").tag("home")
                    ForEach(StreamingService.allCases) { service in Text(service.displayName).tag(service.rawValue) }
                }
            }
            Section("Sidebar") {
                ForEach(StreamingService.allCases) { service in
                    Toggle(service.displayName, isOn: Binding(
                        get: { visibleSet.contains(service.rawValue) },
                        set: { enabled in
                            var values = visibleSet
                            if enabled { values.insert(service.rawValue) } else if values.count > 1 { values.remove(service.rawValue) }
                            visibleServices = StreamingService.allCases.filter { values.contains($0.rawValue) }.map(\.rawValue).joined(separator: ",")
                        }
                    ))
                }
            }
            Section("Website data") {
                ForEach(StreamingService.allCases) { service in
                    HStack {
                        ServiceBadge(service: service, size: 25)
                        Text(service.displayName)
                        Spacer()
                        Button("Clear Data…") { pendingClear = service }
                    }
                }
                if let clearMessage { Text(clearMessage).font(.caption).foregroundStyle(.secondary) }
                Text("This signs you out and removes cookies and cached website data for the selected service.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 490, height: 560)
        .confirmationDialog("Clear website data?", isPresented: Binding(get: { pendingClear != nil }, set: { if !$0 { pendingClear = nil } }), titleVisibility: .visible, presenting: pendingClear) { service in
            Button("Clear \(service.displayName) Data", role: .destructive) { clearWebsiteData(for: service) }
            Button("Cancel", role: .cancel) { }
        } message: { service in
            Text("Cookies and cached data for \(service.displayName) will be removed. You may need to sign in again.")
        }
    }

    private func clearWebsiteData(for service: StreamingService) {
        let store = WKWebsiteDataStore.default()
        store.fetchDataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes()) { records in
            let targets = records.filter { record in
                service.allowedHostSuffixes.contains { suffix in
                    record.displayName == suffix || record.displayName.hasSuffix("." + suffix)
                }
            }
            store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: targets) {
                Task { @MainActor in clearMessage = "Website data cleared for \(service.displayName)." }
            }
        }
    }
}
