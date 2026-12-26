import AppKit
import SwiftUI

/// The app's icons, all from one set: Iconaut. Each is named for what it draws;
/// its raw value is its category, name and style there, with a size before the
/// style for one that is always to use that drawing. `Tools/fetch-icons.sh`
/// reads those values from this file and puts the drawings in
/// `Resources/Icons`: run it after adding one.
enum Icon: String, CaseIterable {
    case add = "essential/plus/line"
    case addBold = "essential/plus/solid"
    case addCircle = "essential/plus-circle/line"
    case archive = "files/archive/line"
    case arrowDown = "arrows/arrow-down/line"
    case arrowUp = "arrows/arrow-up/line"
    case badgeCheck = "awards/badge-check/solid"
    case binary = "files/file/solid"
    case book = "education/book/solid"
    case bot = "ai/bot/line"
    case braces = "development/braces/solid"
    case branch = "development/git-branch/line"
    case broadcast = "media/radio-tower/line"
    case bug = "development/bug/solid"
    case chart = "charts/bar-chart/solid"
    case checkboxChecked = "essential/check-square/solid"
    case checkboxUnchecked = "essential/square/line"
    case checkmark = "essential/check/line"
    case checkmarkBold = "essential/check/solid"
    case checkmarkCircle = "essential/check-circle/line"
    case checkmarkCircleFilled = "essential/check-circle/solid"
    case chevronDown = "arrows/chevron-down/solid"
    case chevronLeft = "arrows/chevron-left/solid"
    case chevronRight = "arrows/chevron-right/solid"
    case chip = "media/cpu/solid"
    case circle = "essential/circle/solid"
    case clock = "time/clock/line"
    case clockFilled = "time/clock/solid"
    case cloud = "files/cloud/solid"
    case comment = "communication/message-square/line"
    case compose = "essential/square-pen/line"
    case copy = "files/copy/line"
    case cube = "development/box/solid"
    case database = "charts/database/line"
    case databaseFilled = "charts/database/solid"
    case delete = "essential/trash/line"
    case dismiss = "essential/close/line"
    case dismissCircle = "essential/close-circle/line"
    case dismissCircleFilled = "essential/close-circle/solid"
    case document = "files/file-text/solid"
    case edit = "essential/edit/line"
    case error = "essential/octagon-x/solid"
    case export = "essential/download/line"
    case fingerprint = "security/fingerprint/solid"
    case fire = "nature/flame/solid"
    case flash = "weather/zap/solid"
    case flask = "education/flask/solid"
    case folder = "files/folder/line"
    case folderSolid = "files/folder/solid"
    case function = "essential/square-function/solid"
    case gitHub = "social/github/solid"
    case globe = "navigation/globe/solid"
    case hammer = "home/hammer/solid"
    case key = "security/key/solid"
    case keyboard = "media/keyboard/line"
    case keyboardFilled = "media/keyboard/solid"
    case layers = "essential/layers/solid"
    case leaf = "nature/leaf/solid"
    case letter = "text/type/line"
    case link = "communication/link/solid"
    case list = "text/list/solid"
    case lock = "essential/lock/line"
    case lockFilled = "essential/lock/solid"
    case merge = "development/git-pull-request/line"
    case mysql = "brands/mysql/solid"
    case number = "communication/hash/solid"
    case palette = "essential/palette/solid"
    case panelRight = "essential/sidebar-right/line"
    case pictureInPicture = "media/picture-in-picture/line"
    case pin = "essential/pin/line"
    case pinFilled = "essential/pin/solid"
    case play = "media/play/line"
    case plug = "media/plug/solid"
    case plusMinus = "text/plus-minus/line"
    case postgresql = "brands/postgresql/solid"
    case procedure = "essential/settings/line"
    case refresh = "arrows/refresh/line"
    case reset = "arrows/rotate-ccw/line"
    case save = "files/save/line"
    case search = "essential/search/line"
    case send = "communication/send/line"
    case server = "media/server/solid"
    case settings = "essential/settings/solid"
    case sparkle = "ai/sparkles/line"
    case sparkleFilled = "ai/sparkles/solid"
    case stack = "essential/layers-2/line"
    case star = "weather/star/solid"
    case stop = "media/stop-circle/solid"
    case subtract = "essential/minus/line"
    case subtractCircle = "essential/minus-circle/line"
    case subtractCircleFilled = "essential/minus-circle/solid"
    /// The set's smaller drawings of it have a column less, and read as a T.
    case table = "charts/table/24/line"
    case taskList = "text/list-checks/line"
    case terminal = "development/square-terminal/line"
    case terminalFilled = "development/square-terminal/solid"
    case text = "text/type/solid"
    case textField = "text/text-cursor/line"
    case ticket = "transport/ticket/solid"
    case ticketLine = "transport/ticket/line"
    case toggle = "essential/toggle-right/solid"
    case tools = "home/wrench/solid"
    case undo = "arrows/undo/line"
    case undoBold = "arrows/undo/solid"
    case user = "people/user-circle/solid"
    case warning = "essential/triangle-alert/solid"

    /// The sizes the set is drawn at that the app carries: a smaller drawing
    /// has heavier lines, so they stay as wide on screen.
    static let grids = [16, 20]

    /// The drawing for `size` points: the smallest that need not be enlarged.
    func url(size: CGFloat) -> URL? {
        let parts = rawValue.split(separator: "/")
        let grid = Self.grids.first { CGFloat($0) >= size } ?? Self.grids[Self.grids.count - 1]
        let drawing = parts.count == 4 ? String(parts[2]) : String(grid)
        return Bundle.module.url(forResource: "\(parts[1])_\(drawing)_\(parts[parts.count - 1])", withExtension: "svg")
    }

    /// The database's own logo for a connection, or a plug for one that has none here.
    static func driver(_ id: String) -> Icon {
        switch id {
        case "mysql": .mysql
        case "postgres": .postgresql
        default: .plug
        }
    }

    /// The color of a database's logo where it says which one it is, and not
    /// whether it is connected: near its own, and clear on light and dark.
    static func driverColor(_ id: String) -> NSColor {
        switch id {
        case "mysql": mysqlBlue
        case "postgres": .systemBlue
        default: .systemGray
        }
    }

    /// The blue of MySQL's dolphin, lighter on dark.
    private static let mysqlBlue = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.18, green: 0.66, blue: 0.78, alpha: 1)
            : NSColor(srgbRed: 0, green: 0.46, blue: 0.56, alpha: 1)
    }

    @MainActor private static var templates: [String: NSImage] = [:]

    /// The icon in a square of `size` points: a template, in the color of what holds it.
    @MainActor func image(size: CGFloat = 16, description: String? = nil) -> NSImage {
        let key = "\(rawValue) \(size) \(description ?? "")"
        if let image = Self.templates[key] { return image }
        let image = url(size: size).flatMap(NSImage.init(contentsOf:)) ?? NSImage()
        image.size = NSSize(width: size, height: size)
        image.isTemplate = true
        image.accessibilityDescription = description
        Self.templates[key] = image
        return image
    }

    /// The icon in `color`, for text attachments and others that tint no template.
    @MainActor func image(size: CGFloat, color: NSColor) -> NSImage {
        let template = image(size: size)
        return NSImage(size: template.size, flipped: false) { rect in
            template.draw(in: rect)
            color.setFill()
            rect.fill(using: .sourceIn)
            return true
        }
    }
}

/// An icon in the foreground color, in a square of `size` points. It sits on
/// a line of text as a letter does, with a little of it below the baseline.
struct IconView: View {
    let icon: Icon
    var size: CGFloat = 16

    init(_ icon: Icon, size: CGFloat = 16) {
        self.icon = icon
        self.size = size
    }

    var body: some View {
        Image(nsImage: icon.image(size: size))
            .alignmentGuide(.firstTextBaseline) { $0.height * 0.8 }
            .alignmentGuide(.lastTextBaseline) { $0.height * 0.8 }
    }
}

extension Label where Title == Text, Icon == IconView {
    @MainActor init(_ title: String, icon: TTYrantUI.Icon, size: CGFloat = 16) {
        self.init { Text(title) } icon: { IconView(icon, size: size) }
    }
}
