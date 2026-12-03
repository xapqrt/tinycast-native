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
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// The search field doubles as the command bar: arrows, Return and Escape are
/// handled through NSTextField's command dispatch, so they work with the field
/// focused (which it always is).
/// The field is the launcher's only responder. It stays in the hierarchy in every
/// mode so arrows, Return and Esc never depend on a global monitor.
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
    var onSubmit: () -> Void
    var onUp: () -> Void
    var onDown: () -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 22, weight: .regular)
        field.placeholderString = placeholder
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        SearchFocus.shared.field = field
        DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        if nsView.stringValue != text { nsView.stringValue = text }
        if nsView.placeholderString != placeholder { nsView.placeholderString = placeholder }
        SearchFocus.shared.field = nsView
        context.coordinator.parent = self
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

    private let accent = Color(red: 0.36, green: 0.55, blue: 0.98)

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.5)
            content
            Divider().opacity(0.5)
            footer
        }
        .frame(width: 720, height: 480)
        .background(VisualEffect(material: .popover))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.primary.opacity(0.12), lineWidth: 1)
        )
    }

    // MARK: header

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: leadingIcon)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(model.actionsOpen || model.killMode ? accent : .secondary)

            SearchField(text: $model.query,
                        placeholder: placeholder,
                        onSubmit: { model.activateSelection() },
                        onUp: { model.moveSelection(-1) },
                        onDown: { model.moveSelection(1) },
                        onCancel: { cancel() })
                .frame(height: 30)

            if model.actionsOpen {
                Text(model.actionTarget?.title ?? "Actions")
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 6).fill(accent.opacity(0.16)))
                    .foregroundStyle(accent)
            } else if model.killMode {
                Text("\(model.visibleRows.count) running")
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 6).fill(accent.opacity(0.16)))
                    .foregroundStyle(accent)
            } else {
                HStack(spacing: 3) {
                    ForEach(LauncherTab.allCases, id: \.self) { tab in
                        Button {
                            model.tab = tab
                        } label: {
                            Text(tab.title)
                                .font(.system(size: 11.5, weight: .medium))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(model.tab == tab ? Color.primary.opacity(0.12) : .clear)
                                )
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(model.tab == tab ? .primary : .secondary)
                    }
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private var leadingIcon: String {
        if model.actionsOpen { return "command" }
        if model.killMode { return "bolt.slash" }
        return "magnifyingglass"
    }

    private var placeholder: String {
        if model.actionsOpen { return "Search actions" }
        if model.killMode { return "Kill an App — type to filter, ⏎ quits" }
        return "Search apps, files, commands and quicklinks"
    }

    private func cancel() {
        if model.actionsOpen {
            model.exitActions()
            model.query = ""
        } else if model.killMode {
            model.exitKillMode()
            model.query = ""
        } else {
            model.onRequestClose?()
        }
    }

    // MARK: body

    @ViewBuilder
    private var content: some View {
        if !model.ready && model.tab == .results && model.query.isEmpty {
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
                    if rows.indices.contains(value) {
                        withAnimation(.easeOut(duration: 0.12)) {
                            proxy.scrollTo(rows[value].id, anchor: .center)
                        }
                    }
                }
            }
        }
    }

    private var loadingState: some View {
        VStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text("Indexing apps and files…").font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: rows

    @ViewBuilder
    private func rowView(_ row: Row, index: Int) -> some View {
        HStack(spacing: 11) {
            icon(for: row).frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(row.title)
                    .font(.system(size: 13.5, weight: .medium))
                    .lineLimit(2)
                if !row.subtitle.isEmpty {
                    Text(row.subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)

            if let alias = aliasBadge(row) {
                Text(alias)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.07)))
                    .foregroundStyle(.secondary)
            }
            if let badge = row.badge {
                Text(badge)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.tertiary)
            }
            if model.pendingLabels.contains(row.title) {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(index == model.selected ? accent.opacity(0.16) : .clear)
        )
        .contentShape(Rectangle())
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
                .frame(width: 26, height: 26)
        case .process(let process):
            Image(nsImage: NSRunningApplication(processIdentifier: process.pid)?.icon
                  ?? NSWorkspace.shared.icon(forFile: "/System/Applications"))
                .resizable()
                .frame(width: 26, height: 26)
        case .clip(let clip):
            if clip.kind == "image",
               let path = model.clipboardStore.resolvedImagePath(for: clip),
               let image = ImageCache.shared.image(path: path) {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    .frame(width: 28, height: 28).clipShape(RoundedRectangle(cornerRadius: 6))
            } else {
                symbol("text.alignleft")
            }
        default:
            symbol(row.symbol ?? "circle")
        }
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 13))
            .frame(width: 28, height: 28)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
            .foregroundStyle(.secondary)
    }

    private func emptyState(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12.5))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: footer

    private var footer: some View {
        VStack(spacing: 0) {
            if let status = model.status, model.error == nil {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 11))
                    Text(status).font(.system(size: 11.5))
                    Spacer(minLength: 6)
                    Button { model.status = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).font(.system(size: 10))
                }
                .foregroundStyle(.green)
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(Color.green.opacity(0.08))
            }
            if let error = model.error {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11))
                    Text(error).font(.system(size: 11.5)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    Button { model.error = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).font(.system(size: 10))
                }
                .foregroundStyle(.orange)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.10))
            }

            HStack(spacing: 10) {
                Text(hint)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                if model.tab == .quicklinks && !model.actionsOpen {
                    Button { model.onAddQuicklink?() } label: {
                        Label("Add quicklink", systemImage: "plus")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .buttonStyle(.plain).foregroundStyle(accent)
                }
                Spacer()
                if let note = model.migrationNote {
                    Text(note).font(.system(size: 10.5)).foregroundStyle(.tertiary)
                }
                if !model.pendingLabels.isEmpty {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text("Launching…").font(.system(size: 10.5))
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
        }
    }

    private var hint: String {
        if model.actionsOpen { return "↑↓ to move   ⏎ to run   esc to go back" }
        if model.killMode { return "type to filter apps   ⏎ graceful quit   ⇧⏎ force quit   ⌘K actions" }
        switch model.tab {
        case .results: return "↑↓ move   ⏎ open   ⌘K actions   \(model.hotKeyHint) to hide"
        case .clipboard: return "⏎ copies   ⌘K pin or delete   typing filters"
        case .quicklinks: return "⏎ opens the link   ⌘K actions"
        }
    }
}
