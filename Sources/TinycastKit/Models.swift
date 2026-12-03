import Foundation

/// One clipboard entry. Mirrors Tinycast's `items` table so a migrated history
/// reads back without translation.
public struct ClipItem: Identifiable, Equatable {
    public var id: String
    public var kind: String          // "text" | "image" | "file"
    public var text: String?
    public var imagePath: String?
    public var createdAt: Date
    public var sourceApp: String?
    public var pinnedAt: Date?

    public var isPinned: Bool { pinnedAt != nil }

    public init(id: String, kind: String, text: String?, imagePath: String?,
                createdAt: Date, sourceApp: String?, pinnedAt: Date?) {
        self.id = id
        self.kind = kind
        self.text = text
        self.imagePath = imagePath
        self.createdAt = createdAt
        self.sourceApp = sourceApp
        self.pinnedAt = pinnedAt
    }

    public var displayText: String {
        if let text, !text.isEmpty { return text }
        if kind == "image" { return "Image" }
        if kind == "file" { return imagePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "File" }
        return kind.capitalized
    }
}

/// A saved destination. Column names follow Tinycast's `quicklinks` table.
public struct Quicklink: Identifiable, Equatable {
    public var id: String
    public var name: String
    public var link: String
    public var openWith: String?
    public var icon: String?
    public var inRootSearch: Bool
    public var pinnedAt: Double?
    public var createdAt: Double
    public var isEnabled: Bool

    public init(id: String, name: String, link: String, openWith: String? = nil,
                icon: String? = nil, inRootSearch: Bool = true, pinnedAt: Double? = nil,
                createdAt: Double = Date().timeIntervalSince1970, isEnabled: Bool = true) {
        self.id = id
        self.name = name
        self.link = link
        self.openWith = openWith
        self.icon = icon
        self.inRootSearch = inRootSearch
        self.pinnedAt = pinnedAt
        self.createdAt = createdAt
        self.isEnabled = isEnabled
    }
}

/// What a row in the launcher points at.
public enum LaunchTarget: Equatable {
    case application(URL)
    case file(URL)
    case url(URL)

    public var url: URL {
        switch self {
        case .application(let u), .file(let u), .url(let u): return u
        }
    }
}

public enum LaunchError: Error, Equatable, LocalizedError {
    case timedOut(seconds: Double)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .timedOut(let seconds):
            return "Did not answer in \(String(format: "%.1f", seconds))s. The target may be busy — this one was dropped so the next launch can run."
        case .failed(let reason):
            return reason
        }
    }
}

/// One searchable thing in the launcher.
public struct SearchEntry: Identifiable, Equatable {
    public enum Kind: String { case application, file, quicklink }

    public var id: String
    public var title: String
    public var subtitle: String
    public var kind: Kind
    public var target: LaunchTarget
    public var bundleID: String?

    public init(id: String, title: String, subtitle: String, kind: Kind,
                target: LaunchTarget, bundleID: String? = nil) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.kind = kind
        self.target = target
        self.bundleID = bundleID
    }
}
