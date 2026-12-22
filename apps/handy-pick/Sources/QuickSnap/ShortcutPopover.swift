import AppKit
import ImageIO
import QuickSnapCore

private enum Metrics {
    static let width: CGFloat = 440
    static let top: CGFloat = 80
    static let bottom: CGFloat = 36
    static let inset: CGFloat = 6
    static let maxHeight: CGFloat = 650
    static let emptyHeight: CGFloat = 120
    static let contentWidth = width - inset * 2
    static let tileWidth = floor(contentWidth / 3)
    static let tileHeight = round(tileWidth * 0.62) + 26
}

private extension ClipboardHistory.Entry {
    var rowHeight: CGFloat { textValue == nil ? 66 : 34 }

    var textValue: String? {
        if case .text(let string) = content { return string }
        return nil
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

private final class SettingsButton: NSButton {
    var contextMenu: (() -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenu?()
    }
}

/// 历史区文档视图：统一接收鼠标事件，只响应真实的鼠标移动。
private final class ListDocumentView: NSView {
    var onHover: ((NSPoint?) -> Void)?
    var onPress: ((NSPoint, NSEvent, Bool) -> Void)?
    var onContext: ((NSPoint, NSEvent) -> Void)?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    private func point(_ event: NSEvent) -> NSPoint { convert(event.locationInWindow, from: nil) }
    override func mouseMoved(with event: NSEvent) { onHover?(point(event)) }
    override func mouseExited(with event: NSEvent) { onHover?(nil) }
    override func mouseDown(with event: NSEvent) { onPress?(point(event), event, true) }
    override func mouseUp(with event: NSEvent) { onPress?(point(event), event, false) }
    override func rightMouseDown(with event: NSEvent) { onContext?(point(event), event) }
}

/// 单条记录：列表行或图格。除星标按钮外不拦截事件。
private final class ItemView: NSView {
    let entryID: UUID
    let favoriteButton: NSButton
    private let titleLabel = NSTextField(labelWithString: "")
    private let subLabel = NSTextField(labelWithString: "")
    private let keyLabel = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private let isFavorite: Bool
    private let grid: Bool
    var isSelected = false { didSet { if oldValue != isSelected { refresh() } } }

    override var isFlipped: Bool { true }

    init(frame: NSRect, entry: ClipboardHistory.Entry, title: String, sub: String, key: String, grid: Bool, target: AnyObject, action: Selector) {
        entryID = entry.id
        isFavorite = entry.isFavorite
        self.grid = grid
        let favoriteTitle = entry.isFavorite ? L10n.text("action.unfavorite") : L10n.text("action.favorite")
        favoriteButton = NSButton(title: "", target: target, action: action)
        favoriteButton.image = NSImage(systemSymbolName: entry.isFavorite ? "star.fill" : "star",
                                       accessibilityDescription: favoriteTitle)
        super.init(frame: frame)

        let w = frame.width, h = frame.height
        let text = entry.textValue
        var thumbFrame: NSRect?
        if grid {
            thumbFrame = NSRect(x: 5, y: 5, width: w - 10, height: h - 31)
            subLabel.frame = NSRect(x: 7, y: h - 22, width: w - 46, height: 16)
            keyLabel.frame = NSRect(x: w - 38, y: h - 22, width: 31, height: 16)
            favoriteButton.frame = NSRect(x: w - 32, y: 10, width: 22, height: 22)
            favoriteButton.wantsLayer = true
            favoriteButton.layer?.cornerRadius = 6
            favoriteButton.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
            favoriteButton.contentTintColor = .white
            titleLabel.isHidden = true
            icon.isHidden = true
        } else {
            var x: CGFloat = 34
            icon.frame = NSRect(x: 9, y: (h - 16) / 2, width: 16, height: 16)
            let isLink = text.map { $0.hasPrefix("http://") || $0.hasPrefix("https://") } ?? false
            icon.image = NSImage(systemSymbolName: text == nil ? "photo" : isLink ? "link" : "text.alignleft", accessibilityDescription: nil)
            icon.imageScaling = .scaleProportionallyDown
            if text == nil {
                thumbFrame = NSRect(x: x, y: 6, width: 112, height: h - 12)
                x += 122
            }
            let labelWidth = w - x - 68
            titleLabel.frame = NSRect(x: x, y: text == nil ? h / 2 - 18 : (h - 18) / 2, width: labelWidth, height: 18)
            titleLabel.lineBreakMode = isLink ? .byTruncatingMiddle : .byTruncatingTail
            subLabel.frame = NSRect(x: x, y: h / 2 + 1, width: labelWidth, height: 16)
            subLabel.isHidden = text != nil
            favoriteButton.frame = NSRect(x: w - 62, y: (h - 22) / 2, width: 22, height: 22)
            keyLabel.frame = NSRect(x: w - 39, y: (h - 16) / 2, width: 31, height: 16)
        }

        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 13)
        subLabel.stringValue = sub
        subLabel.font = .systemFont(ofSize: 11.5)
        subLabel.lineBreakMode = .byTruncatingTail
        keyLabel.stringValue = key
        keyLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        keyLabel.alignment = .right
        favoriteButton.isBordered = false
        favoriteButton.refusesFirstResponder = true
        favoriteButton.imageScaling = .scaleProportionallyDown
        favoriteButton.toolTip = favoriteTitle

        if let thumbFrame {
            let thumb = NSView(frame: thumbFrame)
            thumb.wantsLayer = true
            thumb.layer?.contents = HistoryThumbnail.image(for: entry, maxPixel: 240)
            thumb.layer?.contentsGravity = .resizeAspectFill
            thumb.layer?.cornerRadius = 6
            thumb.layer?.masksToBounds = true
            thumb.layer?.borderWidth = 0.5
            thumb.layer?.borderColor = NSColor.gray.withAlphaComponent(0.35).cgColor
            addSubview(thumb)
        }
        [icon, titleLabel, subLabel, keyLabel, favoriteButton].forEach { addSubview($0) }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func showImageMatch(_ snippet: String, source: String?) {
        if grid {
            subLabel.stringValue = snippet
        } else {
            titleLabel.stringValue = snippet
            subLabel.stringValue = L10n.format("panel.imageText", source ?? L10n.text("panel.unknown"))
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === favoriteButton ? hit : nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isSelected else { return }
        NSColor.selectedContentBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
    }

    private func refresh() {
        let dim: NSColor = isSelected ? NSColor.alternateSelectedControlTextColor.withAlphaComponent(0.8) : .secondaryLabelColor
        titleLabel.textColor = isSelected ? .alternateSelectedControlTextColor : .labelColor
        subLabel.textColor = dim
        keyLabel.textColor = isSelected ? dim : .tertiaryLabelColor
        icon.contentTintColor = isSelected ? dim : .tertiaryLabelColor
        if !grid { favoriteButton.contentTintColor = dim }
        favoriteButton.isHidden = !(isFavorite || isSelected)
        needsDisplay = true
    }
}

@MainActor
final class ShortcutPopover: NSViewController, NSSearchFieldDelegate {
    var onOpenPreferences: (() -> Void)?
    var makeMenu: (() -> NSMenu?)?
    var onSelect: ((UUID, Bool) -> Void)?
    var onFavorite: ((UUID) -> Void)?
    var onRemove: ((UUID) -> Void)?
    var onPreview: ((UUID) -> Void)?
    var onDesktopPin: ((UUID) -> Void)?
    var imageIndex: ImageTextIndex?
    var onClear: (() -> Void)?
    var onSizeChange: ((NSSize) -> Void)?
    var onPeek: ((ClipboardHistory.Entry, NSRect) -> Void)?
    var onHidePeek: ((Bool) -> Void)?
    var hoverDelay: TimeInterval? = 0.35 {
        didSet { if hoverDelay == nil { cancelPeek() } }
    }
    var pasteByDefault = false { didSet { updateHints() } }
    var pinBinding: ShortcutBinding = .key(35, 1 << 19) { didSet { updateHints() } }
    var paused = false { didSet { updateHints() } }

    private let searchField = NSSearchField()
    private let gearButton = SettingsButton()
    private let segmented = NSSegmentedControl()
    private let countLabel = NSTextField(labelWithString: "")
    private let scroll = NSScrollView()
    private let doc = ListDocumentView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")
    private let clearButton = NSButton()
    private let topLine = NSBox()
    private let bottomLine = NSBox()

    private var entries: [ClipboardHistory.Entry] = []
    private var visible: [ClipboardHistory.Entry] = []
    private var rows: [UUID: ItemView] = [:]
    private var pixelSizes: [UUID: String] = [:]
    private var query = ""
    private var filter = 0
    private var selectedID: UUID?
    private var hoverID: UUID?
    private var pressedID: UUID?
    private var peekID: UUID?
    private var navigatingResults = false {
        didSet { if oldValue != navigatingResults { updateHints() } }
    }
    private var spaceOpensPreview: Bool { query.isEmpty || navigatingResults }
    private var hoverTask: Task<Void, Never>?
    private var optionDown = false
    private var programmaticScroll = false
    private var heightLimit = Metrics.maxHeight

    init() { super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    // MARK: 视图

    override func loadView() {
        let root = FlippedView(frame: NSRect(x: 0, y: 0, width: Metrics.width, height: 420))
        view = root

        searchField.controlSize = .large
        searchField.font = .systemFont(ofSize: 14)
        searchField.focusRingType = .none
        searchField.sendsSearchStringImmediately = true
        searchField.delegate = self

        gearButton.isBordered = false
        gearButton.contentTintColor = .secondaryLabelColor
        gearButton.refusesFirstResponder = true
        gearButton.target = self
        gearButton.action = #selector(openPreferences)
        gearButton.contextMenu = { [weak self] in
            self?.cancelPeek()
            return self?.makeMenu?()
        }

        segmented.segmentCount = 4
        segmented.trackingMode = .selectOne
        segmented.selectedSegment = 0
        segmented.refusesFirstResponder = true
        segmented.target = self
        segmented.action = #selector(filterChanged(_:))

        countLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        countLabel.textColor = .tertiaryLabelColor
        countLabel.alignment = .right
        topLine.boxType = .separator
        bottomLine.boxType = .separator

        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.horizontalScrollElasticity = .none
        scroll.documentView = doc
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(listScrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)

        doc.onHover = { [weak self] point in self?.hover(at: point) }
        doc.onPress = { [weak self] point, event, down in self?.press(at: point, event: event, down: down) }
        doc.onContext = { [weak self] point, event in self?.showContextMenu(at: point, event: event) }

        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.lineBreakMode = .byTruncatingMiddle
        hintLabel.font = .systemFont(ofSize: 11.5)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.lineBreakMode = .byTruncatingTail

        clearButton.isBordered = false
        clearButton.font = .systemFont(ofSize: 12.5)
        clearButton.contentTintColor = .secondaryLabelColor
        clearButton.refusesFirstResponder = true
        clearButton.target = self
        clearButton.action = #selector(clearTapped)

        [searchField, gearButton, segmented, countLabel, topLine, scroll, emptyLabel, bottomLine, hintLabel, clearButton].forEach { root.addSubview($0) }
        preferredContentSize = root.frame.size
        refreshLanguage()
    }

    func refreshLanguage() {
        guard isViewLoaded else { return }
        searchField.placeholderString = L10n.text("panel.search")
        gearButton.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: L10n.text("panel.settings"))
        gearButton.toolTip = L10n.text("panel.gearHelp")
        for (index, key) in ["panel.all", "panel.images", "panel.text"].enumerated() {
            segmented.setLabel(L10n.text(key), forSegment: index)
        }
        segmented.setImage(NSImage(systemSymbolName: "star", accessibilityDescription: L10n.text("panel.favorites")), forSegment: 3)
        segmented.setToolTip(L10n.text("panel.favorites"), forSegment: 3)
        segmented.sizeToFit()
        clearButton.title = L10n.text("panel.clear")
        clearButton.toolTip = L10n.text("privacy.deleteRegular")
        reload(keepSelection: true)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let w = view.bounds.width, h = view.bounds.height
        let listHeight = max(0, h - Metrics.top - Metrics.bottom)
        searchField.frame = NSRect(x: 10, y: 10, width: w - 54, height: 30)
        gearButton.frame = NSRect(x: w - 38, y: 11, width: 28, height: 28)
        segmented.frame = NSRect(x: 10, y: 47, width: segmented.frame.width, height: 24)
        let countX = segmented.frame.maxX + 8
        countLabel.frame = NSRect(x: countX, y: 51, width: max(0, w - countX - 12), height: 16)
        topLine.frame = NSRect(x: 0, y: Metrics.top - 1, width: w, height: 1)
        scroll.frame = NSRect(x: 0, y: Metrics.top, width: w, height: listHeight)
        emptyLabel.frame = NSRect(x: 24, y: Metrics.top + (listHeight - 18) / 2, width: w - 48, height: 18)
        bottomLine.frame = NSRect(x: 0, y: h - Metrics.bottom, width: w, height: 1)
        hintLabel.frame = NSRect(x: 13, y: h - Metrics.bottom + 10, width: w - 80, height: 16)
        clearButton.frame = NSRect(x: w - 58, y: h - Metrics.bottom + 6, width: 50, height: 24)
    }

    // MARK: 公开接口

    func updateHistory(_ entries: [ClipboardHistory.Entry]) {
        self.entries = entries
        let alive = Set(entries.map(\.id))
        pixelSizes = pixelSizes.filter { alive.contains($0.key) }
        if (viewIfLoaded?.window as? ShortcutPanel)?.isPresented == true { reload(keepSelection: true) }
    }

    func imageIndexDidChange(completed id: UUID?) {
        guard !query.isEmpty, filter != 2, (viewIfLoaded?.window as? ShortcutPanel)?.isPresented == true else { return }
        let words = searchWords
        if let id, let entry = entries.first(where: { $0.id == id }) {
            // A source-name match can already be visible when OCR finishes.
            if let row = rows[id] {
                updateImageMatch(row, entry: entry, words: words)
            } else if matches(entry, words) {
                reload(keepSelection: true)
                return
            }
        } else if entries.filter({ matches($0, words) }).map(\.id) != orderedIDs {
            reload(keepSelection: true)
            return
        }
        updateResultStatus()
    }

    func limitHeight(to available: CGFloat) {
        heightLimit = max(Metrics.top + Metrics.bottom + 60, min(Metrics.maxHeight, available))
        updateSize()
    }

    struct Position {
        let query: String
        let filter: Int
        let offset: NSPoint
    }

    var position: Position {
        Position(query: query, filter: filter, offset: scroll.contentView.bounds.origin)
    }

    var orderedIDs: [UUID] { visible.map(\.id) }

    func prepareForDisplay(returningTo position: Position? = nil, selected id: UUID? = nil) {
        _ = view
        query = position?.query ?? ""
        searchField.stringValue = query
        filter = position?.filter ?? 0
        segmented.selectedSegment = filter
        navigatingResults = position != nil
        hoverID = nil
        optionDown = NSEvent.modifierFlags.contains(.option)
        reload(keepSelection: false)
        view.layoutSubtreeIfNeeded()
        doc.scroll(position?.offset ?? .zero)
        if let id, let row = rows[id] {
            select(id)
            row.scrollToVisible(row.bounds)
        }
    }

    func focusSearch() { view.window?.makeFirstResponder(searchField) }

    func willDismiss(animated: Bool) {
        cancelPeek(animated: animated)
        hoverID = nil
        pressedID = nil
    }

    // Keep the rows intact until the window has finished fading out.
    func didDismiss() {
        visible.removeAll()
        rows.removeAll()
        doc.subviews.forEach { $0.removeFromSuperview() }
        searchField.stringValue = ""
        query = ""
    }

    func mouseDown(at windowPoint: NSPoint) {
        if searchField.bounds.contains(searchField.convert(windowPoint, from: nil)) {
            navigatingResults = false
        }
    }

    func handleKey(_ e: NSEvent) -> Bool {
        if e.type == .flagsChanged {
            setOption(e.modifierFlags.contains(.option))
            return false
        }
        guard e.type == .keyDown else { return false }
        if let editor = searchField.currentEditor() as? NSTextView, editor.hasMarkedText() { return false }
        let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
        setOption(mods.contains(.option))

        if pinBinding.matchesKey(e.keyCode, flags: UInt64(e.modifierFlags.rawValue)) {
            if let id = selectedID { onFavorite?(id) }
            return true
        }
        let digits: [UInt16: Int] = [18: 0, 19: 1, 20: 2, 21: 3, 23: 4, 22: 5, 26: 6, 28: 7, 25: 8]
        if mods == [.option], let index = digits[e.keyCode] {
            if index < visible.count { onSelect?(visible[index].id, false) }
            return true
        }
        let grid = filter == 1
        switch e.keyCode {
        case 53:
            if peekID != nil { cancelPeek(); return true }
            if !query.isEmpty { setQuery(""); return true }
            return false
        case 125 where mods.isEmpty: move(grid ? 3 : 1); return true
        case 126 where mods.isEmpty: move(grid ? -3 : -1); return true
        case 124 where mods.isEmpty && grid && query.isEmpty: move(1); return true
        case 123 where mods.isEmpty && grid && query.isEmpty: move(-1); return true
        case 123, 124:
            navigatingResults = false
            return false
        case 36, 76:
            if mods == [.command] { return openPreview(e) }
            guard mods.subtracting(.option).isEmpty else { return false }
            if !e.isARepeat, let id = selectedID { onSelect?(id, mods.contains(.option)) }
            return true
        case 49 where mods.isEmpty && spaceOpensPreview:
            return openPreview(e)
        default:
            return false
        }
    }

    private func openPreview(_ event: NSEvent) -> Bool {
        guard !event.isARepeat, let id = selectedID else { return true }
        onPreview?(id)
        return true
    }

    // MARK: 搜索与筛选

    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSSearchField) === searchField else { return }
        query = searchField.stringValue
        navigatingResults = false
        reload(keepSelection: false)
    }

    private func setQuery(_ text: String) {
        searchField.stringValue = text
        query = text
        navigatingResults = false
        reload(keepSelection: false)
    }

    var searchWords: [String] {
        query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    private func matches(_ entry: ClipboardHistory.Entry, _ tokens: [String]) -> Bool {
        let text = entry.textValue
        switch filter {
        case 1: if text != nil { return false }
        case 2: if text == nil { return false }
        case 3: if !entry.isFavorite { return false }
        default: break
        }
        let source = entry.source ?? ""
        return tokens.allSatisfy { token in
            source.range(of: token, options: .caseInsensitive) != nil
                || text?.range(of: token, options: .caseInsensitive) != nil
                || (text == nil && ("图片".contains(token) || token.caseInsensitiveCompare("image") == .orderedSame ||
                    token.caseInsensitiveCompare("images") == .orderedSame ||
                    imageIndex?.lines(for: entry.id).contains(where: { $0.matches(token) }) == true))
        }
    }

    /// 单行显示：有搜索词时从命中位置附近截取。
    private func displayText(_ text: String, _ tokens: [String], context: Int = 12) -> String {
        var start = text.startIndex
        var lead = ""
        for token in tokens {
            guard let hit = text.range(of: token, options: .caseInsensitive) else { continue }
            if text.distance(from: text.startIndex, to: hit.lowerBound) > context * 2 {
                start = text.index(hit.lowerBound, offsetBy: -context)
                lead = "…"
            }
            break
        }
        let piece = text[start...].prefix(240)
        return lead + piece.split(whereSeparator: { $0.isNewline || $0 == "\t" }).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    private func pixelSize(of entry: ClipboardHistory.Entry, _ data: Data) -> String {
        if let cached = pixelSizes[entry.id] { return cached }
        var result = ""
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int {
            result = "\(w) × \(h)"
        }
        pixelSizes[entry.id] = result
        return result
    }

    private func updateImageMatch(_ row: ItemView, entry: ClipboardHistory.Entry, words: [String]) {
        guard let hit = imageIndex?.matchingLines(for: entry.id, words: words).first else { return }
        row.showImageMatch(displayText(hit.text, words, context: filter == 1 ? 1 : 4), source: entry.source)
    }

    private func reload(keepSelection: Bool) {
        guard isViewLoaded else { return }
        cancelPeek()
        hoverID = nil
        let words = searchWords
        let oldIndex = visible.firstIndex { $0.id == selectedID } ?? 0
        visible = entries.filter { matches($0, words) }
        if !keepSelection {
            selectedID = visible.first?.id
        } else if !visible.contains(where: { $0.id == selectedID }) {
            selectedID = visible.isEmpty ? nil : visible[min(oldIndex, visible.count - 1)].id
        }

        doc.subviews.forEach { $0.removeFromSuperview() }
        rows.removeAll(keepingCapacity: true)
        let grid = filter == 1
        let tileW = Metrics.tileWidth, tileH = Metrics.tileHeight
        var y = Metrics.inset
        for (index, entry) in visible.enumerated() {
            var title = "", sub = entry.source ?? L10n.text("panel.unknown")
            let height = entry.rowHeight
            switch entry.content {
            case .text(let text):
                title = displayText(text, words)
            case .image(let data, _):
                let size = pixelSize(of: entry, data)
                title = size.isEmpty ? L10n.text("panel.image") : L10n.format("panel.imageSize", size)
                if grid, entry.source == nil, !size.isEmpty { sub = size }
            }
            let frame = grid
                ? NSRect(x: Metrics.inset + CGFloat(index % 3) * tileW, y: Metrics.inset + CGFloat(index / 3) * tileH, width: tileW, height: tileH)
                : NSRect(x: Metrics.inset, y: y, width: Metrics.contentWidth, height: height)
            let row = ItemView(frame: frame, entry: entry, title: title, sub: sub, key: index < 9 ? "⌥\(index + 1)" : "", grid: grid, target: self, action: #selector(favoriteTapped(_:)))
            if case .image = entry.content { updateImageMatch(row, entry: entry, words: words) }
            row.isSelected = entry.id == selectedID
            doc.addSubview(row)
            rows[entry.id] = row
            y += height + 1
        }
        let contentHeight = grid ? Metrics.inset * 2 + CGFloat((visible.count + 2) / 3) * tileH : y + Metrics.inset - 1
        doc.frame = NSRect(x: 0, y: 0, width: Metrics.width, height: visible.isEmpty ? 0 : contentHeight)

        updateResultStatus()
        updateHints()
        clearButton.isEnabled = entries.contains { !$0.isFavorite }
        updateSize()
    }

    private func updateResultStatus() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let searchesImages = filter != 2 && !trimmed.isEmpty
        let pending = searchesImages && (imageIndex?.remaining ?? 0) > 0 &&
            (filter != 3 || entries.contains { $0.isFavorite && imageIndex?.recognitionPending(for: $0.id) == true })
        let incomplete = searchesImages && (imageIndex?.failedCount ?? 0) > 0 &&
            (filter != 3 || entries.contains { $0.isFavorite && imageIndex?.recognitionFailed(for: $0.id) == true })
        let count = L10n.items(visible.count)
        if pending { countLabel.stringValue = L10n.format("panel.indexing", count) }
        else if incomplete { countLabel.stringValue = L10n.format("panel.incomplete", count) }
        else { countLabel.stringValue = count }
        emptyLabel.isHidden = !visible.isEmpty
        if visible.isEmpty {
            if pending { emptyLabel.stringValue = L10n.text("panel.reading") }
            else if incomplete { emptyLabel.stringValue = L10n.text("panel.partialHint") }
            else if !trimmed.isEmpty { emptyLabel.stringValue = L10n.format("panel.noMatch", trimmed) }
            else if filter == 3 { emptyLabel.stringValue = L10n.text("panel.noFavorites") }
            else { emptyLabel.stringValue = entries.isEmpty ? L10n.text("panel.empty") : L10n.text("panel.noItems") }
        }
    }

    private func updateSize() {
        guard isViewLoaded else { return }
        // Filters only change the scroll document. Reserve space for both layouts,
        // including the case where a single image tile is taller than its list row.
        let listHeight: CGFloat
        if entries.isEmpty {
            listHeight = Metrics.emptyHeight
        } else {
            let rows = entries.reduce(CGFloat(-1)) { $0 + $1.rowHeight + 1 }
            let images = entries.lazy.filter { $0.textValue == nil }.count
            let grid = CGFloat((images + 2) / 3) * Metrics.tileHeight
            listHeight = Metrics.inset * 2 + max(rows, grid)
        }
        let size = NSSize(width: Metrics.width, height: min(heightLimit, Metrics.top + listHeight + Metrics.bottom))
        if preferredContentSize != size {
            preferredContentSize = size
            onSizeChange?(size)
        }
        view.needsLayout = true
    }

    private func updateHints() {
        guard isViewLoaded else { return }
        let action = pasteByDefault != optionDown ? L10n.text("action.paste") : L10n.text("action.copy")
        let prefix = paused ? L10n.text("panel.paused") + "　" : ""
        let previewKey = spaceOpensPreview ? L10n.text("key.space") : "⌘↩"
        hintLabel.stringValue = visible.isEmpty ? prefix + L10n.text("panel.back") :
            prefix + L10n.format("panel.hints", action, previewKey, pinBinding.displayName)
    }

    private func setOption(_ down: Bool) {
        guard down != optionDown else { return }
        optionDown = down
        updateHints()
    }

    // MARK: 选中与悬停预览

    private func select(_ id: UUID?) {
        guard id != selectedID else { return }
        if let old = selectedID { rows[old]?.isSelected = false }
        selectedID = id
        if let id { rows[id]?.isSelected = true }
    }

    private func move(_ delta: Int) {
        guard !visible.isEmpty else { return }
        let current = visible.firstIndex { $0.id == selectedID } ?? -1
        let next = min(visible.count - 1, max(0, current < 0 ? 0 : current + delta))
        let id = visible[next].id
        hoverID = nil
        hoverTask?.cancel()
        hoverTask = nil
        select(id)
        if let row = rows[id] {
            programmaticScroll = true
            _ = row.scrollToVisible(row.bounds.insetBy(dx: 0, dy: -Metrics.inset))
            programmaticScroll = false
        }
        navigatingResults = true
        cancelPeek()
    }

    private func entryID(at point: NSPoint) -> UUID? {
        rows.values.first { $0.frame.contains(point) }?.entryID
    }

    private func hover(at point: NSPoint?) {
        let id = point.flatMap { entryID(at: $0) }
        guard id != hoverID else { return }
        hoverID = id
        hoverTask?.cancel()
        hoverTask = nil
        guard let id else {
            guard peekID != nil else { return }
            // Ignore tiny gaps between adjacent rows. A new hover cancels this task.
            hoverTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
                guard let self, self.hoverID == nil else { return }
                self.cancelPeek()
            }
            return
        }
        select(id)
        guard let initialDelay = hoverDelay, peekID != id else { return }
        // Leave the previous card on screen until the next row is stable.
        let delay = peekID == nil ? initialDelay : min(initialDelay, 0.14)
        hoverTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, self.hoverID == id, self.selectedID == id,
                  (self.view.window as? ShortcutPanel)?.isPresented == true else { return }
            self.showPeek(id)
        }
    }

    private func showPeek(_ id: UUID) {
        guard let entry = visible.first(where: { $0.id == id }), let row = rows[id], let window = view.window else { return }
        let rect = row.convert(row.bounds, to: nil).intersection(scroll.convert(scroll.bounds, to: nil))
        guard !rect.isEmpty, !rect.isNull else { cancelPeek(); return }
        navigatingResults = true
        peekID = id
        onPeek?(entry, window.convertToScreen(rect))
    }

    private func cancelPeek(animated: Bool = true) {
        hoverTask?.cancel()
        hoverTask = nil
        guard peekID != nil || !animated else { return }
        peekID = nil
        onHidePeek?(animated)
    }

    @objc private func listScrolled() {
        guard !programmaticScroll else { return }
        hoverID = nil
        cancelPeek()
    }

    // MARK: 点击与菜单

    private func press(at point: NSPoint, event: NSEvent, down: Bool) {
        let id = entryID(at: point)
        if down {
            pressedID = id
            if let id { select(id) }
        } else {
            defer { pressedID = nil }
            guard let id, id == pressedID else { return }
            onSelect?(id, event.modifierFlags.contains(.option))
        }
    }

    private func showContextMenu(at point: NSPoint, event: NSEvent) {
        guard let id = entryID(at: point), let entry = visible.first(where: { $0.id == id }) else { return }
        select(id)
        cancelPeek()
        let menu = NSMenu()
        var items: [(String, Selector)] = [
            (entry.isFavorite ? L10n.text("action.unfavorite") : L10n.text("action.favorite"), #selector(menuFavorite(_:))),
            (entry.textValue == nil ? L10n.text("panel.preview") : L10n.text("panel.view"), #selector(menuPreview(_:)))
        ]
        if entry.textValue == nil, onDesktopPin != nil {
            items.append((L10n.text("action.pinDesktop"), #selector(menuDesktopPin(_:))))
        }
        items.append((L10n.text("panel.delete"), #selector(menuRemove(_:))))
        for (index, item) in items.enumerated() {
            if index == items.count - 1 { menu.addItem(.separator()) }
            let menuItem = NSMenuItem(title: item.0, action: item.1, keyEquivalent: "")
            menuItem.target = self
            menuItem.representedObject = id
            menu.addItem(menuItem)
        }
        NSMenu.popUpContextMenu(menu, with: event, for: doc)
    }

    @objc private func menuFavorite(_ sender: NSMenuItem) { if let id = sender.representedObject as? UUID { onFavorite?(id) } }
    @objc private func menuPreview(_ sender: NSMenuItem) { if let id = sender.representedObject as? UUID { onPreview?(id) } }
    @objc private func menuDesktopPin(_ sender: NSMenuItem) { if let id = sender.representedObject as? UUID { onDesktopPin?(id) } }
    @objc private func menuRemove(_ sender: NSMenuItem) { if let id = sender.representedObject as? UUID { onRemove?(id) } }
    @objc private func favoriteTapped(_ sender: NSButton) { if let row = sender.superview as? ItemView { onFavorite?(row.entryID) } }
    @objc private func openPreferences() { cancelPeek(); onOpenPreferences?() }
    @objc private func clearTapped() { cancelPeek(); onClear?() }

    @objc private func filterChanged(_ sender: NSSegmentedControl) {
        guard sender.selectedSegment >= 0, sender.selectedSegment != filter else { return }
        filter = sender.selectedSegment
        reload(keepSelection: false)
        doc.scroll(.zero)
    }
}
