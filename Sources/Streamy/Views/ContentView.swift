import AppKit
import SwiftUI
import WebKit

struct ContentView: View {
    let store: WebViewStore
    let favorites: FavoritesStore

    @AppStorage("lastSelectedService") private var lastSelectedService = StreamingService.netflix.rawValue
    @AppStorage("defaultStartService") private var defaultStartService = "home"
    @AppStorage("serviceOrder") private var serviceOrder = ""
    @AppStorage("visibleServices") private var visibleServices = StreamingService.allCases.map(\.rawValue).joined(separator: ",")
    @State private var focusMode = false
    @State private var columnVisibility = NavigationSplitViewVisibility.all

    private var servicesInSidebar: [StreamingService] {
        let values = Set(visibleServices.split(separator: ",").map(String.init))
        return StreamingService.ordered(serviceOrder).filter { values.contains($0.rawValue) }
    }

    var body: some View {
        Group {
            if focusMode {
                detail
            } else {
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    sidebar
                } detail: {
                    detail
                }
                .navigationSplitViewStyle(.balanced)
            }
        }
        .toolbar(.hidden, for: .windowToolbar)
        .background(.windowBackground)
        .onAppear {
            if defaultStartService == "home" { store.showHome() } else { store.restoreSelection(from: defaultStartService) }
            if !store.showsHome, !servicesInSidebar.contains(store.selectedService), let first = servicesInSidebar.first {
                store.select(first)
            }
        }
        .onChange(of: store.selectedService) { _, newValue in lastSelectedService = newValue.rawValue }
        .onReceive(NotificationCenter.default.publisher(for: .streamyShowWatchlist)) { _ in store.showWatchlist() }
        .onChange(of: visibleServices) { _, _ in
            if !servicesInSidebar.contains(store.selectedService), let first = servicesInSidebar.first { store.select(first) }
        }
        .background {
            Button("") { columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly }
                .keyboardShortcut("s", modifiers: .command)
                .hidden()
            Button("") { focusMode.toggle() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .hidden()
        }
    }

    private var sidebar: some View {
        List(selection: sidebarSelection) {
            Section("Services") {
                ForEach(servicesInSidebar) { service in
                    let controller = store.controller(for: service)
                    HStack(spacing: 9) {
                        ServiceBadge(service: service, size: 25)
                        Text(service.displayName)
                        Spacer(minLength: 2)
                        if controller.isLoading {
                            ProgressView().controlSize(.small).scaleEffect(0.7).accessibilityLabel("Loading \(service.displayName)")
                        }
                        if let index = StreamingService.ordered(serviceOrder).firstIndex(of: service), index < 9 {
                            Text("⌘\(index + 1)").font(.caption2.monospaced()).foregroundStyle(.tertiary)
                        }
                    }
                    .tag(AppSection.service(service))
                }
                .onMove { source, destination in
                    var visible = servicesInSidebar
                    visible.move(fromOffsets: source, toOffset: destination)
                    let hidden = StreamingService.ordered(serviceOrder).filter { !visible.contains($0) }
                    serviceOrder = (visible + hidden).map(\.rawValue).joined(separator: ",")
                }
            }
            Section("Library") {
                Label("Home", systemImage: "rectangle.grid.2x2.fill").tag(AppSection.home)
                HStack {
                    Label("Watchlist", systemImage: "bookmark.fill")
                    Spacer()
                    if !favorites.items.isEmpty {
                        Text(favorites.items.count, format: .number)
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(.quaternary, in: Capsule())
                    }
                }.tag(AppSection.watchlist)
            }
        }
        .listStyle(.sidebar)
        .padding(.top, 38)
        .navigationSplitViewColumnWidth(min: 185, ideal: 220, max: 280)
    }

    @ViewBuilder private var detail: some View {
        if store.showsWatchlist {
            WatchlistView(favorites: favorites) { item in store.open(item.url, in: item.service) }
        } else if store.showsHome {
            HomeDashboard(favorites: favorites, recents: store.recents, onOpenService: store.select, onOpenItem: { store.open($0.url, in: $0.service) })
        } else {
            let controller = store.selectedController
            WebViewContainer(webView: store.webView(for: store.selectedService))
                .id(store.selectedService)
                .ignoresSafeArea(edges: .top)
                .navigationTitle(controller.title)
        }
    }

    private var showingHome: Bool { store.showsHome }

    private var sidebarSelection: Binding<AppSection?> {
        Binding(get: { store.showsWatchlist ? .watchlist : (store.showsHome ? .home : .service(store.selectedService)) }, set: { section in
            guard let section else { return }
            store.show(section)
        })
    }
}

struct ServiceBadge: View {
    let service: StreamingService
    var size: CGFloat = 34
    var body: some View {
        Group {
            if let icon = service.iconImage {
                Image(nsImage: icon).resizable().aspectRatio(contentMode: .fill)
                    .frame(width: service == .jiohotstar && size > 48 ? size * 0.45 : size,
                           height: service == .jiohotstar && size > 48 ? size * 0.45 : size)
                    .frame(width: size, height: size)
                    .background(service.accentColor, in: RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 0.7))
                    .shadow(color: .black.opacity(size >= 64 ? 0.16 : 0.09), radius: size >= 64 ? 7 : 2, y: size >= 64 ? 3 : 1)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: size * 0.22, style: .continuous).fill(service.accentColor)
                    Image(systemName: service.symbolName).font(.system(size: size * 0.48, weight: .semibold)).foregroundStyle(.white)
                }.overlay(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous).strokeBorder(.white.opacity(0.2), lineWidth: 0.7))
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

private struct HomeDashboard: View {
    let favorites: FavoritesStore
    let recents: RecentsStore
    let onOpenService: (StreamingService) -> Void
    let onOpenItem: (FavoriteItem) -> Void
    @AppStorage("serviceOrder") private var serviceOrder = ""
    @AppStorage("visibleServices") private var visibleServices = StreamingService.allCases.map(\.rawValue).joined(separator: ",")
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoveredService: StreamingService?
    private var services: [StreamingService] {
        let visible = Set(visibleServices.split(separator: ",").map(String.init))
        return StreamingService.ordered(serviceOrder).filter { visible.contains($0.rawValue) }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 36) {
                if !services.isEmpty {
                    VStack(alignment: .leading, spacing: 22) {
                        Text("Services").font(.largeTitle.weight(.semibold))
                        ScrollView(.horizontal) {
                            HStack(alignment: .top, spacing: 25) {
                                ForEach(services) { service in
                                    Button { onOpenService(service) } label: {
                                        VStack(spacing: 11) {
                                            ServiceBadge(service: service, size: 104)
                                                .scaleEffect(hoveredService == service && !reduceMotion ? 1.045 : 1)
                                                .shadow(color: .black.opacity(hoveredService == service ? 0.14 : 0), radius: 12, y: 6)
                                            Text(service.displayName).font(.body).foregroundStyle(.primary).lineLimit(1)
                                        }.frame(width: 120)
                                    }.buttonStyle(.plain).onHover { inside in withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { hoveredService = inside ? service : nil } }
                                }
                            }.padding(.vertical, 8)
                        }.scrollIndicators(.hidden)
                    }
                }
                if !recents.items.isEmpty {
                    HomeCardSection(title: "Continue Watching") {
                        ForEach(recents.items.prefix(8)) { page in
                            Button { onOpenItem(FavoriteItem(id: UUID(), title: page.title, service: page.service, url: page.url, dateAdded: page.date)) } label: {
                                homeCard(title: page.title, service: page.service, date: page.date)
                            }.buttonStyle(.plain).contextMenu {
                                Button("Open", systemImage: "arrow.up.right") { onOpenService(page.service); onOpenItem(FavoriteItem(id: UUID(), title: page.title, service: page.service, url: page.url, dateAdded: page.date)) }
                                Button("Remove", systemImage: "trash", role: .destructive) { recents.remove(page) }
                            }
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text("Watchlist").font(.largeTitle.weight(.semibold))
                        Spacer()
                        Button("See All") { NotificationCenter.default.post(name: .streamyShowWatchlist, object: nil) }.buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                    if favorites.items.isEmpty {
                        Text("Pages you save will appear here.").font(.body).foregroundStyle(.secondary)
                    } else {
                        ScrollView(.horizontal) {
                            HStack(spacing: 14) {
                                ForEach(favorites.items.prefix(8)) { item in
                                    Button { onOpenItem(item) } label: { homeCard(title: item.title, service: item.service, date: item.dateAdded) }.buttonStyle(.plain)
                                }
                            }.padding(.vertical, 3)
                        }.scrollIndicators(.hidden)
                    }
                }
            }.padding(.horizontal, 34).padding(.top, 20).padding(.bottom, 32)
        }.background(.windowBackground).navigationTitle("Home")
    }

    private func homeCard(title: String, service: StreamingService, date: Date) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.quaternary.opacity(0.55))
                ServiceBadge(service: service, size: 28).padding(11)
            }.frame(height: 96)
            Text(title).font(.headline).lineLimit(2).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            Text(date, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
        }.padding(12).frame(width: 208, alignment: .leading).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

private struct HomeCardSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.largeTitle.weight(.semibold))
            ScrollView(.horizontal) { HStack(alignment: .top, spacing: 14) { content }.padding(.vertical, 3) }.scrollIndicators(.hidden)
        }
    }
}

extension Notification.Name { static let streamyShowWatchlist = Notification.Name("streamyShowWatchlist") }
