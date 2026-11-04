import AppKit
import ImageIO
import SwiftUI

/// Shared layout values so Home, Search, and Watchlist line up.
enum Layout {
    static let pageInset: CGFloat = 28
    static let sectionSpacing: CGFloat = 34
    /// Clears the hidden title bar's window controls.
    static let pageTop: CGFloat = 44
    /// Wide enough that a full-screen window shows another shelf column or two instead of empty gutters.
    static let maxContentWidth: CGFloat = 1560
    static let wideCard = CGSize(width: 248, height: 140)
    static let poster = CGSize(width: 132, height: 198)
}

/// The canvas behind Home, Search, and Watchlist. Darker than the window in dark mode so artwork
/// carries the page; unchanged in light mode.
struct LibraryCanvas: View {
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        Rectangle().fill(.windowBackground)
            .overlay { if colorScheme == .dark { Color.black.opacity(0.32) } }
            .ignoresSafeArea()
    }
}

extension View {
    func libraryCanvas() -> some View { background { LibraryCanvas() } }

    /// Places content in the shared centred page column. The leading inset comes from the full page width, so a
    /// header above a scroll view and the content inside it (narrowed by a scroller) share one leading edge.
    func pageColumn(in pageWidth: CGFloat) -> some View {
        frame(maxWidth: Layout.maxContentWidth, alignment: .leading)
            .padding(.leading, max(Layout.pageInset, (pageWidth - Layout.maxContentWidth) / 2))
            .padding(.trailing, Layout.pageInset)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Decoded artwork shared by every view, so revisiting a page draws images immediately.
@MainActor
final class ArtworkCache {
    static let shared = ArtworkCache()
    private let images = NSCache<NSURL, NSImage>()
    private var inFlight: [URL: Task<NSImage?, Never>] = [:]
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = URLCache(memoryCapacity: 64 << 20, diskCapacity: 512 << 20)
        configuration.requestCachePolicy = .returnCacheDataElseLoad
        return URLSession(configuration: configuration)
    }()

    private init() { images.totalCostLimit = 256 << 20 }

    func cached(_ url: URL) -> NSImage? { images.object(forKey: url as NSURL) }

    func image(for url: URL) async -> NSImage? {
        if let image = cached(url) { return image }
        if let task = inFlight[url] { return await task.value }
        let session = session
        let task = Task<NSImage?, Never> {
            guard let (data, _) = try? await session.data(from: url) else { return nil }
            return await Task.detached(priority: .userInitiated) { Self.decode(data) }.value
        }
        inFlight[url] = task
        let image = await task.value
        inFlight[url] = nil
        if let image { images.setObject(image, forKey: url as NSURL, cost: Int(image.size.width * image.size.height * 4)) }
        return image
    }

    /// Decodes off the main thread so scrolling never waits on JPEG decompression.
    nonisolated private static func decode(_ data: Data) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}

/// A remote image backed by `ArtworkCache`. Cached images draw on the first frame.
struct CachedImage<Placeholder: View>: View {
    let url: URL?
    @ViewBuilder var placeholder: Placeholder
    @State private var loaded: (url: URL, image: NSImage)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var image: NSImage? {
        guard let url else { return nil }
        if let loaded, loaded.url == url { return loaded.image }
        return ArtworkCache.shared.cached(url)
    }

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image).resizable().scaledToFill().transition(.opacity)
            } else {
                placeholder
            }
        }
        .task(id: url) {
            guard let url, ArtworkCache.shared.cached(url) == nil else { return }
            if let image = await ArtworkCache.shared.image(for: url), !Task.isCancelled {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { loaded = (url, image) }
            }
        }
    }
}

/// Artwork with a quiet fallback. Never draws text over the image.
struct ContentArtwork: View {
    let url: URL?
    let service: StreamingService?
    var body: some View {
        CachedImage(url: url) {
            if let service {
                LinearGradient(colors: [service.accentColor.opacity(0.55), service.accentColor.opacity(0.18)], startPoint: .topLeading, endPoint: .bottomTrailing)
                    .overlay { ServiceBadge(service: service, size: 34) }
            } else {
                Rectangle().fill(.quaternary.opacity(0.6))
                    .overlay { Image(systemName: "film").font(.title2).foregroundStyle(.secondary) }
            }
        }
        // Take exactly the frame offered and crop the filled image to it, whatever the artwork's shape.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .accessibilityHidden(true)
    }
}

/// A thin progress track for resumable titles. Uses the system accent color.
struct ProgressLine: View {
    let value: Double
    var track: Color?
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                if let track { Capsule().fill(track) } else { Capsule().fill(.quaternary) }
                Capsule().fill(Color.accentColor).frame(width: max(3, geometry.size.width * min(max(value, 0), 1)))
            }
        }
        .frame(height: 3)
        .accessibilityElement()
        .accessibilityLabel("Progress")
        .accessibilityValue(Text(value, format: .percent.precision(.fractionLength(0))))
    }
}

/// Section title with optional trailing accessory, used by every library page.
struct SectionHeader<Accessory: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder var accessory: Accessory
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title).font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if let detail { Text(detail).font(.callout).foregroundStyle(.secondary) }
            Spacer(minLength: 8)
            accessory
        }
    }
}

extension SectionHeader where Accessory == EmptyView {
    init(_ title: String, detail: String? = nil) { self.init(title: title, detail: detail) { EmptyView() } }
}

/// Plain borderless text action for section headers ("See All").
struct HeaderAction: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(title, action: action).buttonStyle(.borderless).foregroundStyle(.secondary)
    }
}

/// Horizontal shelf with native scrolling and edge paging arrows that appear on hover.
struct Shelf<Content: View>: View {
    var spacing: CGFloat = 16
    @ViewBuilder var content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var position = ScrollPosition(x: 0)
    @State private var edges = Edges()
    @State private var hovering = false
    @FocusState private var arrowFocus: CGFloat?
    /// Read only when paging, so scrolling does not re-render the shelf every frame.
    @State private var metrics = Metrics()

    private struct Edges: Equatable { var back = false; var forward = false }
    private final class Metrics { var offset: CGFloat = 0; var width: CGFloat = 0; var maximum: CGFloat = 0 }

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: spacing) { content }
                .padding(.vertical, 6).padding(.horizontal, 5)
        }
        // The inner inset leaves room for hover lift; pull the scroll view out by the same amount so
        // the first card lines up with the section title above it.
        .padding(.horizontal, -5)
        .scrollPosition($position)
        .scrollIndicators(.never)
        .onScrollGeometryChange(for: Edges.self) { geometry in
            let maximum = max(0, geometry.contentSize.width - geometry.containerSize.width)
            metrics.offset = geometry.contentOffset.x
            metrics.width = geometry.containerSize.width
            metrics.maximum = maximum
            return Edges(back: geometry.contentOffset.x > 1, forward: geometry.contentOffset.x < maximum - 1)
        } action: { _, value in edges = value }
        // Items dissolve at an edge that has more behind it, instead of being cut off mid-poster.
        .mask {
            HStack(spacing: 0) {
                LinearGradient(colors: [.black.opacity(edges.back ? 0 : 1), .black], startPoint: .leading, endPoint: .trailing).frame(width: 28)
                Color.black
                LinearGradient(colors: [.black, .black.opacity(edges.forward ? 0 : 1)], startPoint: .leading, endPoint: .trailing).frame(width: 40)
            }
            .padding(.vertical, -40)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: edges)
        .overlay(alignment: .leading) { if edges.back { pageButton("chevron.left", label: "Previous items", direction: -1) } }
        .overlay(alignment: .trailing) { if edges.forward { pageButton("chevron.right", label: "Next items", direction: 1) } }
        .onHover { value in withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { hovering = value } }
    }

    private func pageButton(_ symbol: String, label: String, direction: CGFloat) -> some View {
        Button {
            let target = min(metrics.maximum, max(0, metrics.offset + direction * max(1, metrics.width * 0.8)))
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) { position.scrollTo(x: target) }
        } label: {
            Image(systemName: symbol).font(.body.weight(.semibold))
                .frame(width: 34, height: 34)
                .background(.regularMaterial, in: Circle())
                .overlay(Circle().strokeBorder(.primary.opacity(0.08)))
                .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
                .contentShape(Circle())
        }
        .buttonStyle(PressableButtonStyle())
        .padding(.horizontal, 6)
        .opacity(hovering || arrowFocus != nil ? 1 : 0)
        .focused($arrowFocus, equals: direction)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// A card that behaves like a button for every input: click, Tab focus with a visible ring,
/// Return or Space to activate, and a single combined VoiceOver element with the button trait.
struct CardButton<Label: View>: View {
    let action: () -> Void
    /// Called after the pointer rests on the card briefly; used to prefetch what opening it needs.
    var onDwell: (() -> Void)? = nil
    @ViewBuilder var label: Label
    @FocusState private var focused: Bool
    @State private var dwell: Task<Void, Never>?
    @State private var pressed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        label
            .scaleEffect(pressed && !reduceMotion ? 0.97 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: pressed)
            .overlay {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(-4)
                    .opacity(focused ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .focusable(interactions: .activate)
            .focused($focused)
            .focusEffectDisabled()
            .onKeyPress(.return) { flashPress(); action(); return .handled }
            .onKeyPress(.space) { flashPress(); action(); return .handled }
            .onTapGesture(perform: action)
            .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in if !pressed { pressed = true } }.onEnded { _ in pressed = false })
            .onHover { inside in
                dwell?.cancel()
                guard inside, let onDwell else { return }
                dwell = Task { try? await Task.sleep(for: .milliseconds(120)); if !Task.isCancelled { onDwell() } }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
    }

    /// Keyboard activation has no press-and-release, so show the same brief press a click does.
    private func flashPress() {
        pressed = true
        Task { try? await Task.sleep(for: .milliseconds(120)); pressed = false }
    }
}

/// Slight scale on press, for custom-drawn buttons.
struct PressableButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.94
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? scale : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

/// Artwork tilts toward the pointer like a physical card, lifts on a soft shadow, and catches a
/// specular sheen that follows the pointer. With Reduce Motion the card only brightens.
struct TiltHover: ViewModifier {
    var cornerRadius: CGFloat = 8
    var maxAngle: Double = 7
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Pointer position normalized to -1…1 across the card; nil when the pointer is outside.
    @State private var pointer: CGPoint?
    @State private var size = CGSize(width: 1, height: 1)

    private var tilting: Bool { pointer != nil && !reduceMotion }

    func body(content: Content) -> some View {
        content
            .overlay {
                // Light source that moves opposite the tilt, so the raised corner catches it.
                if let pointer, !reduceMotion {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(RadialGradient(colors: [.white.opacity(0.28), .white.opacity(0)],
                                             center: UnitPoint(x: 0.5 + pointer.x * 0.45, y: 0.5 + pointer.y * 0.45),
                                             startRadius: 0, endRadius: max(size.width, size.height) * 0.9))
                        .blendMode(.plusLighter)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .brightness(pointer != nil && reduceMotion ? 0.05 : 0)
            .rotation3DEffect(.degrees(tilting ? -(pointer?.y ?? 0) * maxAngle : 0), axis: (x: 1, y: 0, z: 0), perspective: 0.6)
            .rotation3DEffect(.degrees(tilting ? (pointer?.x ?? 0) * maxAngle : 0), axis: (x: 0, y: 1, z: 0), perspective: 0.6)
            .scaleEffect(tilting ? 1.045 : 1)
            .shadow(color: .black.opacity(tilting ? 0.45 : 0), radius: tilting ? 16 : 0, y: tilting ? 10 : 0)
            .animation(reduceMotion ? nil : .interactiveSpring(response: 0.32, dampingFraction: 0.75), value: pointer)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case .active(let location):
                    pointer = CGPoint(x: (location.x / max(size.width, 1) - 0.5) * 2, y: (location.y / max(size.height, 1) - 0.5) * 2)
                case .ended:
                    pointer = nil
                }
            }
            .zIndex(pointer != nil ? 1 : 0)
    }
}

/// Lifts a flat control (chips, pills) slightly on pointer hover.
struct HoverHighlight: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    func body(content: Content) -> some View {
        content
            .brightness(hovering ? 0.05 : 0)
            .scaleEffect(hovering && !reduceMotion ? 1.03 : 1)
            .shadow(color: .black.opacity(hovering ? 0.3 : 0), radius: hovering ? 10 : 0, y: hovering ? 5 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hovering)
            .onHover { hovering = $0 }
    }
}

/// Fades the leading edge of a page in on first appearance, one beat after the section before it.
struct Reveal: ViewModifier {
    let index: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false
    func body(content: Content) -> some View {
        content
            .opacity(shown || reduceMotion ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : 14)
            .onAppear {
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.45).delay(Double(min(index, 6)) * 0.06)) { shown = true }
            }
    }
}

extension View {
    func hoverHighlight() -> some View { modifier(HoverHighlight()) }
    func tiltHover(cornerRadius: CGFloat = 8, maxAngle: Double = 7) -> some View { modifier(TiltHover(cornerRadius: cornerRadius, maxAngle: maxAngle)) }
    func reveal(_ index: Int) -> some View { modifier(Reveal(index: index)) }
}

/// A 16:9 card for resumable or saved titles. Pass `width: nil` to fill a grid column.
struct WideCard: View {
    let title: String
    let subtitle: String
    let artwork: URL?
    let service: StreamingService
    var progress: Double?
    var watched = false
    var showsWatchedBadge = true
    var width: CGFloat? = Layout.wideCard.width
    /// Corner label on the artwork, such as a video's length or "LIVE".
    var badge: String?
    var badgeIsLive = false
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            // Width drives the height, so every card in a row has the same full 16:9 frame.
            Color.clear
                .aspectRatio(16 / 9, contentMode: .fit)
                .fixedSize(horizontal: false, vertical: true)
                .overlay { ContentArtwork(url: artwork, service: service) }
                .overlay { if watched { Color.black.opacity(0.35) } }
                .overlay(alignment: .topTrailing) {
                    if watched && showsWatchedBadge {
                        Image(systemName: "checkmark.circle.fill").font(.title3)
                            .symbolRenderingMode(.palette).foregroundStyle(.white, Color.accentColor)
                            .padding(8)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if let badge {
                        Text(badge).font(.caption.weight(.semibold)).monospacedDigit().foregroundStyle(.white)
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(badgeIsLive ? AnyShapeStyle(Color.red) : AnyShapeStyle(.black.opacity(0.75)), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .padding(6)
                    }
                }
                .clipShape(.rect(cornerRadius: 8, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.primary.opacity(0.06)) }
                .tiltHover(maxAngle: 6)
            // The subtitle already says how much is left, so VoiceOver skips the bar.
            if let progress { ProgressLine(value: progress).accessibilityHidden(true) }
            Text(title).font(.callout.weight(.medium)).lineLimit(2, reservesSpace: false)
                .multilineTextAlignment(.leading)
                .foregroundStyle(watched ? .secondary : .primary)
            HStack(spacing: 5) {
                ServiceBadge(service: service, size: 14)
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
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
    var width: CGFloat = Layout.poster.width
    var showsKind = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ContentArtwork(url: title.artwork, service: nil)
                .frame(width: width, height: width * 1.5)
                .clipShape(.rect(cornerRadius: 8, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.primary.opacity(0.06)) }
                .tiltHover()
            Text(title.displayTitle).font(.callout.weight(.medium)).lineLimit(2, reservesSpace: true)
                .help(title.displayTitle)
            Text([title.year, showsKind ? title.kindLabel : nil].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · "))
                .font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(width: width, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// Grey placeholder posters shown while the first discovery request is in flight.
struct PosterPlaceholders: View {
    var count = 7
    var body: some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 16) {
                ForEach(0..<count, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 6) {
                        RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.quaternary.opacity(0.5))
                            .frame(width: Layout.poster.width, height: Layout.poster.height)
                        RoundedRectangle(cornerRadius: 3).fill(.quaternary.opacity(0.5)).frame(width: 90, height: 10)
                    }
                }
            }
        }
        .scrollDisabled(true)
        .scrollIndicators(.never)
        .accessibilityElement()
        .accessibilityLabel("Loading")
    }
}

struct SourceChip: View {
    let service: StreamingService
    var body: some View {
        HStack(spacing: 7) {
            ServiceBadge(service: service, size: 20)
            Text(service.displayName).font(.callout)
        }
        .padding(.leading, 6).padding(.trailing, 12).padding(.vertical, 6)
        .background(.quaternary.opacity(0.45), in: Capsule())
        .contentShape(Capsule())
        .hoverHighlight()
    }
}

/// A selectable capsule for single-choice filters with a variable number of options.
struct FilterChip: View {
    let title: String
    var service: StreamingService?
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let service { ServiceBadge(service: service, size: 16) }
                Text(title).font(.callout.weight(selected ? .semibold : .regular))
            }
            .padding(.horizontal, 11).padding(.vertical, 5)
            .foregroundStyle(selected ? Color.accentColor : .primary)
            .background(selected ? AnyShapeStyle(Color.accentColor.opacity(0.15)) : AnyShapeStyle(.quaternary.opacity(0.45)), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// AppKit's search field: native look, clear button, Escape to clear, and standard focus ring.
struct NativeSearchField: NSViewRepresentable {
    @Binding var text: String
    var prompt: String
    var large = false
    /// Increment to move keyboard focus into the field.
    var focusRequest = 0

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = prompt
        field.delegate = context.coordinator
        // The action also fires for the clear button, which does not send a text-change notification.
        field.target = context.coordinator
        field.action = #selector(Coordinator.searchChanged(_:))
        field.controlSize = large ? .large : .regular
        field.font = .systemFont(ofSize: large ? NSFont.systemFontSize + 3 : NSFont.systemFontSize)
        field.sendsWholeSearchString = false
        field.sendsSearchStringImmediately = true
        field.setAccessibilityLabel(prompt)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.text = $text
        if field.stringValue != text { field.stringValue = text }
        field.placeholderString = prompt
        if context.coordinator.focusRequest != focusRequest {
            context.coordinator.focusRequest = focusRequest
            DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        }
    }

    @MainActor final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>
        var focusRequest = 0
        init(text: Binding<String>) { self.text = text }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            update(field.stringValue)
        }
        @objc func searchChanged(_ sender: NSSearchField) { update(sender.stringValue) }
        private func update(_ value: String) { if text.wrappedValue != value { text.wrappedValue = value } }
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

/// Shared original-language choices for discovery and catalog search.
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

struct CatalogLanguageFilter: View {
    @Binding var selection: String
    var body: some View {
        let selected = CatalogLanguage.selected(selection)
        Menu {
            ForEach(CatalogLanguage.allCases) { language in
                Toggle(language.title, isOn: Binding(get: { selected.contains(language) }, set: { enabled in
                    var values = selected
                    if enabled { values.append(language) }
                    else { values.removeAll { $0 == language } }
                    if !values.isEmpty { selection = CatalogLanguage.allCases.filter { values.contains($0) }.map(\.rawValue).joined(separator: ",") }
                }))
                .disabled(selected.count == 1 && selected.contains(language))
            }
        } label: {
            Label(selected.map(\.title).joined(separator: ", "), systemImage: "globe")
        }
        .fixedSize()
        .help("Filter by original language. Select one or more languages.")
        .accessibilityLabel("Languages: " + selected.map(\.title).joined(separator: ", "))
    }
}
