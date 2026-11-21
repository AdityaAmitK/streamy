import SwiftUI
import UIKit

/// Shared sizes, matching the Mac library pages, scaled for touch.
enum Layout {
    static let pageInset: CGFloat = 20
    static let sectionSpacing: CGFloat = 30
    static let wideCardWidth: CGFloat = 248
    static let posterWidth: CGFloat = 124
    static let maxContentWidth: CGFloat = 1200
}

/// The canvas behind every library page: darker than the system background in dark mode so artwork carries the
/// page, like the Mac app.
struct LibraryCanvas: View {
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        Rectangle().fill(Color(uiColor: .systemBackground))
            .overlay { if colorScheme == .dark { Color.black.opacity(0.32) } }
            .ignoresSafeArea()
    }
}

extension View {
    func libraryCanvas() -> some View { background { LibraryCanvas() } }

    /// Insets page content and keeps it a readable width on large iPads.
    func pageColumn() -> some View {
        frame(maxWidth: Layout.maxContentWidth, alignment: .leading)
            .padding(.horizontal, Layout.pageInset)
            .frame(maxWidth: .infinity)
    }
}

/// The source's own icon on a lacquered tile in its brand colour.
struct ServiceBadge: View {
    let service: StreamingService
    var size: CGFloat = 34
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
        Group {
            if let icon = service.iconImage {
                Image(uiImage: icon).resizable().aspectRatio(contentMode: .fill)
                    .frame(width: size, height: size)
                    .background(service.accentColor, in: shape)
                    .clipShape(shape)
            } else {
                ZStack {
                    shape.fill(service.accentColor)
                    Image(systemName: service.symbolName).font(.system(size: size * 0.48, weight: .semibold)).foregroundStyle(.white)
                }
            }
        }
        .overlay(shape.fill(LinearGradient(stops: [.init(color: .white.opacity(0.22), location: 0), .init(color: .white.opacity(0.04), location: 0.5),
                                                   .init(color: .black.opacity(0.08), location: 1)], startPoint: .top, endPoint: .bottom)))
        .overlay(shape.strokeBorder(.white.opacity(0.18), lineWidth: 0.7))
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Downloads and keeps decoded artwork. A download belongs to the cache, not to the view that asked for it, so a
/// card that is rebuilt or scrolled away mid-load (which leaves AsyncImage stuck on its placeholder) still gets its image.
@MainActor
final class ArtworkCache {
    static let shared = ArtworkCache()
    private let images = NSCache<NSURL, UIImage>()
    private var inFlight: [URL: Task<UIImage?, Never>] = [:]

    private init() { images.totalCostLimit = 128 << 20 }

    func cached(_ url: URL) -> UIImage? { images.object(forKey: url as NSURL) }

    func image(for url: URL) async -> UIImage? {
        if let image = cached(url) { return image }
        if let task = inFlight[url] { return await task.value }
        let task = Task<UIImage?, Never> {
            guard let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
            return await Task.detached(priority: .userInitiated) { await UIImage(data: data)?.byPreparingForDisplay() }.value
        }
        inFlight[url] = task
        let image = await task.value
        inFlight[url] = nil
        if let image { images.setObject(image, forKey: url as NSURL, cost: Int(image.size.width * image.size.height * image.scale * image.scale * 4)) }
        return image
    }
}

/// Artwork with a quiet fallback. Fills exactly the frame offered.
struct ContentArtwork: View {
    let url: URL?
    let service: StreamingService?
    @State private var loaded: (url: URL, image: UIImage)?

    private var image: UIImage? {
        guard let url else { return nil }
        if let loaded, loaded.url == url { return loaded.image }
        return ArtworkCache.shared.cached(url)
    }

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: .fill).transition(.opacity)
            } else {
                placeholder
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .accessibilityHidden(true)
        .task(id: url) {
            guard let url, ArtworkCache.shared.cached(url) == nil else { return }
            if let image = await ArtworkCache.shared.image(for: url), !Task.isCancelled {
                withAnimation(.easeOut(duration: 0.2)) { loaded = (url, image) }
            }
        }
    }

    @ViewBuilder private var placeholder: some View {
        if let service {
            LinearGradient(colors: [service.accentColor.opacity(0.55), service.accentColor.opacity(0.18)], startPoint: .topLeading, endPoint: .bottomTrailing)
                .overlay { ServiceBadge(service: service, size: 34) }
        } else {
            Rectangle().fill(.quaternary.opacity(0.6))
                .overlay { Image(systemName: "film").font(.title2).foregroundStyle(.secondary) }
        }
    }
}

/// A thin progress track for resumable titles.
struct ProgressLine: View {
    let value: Double
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(Color.accentColor).frame(width: max(3, geometry.size.width * min(max(value, 0), 1)))
            }
        }
        .frame(height: 3)
        .accessibilityElement()
        .accessibilityLabel("Progress")
        .accessibilityValue(Text(value, format: .percent.precision(.fractionLength(0))))
    }
}

struct SectionHeader<Accessory: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder var accessory: Accessory
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if let detail { Text(detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
            Spacer(minLength: 8)
            accessory
        }
    }
}

extension SectionHeader where Accessory == EmptyView {
    init(_ title: String, detail: String? = nil) { self.init(title: title, detail: detail) { EmptyView() } }
}

/// Plain text action for section headers ("See All").
struct HeaderAction: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(title, action: action).font(.subheadline.weight(.medium)).buttonStyle(.borderless)
    }
}

/// A horizontal row that bleeds to the screen edges while its first card lines up with the page column.
struct Shelf<Content: View>: View {
    var spacing: CGFloat = 14
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: spacing) { content }
                .scrollTargetLayout()
        }
        .scrollIndicators(.never)
        .scrollTargetBehavior(.viewAligned)
        .contentMargins(.horizontal, Layout.pageInset, for: .scrollContent)
        .padding(.horizontal, -Layout.pageInset)
    }
}

/// Scales a card down slightly while pressed.
struct PressableButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.97
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .scaleEffect(configuration.isPressed ? scale : 1)
            .animation(.snappy(duration: 0.18), value: configuration.isPressed)
    }
}

/// A 16:9 card for saved or resumable titles. Pass `width: nil` to fill a grid column.
struct WideCard: View {
    let title: String
    let subtitle: String
    let artwork: URL?
    let service: StreamingService
    var progress: Double?
    var watched = false
    var width: CGFloat? = Layout.wideCardWidth
    var badge: String?
    var badgeIsLive = false
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Color.clear
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay { ContentArtwork(url: artwork, service: service) }
                .overlay { if watched { Color.black.opacity(0.35) } }
                .overlay(alignment: .topTrailing) {
                    if watched {
                        Image(systemName: "checkmark.circle.fill").font(.title3)
                            .symbolRenderingMode(.palette).foregroundStyle(.white, Color.accentColor)
                            .padding(8)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if let badge {
                        Text(badge).font(.caption2.weight(.semibold)).monospacedDigit().foregroundStyle(.white)
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(badgeIsLive ? AnyShapeStyle(Color.red) : AnyShapeStyle(.black.opacity(0.75)), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .padding(6)
                    }
                }
                .clipShape(.rect(cornerRadius: 10, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.primary.opacity(0.06)) }
            if let progress { ProgressLine(value: progress).accessibilityHidden(true) }
            Text(title).font(.subheadline.weight(.semibold)).lineLimit(2)
                .multilineTextAlignment(.leading)
                .foregroundStyle(watched ? .secondary : .primary)
            HStack(spacing: 5) {
                ServiceBadge(service: service, size: 14)
                Text(subtitle).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(width: width, alignment: .leading)
        .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(watched ? Text("Watched") : Text(""))
    }
}

/// A 2:3 catalog poster with title and year.
struct CatalogPoster: View {
    let title: CatalogTitle
    var width: CGFloat? = Layout.posterWidth
    var showsKind = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Color.clear
                .aspectRatio(2 / 3, contentMode: .fit)
                .overlay { ContentArtwork(url: title.artwork, service: nil) }
                .clipShape(.rect(cornerRadius: 10, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.primary.opacity(0.06)) }
            Text(title.displayTitle).font(.footnote.weight(.semibold)).lineLimit(2, reservesSpace: true)
                .multilineTextAlignment(.leading)
            Text([title.year, showsKind ? title.kindLabel : nil].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(width: width, alignment: .leading)
        .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// Grey cards shown while the first request is in flight.
struct ShelfPlaceholders: View {
    var count = 6
    var wide = false
    var body: some View {
        Shelf {
            ForEach(0..<count, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 7) {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.quaternary.opacity(0.5))
                        .frame(width: wide ? Layout.wideCardWidth : Layout.posterWidth,
                               height: wide ? Layout.wideCardWidth * 9 / 16 : Layout.posterWidth * 1.5)
                    RoundedRectangle(cornerRadius: 3).fill(.quaternary.opacity(0.5)).frame(width: wide ? 170 : 90, height: 10)
                }
            }
        }
        .scrollDisabled(true)
        .accessibilityElement()
        .accessibilityLabel("Loading")
    }
}

struct SourceChip: View {
    let service: StreamingService
    var body: some View {
        HStack(spacing: 7) {
            ServiceBadge(service: service, size: 22)
            Text(service.displayName).font(.subheadline.weight(.medium))
        }
        .padding(.leading, 6).padding(.trailing, 12).padding(.vertical, 6)
        .background(.quaternary.opacity(0.45), in: Capsule())
        .contentShape(Capsule())
    }
}

/// A selectable capsule for single-choice filters.
struct FilterChip: View {
    let title: String
    var service: StreamingService?
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let service { ServiceBadge(service: service, size: 18) }
                Text(title).font(.subheadline.weight(selected ? .semibold : .regular))
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .foregroundStyle(selected ? Color.accentColor : .primary)
            .background(selected ? AnyShapeStyle(Color.accentColor.opacity(0.15)) : AnyShapeStyle(.quaternary.opacity(0.45)), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A quiet rounded panel for notices and setup hints.
struct NoticePanel<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// Original-language choices for discovery and catalog search; same values as the Mac app.
enum CatalogLanguage: String, CaseIterable, Identifiable {
    case english = "en", hindi = "hi", marathi = "mr"
    var id: String { rawValue }
    var title: String { switch self { case .english: "English"; case .hindi: "Hindi"; case .marathi: "Marathi" } }
    static func selected(_ value: String) -> [Self] {
        let values = Set(value.split(separator: ",").map(String.init))
        let selected = allCases.filter { values.contains($0.rawValue) }
        return selected.isEmpty ? allCases : selected
    }
}

/// Toggles for each catalog language; at least one stays selected.
struct CatalogLanguageToggles: View {
    @Binding var selection: String
    var body: some View {
        let selected = CatalogLanguage.selected(selection)
        ForEach(CatalogLanguage.allCases) { language in
            Toggle(language.title, isOn: Binding(get: { selected.contains(language) }, set: { enabled in
                var values = selected
                if enabled { values.append(language) } else { values.removeAll { $0 == language } }
                if !values.isEmpty { selection = CatalogLanguage.allCases.filter { values.contains($0) }.map(\.rawValue).joined(separator: ",") }
            }))
            .disabled(selected.count == 1 && selected.contains(language))
        }
    }
}

/// A compact menu that shows and edits the selected languages.
struct CatalogLanguageMenu: View {
    @Binding var selection: String
    var body: some View {
        let names = CatalogLanguage.selected(selection).map(\.title)
        Menu {
            CatalogLanguageToggles(selection: $selection)
        } label: {
            Label(names.count == CatalogLanguage.allCases.count ? "All Languages" : names.joined(separator: ", "), systemImage: "globe")
                .font(.subheadline)
        }
        .accessibilityLabel("Languages: " + names.joined(separator: ", "))
    }
}

extension String {
    /// "2026-11-02" → "Today", "Tomorrow", or "Nov 2".
    var airDateLabel: String {
        guard let date = try? Date(self, strategy: Date.ISO8601FormatStyle().year().month().day()) else { return self }
        let calendar = Calendar.current
        let utcDay = calendar.dateComponents(in: TimeZone(secondsFromGMT: 0) ?? .gmt, from: date)
        guard let local = calendar.date(from: DateComponents(year: utcDay.year, month: utcDay.month, day: utcDay.day)) else { return self }
        if calendar.isDateInToday(local) { return "Today" }
        if calendar.isDateInTomorrow(local) { return "Tomorrow" }
        let sameYear = calendar.component(.year, from: local) == calendar.component(.year, from: Date())
        return sameYear ? local.formatted(.dateTime.month(.abbreviated).day()) : local.formatted(.dateTime.month(.abbreviated).day().year())
    }
}

/// The streaming services this device shows, in the user's order. Synced from the Mac through `SyncedSettings`.
enum ServiceSelection {
    static let defaultVisible = StreamingService.allCases.map(\.rawValue).joined(separator: ",")
    static func services(order: String, visible: String) -> [StreamingService] {
        let shown = Set(visible.split(separator: ",").map(String.init))
        return StreamingService.ordered(order).filter { shown.contains($0.rawValue) }
    }
}

extension StreamingService {
    /// The source's own search page for a title; same addresses as the Mac app.
    func searchURL(for query: String) -> URL {
        let base: String
        let key: String
        switch self {
        case .netflix: base = "https://www.netflix.com/search"; key = "q"
        case .youtube: base = "https://www.youtube.com/results"; key = "search_query"
        case .primevideo: base = "https://www.primevideo.com/search/ref=atv_nb_sr"; key = "phrase"
        case .sonyliv: base = "https://www.sonyliv.com/search"; key = "query"
        case .zee5: base = "https://www.zee5.com/search"; key = "q"
        case .jiohotstar: base = "https://www.hotstar.com/in/search"; key = "q"
        case .fancode: return homeURL
        default:
            guard let template = definition?.searchTemplate, !template.isEmpty,
                  let encoded = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
                  let url = URL(string: template.replacingOccurrences(of: "{query}", with: encoded)) else { return homeURL }
            return url
        }
        var components = URLComponents(string: base)
        components?.queryItems = [URLQueryItem(name: key, value: query)]
        return components?.url ?? homeURL
    }
}
