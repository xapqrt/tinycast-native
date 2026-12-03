import SwiftUI
import AppKit
import TinycastKit

// MARK: - Small AppKit bridges

struct VisualEffect: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .popover
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
    }
}

/// The field is the launcher's only responder. It stays in the hierarchy in every
/// mode, so arrows, Return and Esc never depend on a global monitor.
final class SearchFocus {
    static let shared = SearchFocus()
    weak var field: NSTextField?

    @discardableResult
    func focus() -> Bool {
        guard let field, let window = field.window else { return false }
        window.makeFirstResponder(field)
        return isFocused
    }

    var isFocused: Bool {
        guard let field, let window = field.window else { return false }
        return window.firstResponder === field || window.firstResponder === field.currentEditor()
    }

    var responderDescription: String {
        guard let field, let window = field.window else { return "no window" }
        if window.firstResponder === field.currentEditor() { return "field editor" }
        if window.firstResponder === field { return "text field" }
        return String(describing: type(of: window.firstResponder as Any))
    }
}

struct SearchField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var textColor: NSColor
    var onSubmit: () -> Void
    var onUp: () -> Void
    var onDown: () -> Void
    var onCancel: () -> Void
    var onLeft: () -> Bool
    var onRight: () -> Bool
    var onNextTab: () -> Void
    var onPreviousTab: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 22, weight: .regular)
        field.placeholderString = placeholder
        field.textColor = textColor
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        SearchFocus.shared.field = field
        DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        if nsView.stringValue != text { nsView.stringValue = text }
        if nsView.placeholderString != placeholder { nsView.placeholderString = placeholder }
        if nsView.textColor != textColor { nsView.textColor = textColor }
        context.coordinator.parent = self
        SearchFocus.shared.field = nsView
        DispatchQueue.main.async {
            if nsView.window?.firstResponder !== nsView.currentEditor() {
                nsView.window?.makeFirstResponder(nsView)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SearchField
        init(_ parent: SearchField) { self.parent = parent }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)): parent.onUp(); return true
            case #selector(NSResponder.moveDown(_:)): parent.onDown(); return true
            case #selector(NSResponder.insertNewline(_:)): parent.onSubmit(); return true
            case #selector(NSResponder.cancelOperation(_:)): parent.onCancel(); return true
            case #selector(NSResponder.moveLeft(_:)): return parent.onLeft()
            case #selector(NSResponder.moveRight(_:)): return parent.onRight()
            case #selector(NSResponder.insertTab(_:)): parent.onNextTab(); return true
            case #selector(NSResponder.insertBacktab(_:)): parent.onPreviousTab(); return true
            default: return false
            }
        }
    }
}

/// Thumbnails are downsampled once and cached; the raw clipboard PNGs are large.
final class ImageCache {
    static let shared = ImageCache()
    private let cache = NSCache<NSString, NSImage>()

    func image(path: String, maxPixel: CGFloat = 72) -> NSImage? {
        if let hit = cache.object(forKey: path as NSString) { return hit }
        guard let source = NSImage(contentsOfFile: path) else { return nil }
        let ratio = min(maxPixel / max(source.size.width, 1), maxPixel / max(source.size.height, 1))
        let size = NSSize(width: max(1, source.size.width * ratio), height: max(1, source.size.height * ratio))
        let thumb = NSImage(size: size)
        thumb.lockFocus()
        source.draw(in: NSRect(origin: .zero, size: size))
        thumb.unlockFocus()
        cache.setObject(thumb, forKey: path as NSString)
        return thumb
    }
}

// MARK: - The window

struct LauncherView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var appearance = Appearance.shared
    @Environment(\.colorScheme) private var colorScheme

    private var theme: Theme { Theme(colorScheme: colorScheme, appearance: appearance) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(theme.hairline).frame(height: 1)
            content
            Rectangle().fill(theme.hairline).frame(height: 1)
            footer
        }
        .frame(width: 720, height: 480)
        .background(theme.panelBackground)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(theme.hairlineStrong, lineWidth: 1)
        )
    }

    // MARK: header

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: leadingIcon)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(model.actionsOpen || model.killMode ? theme.accent : theme.secondary)
                .frame(width: 22)

            SearchField(text: $model.query,
                        placeholder: placeholder,
                        textColor: NSColor(theme.text),
                        onSubmit: { model.activateSelection() },
                        onUp: { model.moveSelection(-1) },
                        onDown: { model.moveSelection(1) },
                        onCancel: { cancel() },
                        onLeft: { model.emptyQueryTabStep(-1) },
                        onRight: { model.emptyQueryTabStep(1) },
                        onNextTab: { model.cycleTab(1) },
                        onPreviousTab: { model.cycleTab(-1) })
                .frame(height: 30)

            if model.actionsOpen {
                pill(model.actionTarget?.title ?? "Actions")
            } else if model.killMode {
                pill("\(model.visibleRows.count) running")
            } else {
                tabs
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private var tabs: some View {
        HStack(spacing: 2) {
            ForEach(LauncherTab.allCases, id: \.self) { tab in
                Button {
                    model.tab = tab
                    SearchFocus.shared.focus()
                } label: {
                    VStack(spacing: 3) {
                        Text(tab.title)
                            .font(.system(size: 11.5, weight: .medium))
                            .tracking(-0.1)
                            .foregroundStyle(model.tab == tab ? theme.text : theme.secondary)
                        Rectangle()
                            .fill(model.tab == tab ? theme.accent : Color.clear)
                            .frame(height: 2)
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 5)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func pill(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .lineLimit(1)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 6).fill(theme.accentSoft))
            .foregroundStyle(theme.accent)
    }

    private var leadingIcon: String {
        if model.actionsOpen { return "command" }
        if model.killMode { return "bolt.slash" }
        if model.showHelp { return "keyboard" }
        return "magnifyingglass"
    }

    private var placeholder: String {
        if model.showHelp { return "Keyboard shortcuts — esc to close" }
        if model.actionsOpen { return "Search actions" }
        if model.killMode { return "Kill an App — type to filter, ⏎ quits" }
        return "Search apps, files, commands and quicklinks"
    }

    private func cancel() {
        model.handleEscape()
    }

    // MARK: body

    @ViewBuilder
    private var content: some View {
        if model.showHelp {
            HelpView(theme: theme)
        } else if !model.ready && model.tab == .results && model.query.isEmpty {
            loadingState
        } else if model.visibleRows.isEmpty {
            emptyState(model.tab == .clipboard ? "No clipboard history yet"
                       : model.tab == .quicklinks ? "No quicklinks yet — run “New Quicklink”"
                       : "Nothing matches “\(model.query)”")
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(model.visibleRows.enumerated()), id: \.element.id) { index, row in
                            rowView(row, index: index).id(row.id)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                }
                .onChange(of: model.selected) { value in
                    let rows = model.visibleRows
                    guard rows.indices.contains(value) else { return }
                    withAnimation(theme.motion) {
                        proxy.scrollTo(rows[value].id, anchor: .center)
                    }
                }
            }
        }
    }

    private var loadingState: some View {
        VStack(spacing: 10) {
            ProgressView().controlSize(.small).tint(theme.accent)
            Text("Indexing apps and files…")
                .font(.system(size: 12))
                .foregroundStyle(theme.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: rows

    @ViewBuilder
    private func rowView(_ row: Row, index: Int) -> some View {
        let selected = index == model.selected
        HStack(spacing: 11) {
            icon(for: row).frame(width: 26, height: 26)

            VStack(alignment: .leading, spacing: 2) {
                Text(row.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.text)
                    .lineLimit(2)
                if !row.subtitle.isEmpty {
                    Text(row.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)

            if let alias = aliasBadge(row) {
                Text(alias)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(theme.hairline))
                    .foregroundStyle(theme.secondary)
            }
            if let badge = row.badge {
                Text(badge)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(theme.tertiary)
            }
            if model.pendingLabels.contains(row.title) {
                ProgressView().controlSize(.small).tint(theme.accent)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(selected ? theme.selectionFill : Color.clear)
        )
        .overlay(alignment: .leading) {
            if selected {
                RoundedRectangle(cornerRadius: 1)
                    .fill(theme.accent)
                    .frame(width: 2)
                    .padding(.vertical, 6)
            }
        }
        .contentShape(Rectangle())
        .animation(theme.motion, value: selected)
        .onTapGesture {
            model.selected = index
            model.activate(row)
        }
    }

    private func aliasBadge(_ row: Row) -> String? {
        let id: String?
        switch row.payload {
        case .entry(let e): id = e.id
        case .command(let c): id = c.id
        case .snippet(let s): id = "snip.\(s.id)"
        default: id = nil
        }
        guard let id, let alias = model.alias(for: id), !alias.isEmpty else { return nil }
        return "⌘ \(alias)"
    }

    @ViewBuilder
    private func icon(for row: Row) -> some View {
        switch row.payload {
        case .entry(let entry) where entry.kind != .quicklink:
            Image(nsImage: NSWorkspace.shared.icon(forFile: entry.target.url.path))
                .resizable()
                .frame(width: 22, height: 22)
                .padding(2)
                .background(RoundedRectangle(cornerRadius: 6).fill(theme.raised))
        case .process(let process):
            Image(nsImage: NSRunningApplication(processIdentifier: process.pid)?.icon
                  ?? NSWorkspace.shared.icon(forFile: "/System/Applications"))
                .resizable()
                .frame(width: 22, height: 22)
                .padding(2)
                .background(RoundedRectangle(cornerRadius: 6).fill(theme.raised))
        case .clip(let clip):
            if clip.kind == "image",
               let path = model.clipboardStore.resolvedImagePath(for: clip),
               let image = ImageCache.shared.image(path: path) {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    .frame(width: 26, height: 26).clipShape(RoundedRectangle(cornerRadius: 6))
            } else {
                symbolTile("text.alignleft")
            }
        case .calculation:
            symbolTile("equal")
        default:
            symbolTile(row.symbol ?? "circle")
        }
    }

    private func symbolTile(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 20, weight: .medium))
            .frame(width: 26, height: 26)
            .background(RoundedRectangle(cornerRadius: 6).fill(theme.raised))
            .foregroundStyle(theme.secondary)
    }

    private func emptyState(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12.5))
            .foregroundStyle(theme.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: footer

    private var footer: some View {
        VStack(spacing: 0) {
            if let status = model.status, model.error == nil {
                banner(status, icon: "checkmark.circle.fill", tint: theme.success)
            }
            if let error = model.error {
                banner(error, icon: "exclamationmark.triangle.fill", tint: theme.warning, dismiss: true)
            }
            HStack(spacing: 10) {
                Text(hint)
                    .font(.system(size: 11))
                    .foregroundStyle(theme.tertiary)
                    .lineLimit(1)
                if model.tab == .quicklinks && !model.actionsOpen && !model.showHelp {
                    Button { model.onAddQuicklink?() } label: {
                        Label("Add quicklink", systemImage: "plus")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(theme.accent)
                }
                Spacer()
                if let note = model.migrationNote {
                    Text(note).font(.system(size: 11)).foregroundStyle(theme.tertiary)
                }
                if !model.pendingLabels.isEmpty {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini).tint(theme.accent)
                        Text("Launching…").font(.system(size: 11))
                    }
                    .foregroundStyle(theme.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
        }
    }

    private func banner(_ text: String, icon: String, tint: Color, dismiss: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).font(.system(size: 11))
            Text(text).font(.system(size: 11.5)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            if dismiss {
                Button { model.error = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).font(.system(size: 10))
            }
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(tint.opacity(0.10))
    }

    private var hint: String {
        if model.showHelp { return "esc closes this list" }
        if model.actionsOpen { return "↑↓ move   ⏎ run   esc back   ? shortcuts" }
        if model.killMode { return "↑↓ move   ⏎ quit   ⇧⏎ force   esc back" }
        switch model.tab {
        case .results:
            return "↑↓ move   ⏎ open   ←→ tabs   ⌘K actions   ⌘, settings   ? shortcuts   \(model.hotKeyHint) hide"
        case .clipboard:
            return "↑↓ move   ⏎ copy   ⇧⏎ paste   ←→ tabs   ⌘K actions   esc results"
        case .quicklinks:
            return "↑↓ move   ⏎ open   ←→ tabs   ⌘K actions   esc results"
        }
    }
}

// MARK: - Cheatsheet

struct HelpView: View {
    let theme: Theme

    private let groups: [(String, [(String, String)])] = [
        ("Move", [
            ("↑ / ↓", "Move the highlight"),
            ("← / →", "Switch tab when the query is empty"),
            ("Tab / ⇧Tab", "Next / previous tab"),
            ("⌘1 ⌘2 ⌘3", "Search, Clipboard, Quicklinks"),
        ]),
        ("Act", [
            ("⏎", "Open, copy or run the highlighted row"),
            ("⇧⏎", "Secondary action (force quit, paste)"),
            ("⌘K", "Actions panel for the row"),
            ("esc", "Back a level; close from Search"),
        ]),
        ("Other", [
            ("?", "This list"),
            ("⌘,", "Settings"),
            ("⌘Space", "Show or hide the launcher"),
            ("kill", "Type it to list running apps"),
        ]),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ForEach(groups, id: \.0) { group in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(group.0.uppercased())
                            .font(.system(size: 10.5, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(theme.tertiary)
                        ForEach(group.1, id: \.0) { item in
                            HStack(alignment: .firstTextBaseline, spacing: 14) {
                                Text(item.0)
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(theme.accent)
                                    .frame(width: 92, alignment: .leading)
                                Text(item.1)
                                    .font(.system(size: 12))
                                    .foregroundStyle(theme.text)
                                Spacer()
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
