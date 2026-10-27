import SwiftUI

struct SourcesView: View {
    let store: WebViewStore
    @AppStorage("visibleServices") private var visible = StreamingService.allCases.map(\.rawValue).joined(separator: ",")
    @AppStorage("serviceOrder") private var serviceOrder = ""
    @State private var editing: SourceDefinition?
    @State private var adding = false
    @Environment(\.dismiss) private var dismiss
    /// Same order as the sidebar and ⌘-number shortcuts.
    private var orderedServices: [StreamingService] { StreamingService.ordered(serviceOrder).filter { store.services.contains($0) } }
    private var visibleIDs: Set<String> { Set(visible.split(separator: ",").map(String.init)) }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) { Text("Sources").font(.title2.bold()); Text("Choose which services appear in the sidebar and on Home.").foregroundStyle(.secondary) }
                Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(24)
            List {
                Section {
                    ForEach(orderedServices) { service in
                        HStack(spacing: 12) {
                            ServiceBadge(service: service, size: 32)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(service.displayName).font(.headline)
                                Text(service.homeURL.host ?? "").font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let definition = service.definition { Button("Edit…") { editing = definition } }
                            Toggle("Show \(service.displayName)", isOn: Binding(get: { visibleIDs.contains(service.rawValue) }, set: { enabled in
                                var ids = visibleIDs
                                if enabled { ids.insert(service.rawValue) } else { ids.remove(service.rawValue) }
                                visible = store.services.filter { ids.contains($0.rawValue) }.map(\.rawValue).joined(separator: ",")
                            })).labelsHidden().toggleStyle(.switch).controlSize(.small)
                        }.padding(.vertical, 6)
                    }
                    .onMove { source, destination in
                        var order = orderedServices
                        order.move(fromOffsets: source, toOffset: destination)
                        serviceOrder = order.map(\.rawValue).joined(separator: ",")
                    }
                } footer: {
                    Text("Drag to reorder. The first nine sources get ⌘1–⌘9.").font(.callout).foregroundStyle(.secondary)
                }
            }.listStyle(.inset)
            HStack {
                Button { adding = true } label: { Label("Add Website…", systemImage: "plus") }
                Text("Each source keeps its own session and player.").font(.callout).foregroundStyle(.secondary)
            }.padding(24)
        }.frame(width: 560, height: 600)
            .sheet(isPresented: $adding) { SourceEditor(store: store, source: nil) }
            .sheet(item: $editing) { SourceEditor(store: store, source: $0) }
    }
}

private struct SourceEditor: View {
    let store: WebViewStore
    let source: SourceDefinition?
    @State private var name = ""
    @State private var website = ""
    @State private var search = ""
    @State private var domains = ""
    @State private var aliases = ""
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(source == nil ? "Add a Source" : "Edit Source").font(.title2.bold())
            Form {
                TextField("Name", text: $name)
                TextField("Website", text: $website, prompt: Text("https://www.example.com"))
                DisclosureGroup("Search and sign-in options") {
                    TextField("Search URL", text: $search, prompt: Text("https://example.com/search?q={query}"))
                    Text("Optional. Use {query} where the title should go.").font(.caption).foregroundStyle(.secondary)
                    TextField("Additional domains", text: $domains, prompt: Text("login.example.com"))
                    TextField("Catalog provider names", text: $aliases, prompt: Text("Name used in TMDB"))
                    Text("Separate multiple names or domains with commas.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            HStack { Spacer(); Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction); Button("Save", action: save).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction) }
        }.padding(24).frame(width: 520)
        .onAppear {
            guard let source else { return }
            name = source.name; website = source.url.absoluteString; search = source.searchTemplate
            domains = source.domains.filter { $0 != source.url.host?.replacingOccurrences(of: "www.", with: "") }.joined(separator: ", ")
            aliases = source.catalogNames.joined(separator: ", ")
        }
    }
    private func save() {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var address = website.trimmingCharacters(in: .whitespacesAndNewlines)
        if !address.contains("://") { address = "https://" + address }
        guard !cleanName.isEmpty, cleanName.count <= 60, let url = URL(string: address),
              url.scheme == "https", let host = url.host, host.contains("."), url.user == nil, url.password == nil else {
            error = "Enter a name and a valid HTTPS website without credentials."; return
        }
        let extras = domains.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty }
        guard extras.allSatisfy({ domain in
            domain.split(separator: ".").count >= 2 && domain.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
        }) else { error = "Use domain names such as login.example.com, without paths or https://."; return }
        let template = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !template.isEmpty {
            guard template.contains("{query}"), let searchURL = URL(string: template.replacingOccurrences(of: "{query}", with: "title")),
                  searchURL.scheme == "https", searchURL.user == nil, searchURL.password == nil,
                  let searchHost = searchURL.host, searchHost == host || extras.contains(searchHost) || searchHost.hasSuffix("." + host.replacingOccurrences(of: "www.", with: "")) else {
                error = "Use an HTTPS search URL on this website containing {query}."; return
            }
        }
        let duplicate = store.services.first { $0.rawValue != source?.id && ($0.displayName.caseInsensitiveCompare(cleanName) == .orderedSame || $0.owns(host: host)) }
        if let duplicate {
            if source == nil && duplicate.owns(host: host) { store.enableSource(duplicate); dismiss(); return }
            error = "\(duplicate.displayName) is already available in Your sources."; return
        }
        let definition = SourceDefinition(id: source?.id ?? "custom-\(UUID().uuidString.lowercased())", name: cleanName, url: url,
                                          domains: Array(Set([host.hasPrefix("www.") ? String(host.dropFirst(4)) : host] + extras)).sorted(),
                                          searchTemplate: template, catalogNames: aliases.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        do { try store.saveSource(definition); dismiss() }
        catch { self.error = "The source could not be saved: \(error.localizedDescription)" }
    }
}
