import AppKit
import SwiftUI

/// Shared layout values so Home, Search, and Watchlist line up.
enum Layout {
    static let pageInset: CGFloat = 28
    static let sectionSpacing: CGFloat = 30
    static let maxContentWidth: CGFloat = 1240
    static let wideCard = CGSize(width: 248, height: 140)
    static let poster = CGSize(width: 132, height: 198)
}

/// Artwork with a quiet fallback. Never draws text over the image.
struct ContentArtwork: View {
    let url: URL?
    let service: StreamingService?
    var body: some View {
        AsyncImage(url: url, transaction: Transaction(animation: .easeOut(duration: 0.2))) { phase in
            if let image = phase.image { image.resizable().scaledToFill() }
            else {
                Rectangle().fill(.quaternary.opacity(0.6)).overlay {
                    if let service { ServiceBadge(service: service, size: 30).opacity(0.9) }
                    else { Image(systemName: "film").font(.title2).foregroundStyle(.tertiary) }
                }
            }
        }
        .clipped()
        .accessibilityHidden(true)
    }
}

/// A thin progress track for resumable titles. Uses the system accent color.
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

/// Horizontal shelf with native scrolling and explicit mouse/keyboard paging.
struct Shelf<Content: View>: View {
    var spacing: CGFloat = 16
    @ViewBuilder var content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var position = ScrollPosition(x: 0)
    @State private var geometry: ScrollGeometry?

    private var maximumOffset: CGFloat {
        guard let geometry else { return 0 }
        return max(0, geometry.contentSize.width - geometry.containerSize.width)
    }
    private var offset: CGFloat { geometry?.contentOffset.x ?? 0 }

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if maximumOffset > 1 {
                HStack(spacing: 8) {
                    pageButton("chevron.left", label: "Previous items", direction: -1)
                        .disabled(offset <= 1)
                    pageButton("chevron.right", label: "Next items", direction: 1)
                        .disabled(offset >= maximumOffset - 1)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: spacing) { content }
                    .padding(.top, 2).padding(.bottom, 10)
            }
            .scrollPosition($position)
            .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { _, value in
                geometry = value
            }
            .scrollIndicators(.visible)
        }
    }

    private func pageButton(_ symbol: String, label: String, direction: CGFloat) -> some View {
        Button {
            let distance = max(1, (geometry?.containerSize.width ?? 0) * 0.8)
            let target = min(maximumOffset, max(0, offset + direction * distance))
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { position.scrollTo(x: target) }
        } label: {
            Image(systemName: symbol).frame(width: 20, height: 20)
        }
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Lifts a card slightly on pointer hover and shows the pointing-hand cursor.
struct HoverHighlight: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    func body(content: Content) -> some View {
        content
            .brightness(hovering ? 0.03 : 0)
            .scaleEffect(hovering && !reduceMotion ? 1.015 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hovering)
            .onHover { hovering = $0 }
    }
}

extension View {
    func hoverHighlight() -> some View { modifier(HoverHighlight()) }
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
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Color.clear
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay { ContentArtwork(url: artwork, service: service) }
                .overlay { if watched { Color.black.opacity(0.35) } }
                .overlay(alignment: .topTrailing) {
                    if watched && showsWatchedBadge {
                        Image(systemName: "checkmark.circle.fill").font(.title3)
                            .symbolRenderingMode(.palette).foregroundStyle(.white, Color.accentColor)
                            .padding(8)
                    }
                }
                .clipShape(.rect(cornerRadius: 8, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.primary.opacity(0.06)) }
                .hoverHighlight()
            if let progress { ProgressLine(value: progress) }
            Text(title).font(.callout.weight(.medium)).lineLimit(2, reservesSpace: false)
                .multilineTextAlignment(.leading)
                .foregroundStyle(watched ? .secondary : .primary)
            HStack(spacing: 5) {
                ServiceBadge(service: service, size: 14)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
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
                .hoverHighlight()
            Text(title.displayTitle).font(.callout.weight(.medium)).lineLimit(1)
            Text([title.year, showsKind ? title.kindLabel : nil].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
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
