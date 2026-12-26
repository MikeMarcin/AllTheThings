import AppKit
import Carbon.HIToolbox

struct MatchPlacard {
    let title: String
    let scoreText: String
    let detail: String?
    let reason: String
    let color: NSColor
}

final class MatchIconCellView: NSTableCellView {
    let iconView = NSImageView()
    private var placard: MatchPlacard?
    private var trackingArea: NSTrackingArea?
    private weak var placardView: MatchPlacardView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }

        let trackingArea = NSTrackingArea(
            rect: .zero,
            options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited],
            owner: self
        )
        addTrackingArea(trackingArea)
        self.trackingArea = trackingArea
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        hidePlacard()
        placard = nil
    }

    override func mouseEntered(with event: NSEvent) {
        showPlacard()
    }

    override func mouseExited(with event: NSEvent) {
        hidePlacard()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            hidePlacard()
        }
    }

    func configure(icon: NSImage?, color: NSColor, placard: MatchPlacard?) {
        hidePlacard()
        self.placard = placard
        removeAllToolTips()
        iconView.removeAllToolTips()
        toolTip = nil
        iconView.toolTip = nil
        iconView.image = icon
        iconView.contentTintColor = color
        iconView.isHidden = icon == nil
        setAccessibilityLabel(placard?.title)
        iconView.setAccessibilityLabel(placard?.title)
    }

    func hidePlacard() {
        placardView?.removeFromSuperview()
        placardView = nil
    }

    private func configure() {
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 16, weight: .bold)
        iconView.setAccessibilityRole(.image)

        addSubview(iconView)
        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18)
        ])
    }

    private func showPlacard() {
        guard let placard, let contentView = window?.contentView else { return }

        let placardView = placardView ?? MatchPlacardView()
        placardView.configure(placard)
        for visiblePlacardView in contentView.subviews.compactMap({ $0 as? MatchPlacardView }) where visiblePlacardView !== placardView {
            visiblePlacardView.removeFromSuperview()
        }
        if placardView.superview == nil {
            contentView.addSubview(placardView, positioned: .above, relativeTo: nil)
        }
        self.placardView = placardView

        let size = NSSize(width: 316, height: 136)
        let anchor = convert(bounds, to: contentView)
        let placementBounds = placardPlacementBounds(in: contentView)
        let maxX = placementBounds.maxX - size.width - 10
        let preferredX = anchor.maxX + 8
        let x = max(placementBounds.minX + 10, min(preferredX, maxX))
        let y = max(
            placementBounds.minY + 10,
            min(anchor.midY - size.height / 2, placementBounds.maxY - size.height - 10)
        )
        placardView.frame = NSRect(origin: NSPoint(x: x, y: y), size: size)
    }

    private func placardPlacementBounds(in contentView: NSView) -> NSRect {
        guard let tableView = enclosingTableView() else {
            return contentView.bounds
        }

        let visibleTableBounds = tableView.convert(tableView.visibleRect, to: contentView)
        guard visibleTableBounds.height >= 40, visibleTableBounds.width >= 120 else {
            return contentView.bounds
        }
        return visibleTableBounds.intersection(contentView.bounds)
    }

    private func enclosingTableView() -> NSTableView? {
        var view = superview
        while let current = view {
            if let tableView = current as? NSTableView {
                return tableView
            }
            view = current.superview
        }
        return nil
    }
}

final class MatchPlacardView: NSView {
    private let swatchView = MatchSwatchView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let scoreLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let reasonLabel = NSTextField(wrappingLabelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLayerColors()
    }

    func configure(_ placard: MatchPlacard) {
        swatchView.color = placard.color
        titleLabel.stringValue = placard.title
        scoreLabel.stringValue = placard.scoreText
        detailLabel.stringValue = placard.detail ?? ""
        detailLabel.isHidden = placard.detail == nil
        reasonLabel.stringValue = placard.reason
        updateLayerColors()
    }

    private func configure() {
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.zPosition = 1_000
        layer?.shadowOpacity = 0.28
        layer?.shadowRadius = 14
        layer?.shadowOffset = NSSize(width: 0, height: -4)

        swatchView.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        scoreLabel.translatesAutoresizingMaskIntoConstraints = false
        detailLabel.translatesAutoresizingMaskIntoConstraints = false
        reasonLabel.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = AppSettings.appFont(sizeDelta: 0, weight: .semibold)
        scoreLabel.font = AppSettings.appFont(sizeDelta: -1, weight: .medium)
        scoreLabel.textColor = .secondaryLabelColor
        detailLabel.font = AppSettings.appFont(sizeDelta: -1, weight: .medium)
        detailLabel.textColor = .labelColor
        detailLabel.maximumNumberOfLines = 2
        detailLabel.lineBreakMode = .byWordWrapping
        reasonLabel.font = AppSettings.appFont(sizeDelta: -1)
        reasonLabel.textColor = .secondaryLabelColor
        reasonLabel.maximumNumberOfLines = 3
        reasonLabel.lineBreakMode = .byWordWrapping

        addSubview(swatchView)
        addSubview(titleLabel)
        addSubview(scoreLabel)
        addSubview(detailLabel)
        addSubview(reasonLabel)

        NSLayoutConstraint.activate([
            swatchView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            swatchView.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            swatchView.widthAnchor.constraint(equalToConstant: 10),
            swatchView.heightAnchor.constraint(equalToConstant: 40),

            titleLabel.leadingAnchor.constraint(equalTo: swatchView.trailingAnchor, constant: 12),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),

            scoreLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            scoreLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 3),
            scoreLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),

            detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            detailLabel.topAnchor.constraint(equalTo: scoreLabel.bottomAnchor, constant: 7),
            detailLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),

            reasonLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            reasonLabel.topAnchor.constraint(equalTo: detailLabel.bottomAnchor, constant: 6),
            reasonLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            reasonLabel.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -12)
        ])

        updateLayerColors()
    }

    private func updateLayerColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.backgroundColor = (isDark
            ? NSColor(calibratedWhite: 0.12, alpha: 1.0)
            : NSColor(calibratedWhite: 0.97, alpha: 1.0)
        ).cgColor
        layer?.isOpaque = true
        layer?.borderColor = (isDark
            ? NSColor(calibratedWhite: 1.0, alpha: 0.16)
            : NSColor(calibratedWhite: 0.0, alpha: 0.12)
        ).cgColor
    }
}

final class MatchSwatchView: NSView {
    var color: NSColor = .clear {
        didSet {
            needsDisplay = true
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: min(3, rect.width / 2), yRadius: min(3, rect.width / 2))
        color.setFill()
        path.fill()
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        (isDark
            ? NSColor.white.withAlphaComponent(0.55)
            : NSColor.black.withAlphaComponent(0.18)
        ).setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

final class ClickableMascotView: NSControl {
    var onClick: (() -> Void)?
    var accessibilityText = "Toggle large Nib" {
        didSet {
            toolTip = accessibilityText
            setAccessibilityLabel(accessibilityText)
        }
    }

    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        onClick?()
    }

    override func keyDown(with event: NSEvent) {
        if Self.isActivationKey(event) {
            onClick?()
            return
        }

        super.keyDown(with: event)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override var focusRingMaskBounds: NSRect {
        bounds
    }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5).fill()
    }

    private func configure() {
        focusRingType = .default
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(accessibilityText)
    }

    private static func isActivationKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard modifiers.isEmpty else { return false }

        return event.keyCode == UInt16(kVK_Return)
            || event.keyCode == UInt16(kVK_Space)
            || event.charactersIgnoringModifiers == "\r"
            || event.charactersIgnoringModifiers == "\u{3}"
            || event.charactersIgnoringModifiers == " "
    }
}

final class IndexingSetupOverlayView: NSView {
    let mascotImageView = NSImageView()
    let startIndexingButton = NSButton()
    let chooseIndexedFoldersButton = NSButton()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        isHidden = true

        mascotImageView.translatesAutoresizingMaskIntoConstraints = false
        mascotImageView.imageAlignment = .alignCenter
        mascotImageView.imageScaling = .scaleProportionallyUpOrDown
        mascotImageView.setAccessibilityRole(.image)
        mascotImageView.setAccessibilityLabel(OperationMascotStandaloneClip.introWelcome.accessibilityLabel)

        let titleLabel = NSTextField(labelWithString: "Get Started")
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = AppSettings.appFont(sizeDelta: 5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.alignment = .center

        let detailLabel = NSTextField(labelWithString: """
        Indexing lets AllTheThings discover files in selected folders,
        so filename and path searches can show results.
        Start with the default folders, or choose your own.
        """)
        detailLabel.translatesAutoresizingMaskIntoConstraints = false
        detailLabel.font = AppSettings.appFont(sizeDelta: 1)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.alignment = .center
        detailLabel.lineBreakMode = .byWordWrapping
        detailLabel.maximumNumberOfLines = 3

        let buttonStack = NSStackView(views: [
            Self.configureActionButton(startIndexingButton, title: "Start Indexing", symbolName: "play.circle"),
            Self.configureActionButton(chooseIndexedFoldersButton, title: "Choose Folders...", symbolName: "folder")
        ])
        buttonStack.translatesAutoresizingMaskIntoConstraints = false
        buttonStack.orientation = .horizontal
        buttonStack.alignment = .centerY
        buttonStack.spacing = 8

        let stack = NSStackView(views: [mascotImageView, titleLabel, detailLabel, buttonStack])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 9

        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -32),

            detailLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 620)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setMascotVisible(_ visible: Bool) {
        mascotImageView.isHidden = !visible
    }

    @discardableResult
    private static func configureActionButton(_ button: NSButton, title: String, symbolName: String) -> NSButton {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.title = title
        button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: title)
        button.imagePosition = .imageLeading
        button.bezelStyle = .rounded
        button.controlSize = .regular
        button.font = AppSettings.appFont(sizeDelta: 1)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        return button
    }
}

final class SetupSuggestionPanelView: NSView {
    let enableGlobalHotKeyButton = NSButton()
    let chooseGlobalHotKeyButton = NSButton()
    let enableGlobalAppSearchHotKeyButton = NSButton()
    let chooseGlobalAppSearchHotKeyButton = NSButton()
    let openFullDiskAccessButton = NSButton()
    let dismissGlobalHotKeyButton = NSButton()
    let dismissGlobalAppSearchHotKeyButton = NSButton()
    let dismissFullDiskAccessButton = NSButton()

    private let globalHotKeyRow = NSView()
    private let globalAppSearchHotKeyRow = NSView()
    private let fullDiskAccessRow = NSView()
    private let globalHotKeySeparator = SetupSuggestionSeparatorView()
    private let globalAppSearchHotKeySeparator = SetupSuggestionSeparatorView()
    private let globalHotKeyDetailLabel = NSTextField(labelWithString: "")
    private let globalAppSearchHotKeyDetailLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        let globalHotKeyTitleLabel = Self.makeTitleLabel("Global search hotkey")
        let globalAppSearchHotKeyTitleLabel = Self.makeTitleLabel("Global app search hotkey")
        let fullDiskAccessTitleLabel = Self.makeTitleLabel("Full Disk Access")
        let fullDiskAccessDetailLabel = Self.makeDetailLabel(
            "Grant access before indexing protected folders to avoid macOS prompts."
        )
        Self.configureSuggestionRow(
            globalHotKeyRow,
            symbolName: "keyboard",
            titleLabel: globalHotKeyTitleLabel,
            detailLabel: globalHotKeyDetailLabel,
            buttons: [
                Self.configureActionButton(enableGlobalHotKeyButton, title: "Enable", symbolName: "checkmark.circle"),
                Self.configureActionButton(chooseGlobalHotKeyButton, title: "Customize", symbolName: "slider.horizontal.3"),
                Self.configureActionButton(dismissGlobalHotKeyButton, title: "Not Now", symbolName: "xmark")
            ]
        )
        Self.configureSuggestionRow(
            globalAppSearchHotKeyRow,
            symbolName: "macwindow.badge.plus",
            titleLabel: globalAppSearchHotKeyTitleLabel,
            detailLabel: globalAppSearchHotKeyDetailLabel,
            buttons: [
                Self.configureActionButton(enableGlobalAppSearchHotKeyButton, title: "Enable", symbolName: "checkmark.circle"),
                Self.configureActionButton(chooseGlobalAppSearchHotKeyButton, title: "Customize", symbolName: "slider.horizontal.3"),
                Self.configureActionButton(dismissGlobalAppSearchHotKeyButton, title: "Not Now", symbolName: "xmark")
            ]
        )
        Self.configureSuggestionRow(
            fullDiskAccessRow,
            symbolName: "externaldrive.badge.checkmark",
            titleLabel: fullDiskAccessTitleLabel,
            detailLabel: fullDiskAccessDetailLabel,
            buttons: [
                Self.configureActionButton(openFullDiskAccessButton, title: "Open Settings", symbolName: "gearshape"),
                Self.configureActionButton(dismissFullDiskAccessButton, title: "Not Now", symbolName: "xmark")
            ]
        )

        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        updateThemeColors()

        let rowsStack = NSStackView(views: [
            globalHotKeyRow,
            globalHotKeySeparator,
            globalAppSearchHotKeyRow,
            globalAppSearchHotKeySeparator,
            fullDiskAccessRow
        ])
        rowsStack.translatesAutoresizingMaskIntoConstraints = false
        rowsStack.orientation = .vertical
        rowsStack.alignment = .width
        rowsStack.spacing = 5
        rowsStack.detachesHiddenViews = true

        addSubview(rowsStack)
        NSLayoutConstraint.activate([
            rowsStack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            rowsStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            rowsStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            rowsStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            globalHotKeySeparator.heightAnchor.constraint(equalToConstant: 2),
            globalAppSearchHotKeySeparator.heightAnchor.constraint(equalToConstant: 2)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateThemeColors()
    }

    func update(
        hotKey: GlobalHotKey,
        appHotKey: GlobalHotKey,
        needsGlobalHotKey: Bool,
        needsGlobalAppSearchHotKey: Bool,
        needsFullDiskAccess: Bool
    ) {
        globalHotKeyDetailLabel.stringValue = "Use \(hotKey.displayString) to open search from anywhere."
        globalAppSearchHotKeyDetailLabel.stringValue = "Use \(appHotKey.displayString) to open app search from anywhere."
        globalHotKeyRow.isHidden = !needsGlobalHotKey
        globalAppSearchHotKeyRow.isHidden = !needsGlobalAppSearchHotKey
        fullDiskAccessRow.isHidden = !needsFullDiskAccess
        globalHotKeySeparator.isHidden = !needsGlobalHotKey || (!needsGlobalAppSearchHotKey && !needsFullDiskAccess)
        globalAppSearchHotKeySeparator.isHidden = !needsGlobalAppSearchHotKey || !needsFullDiskAccess
        isHidden = !needsGlobalHotKey && !needsGlobalAppSearchHotKey && !needsFullDiskAccess
    }

    private func updateThemeColors() {
        layer?.backgroundColor = AppTheme.resolvedCGColor(NSColor.controlBackgroundColor, for: self)
        layer?.borderColor = AppTheme.resolvedCGColor(NSColor.separatorColor, for: self)
    }

    private static func configureSuggestionRow(
        _ row: NSView,
        symbolName: String,
        titleLabel: NSTextField,
        detailLabel: NSTextField,
        buttons: [NSButton]
    ) {
        row.translatesAutoresizingMaskIntoConstraints = false

        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: titleLabel.stringValue)
        iconView.contentTintColor = .secondaryLabelColor

        let textStack = NSStackView(views: [titleLabel, detailLabel])
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3

        let buttonStack = NSStackView(views: buttons)
        buttonStack.translatesAutoresizingMaskIntoConstraints = false
        buttonStack.orientation = .horizontal
        buttonStack.alignment = .centerY
        buttonStack.spacing = 8

        row.addSubview(iconView)
        row.addSubview(textStack)
        row.addSubview(buttonStack)

        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 46),

            iconView.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            iconView.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),

            textStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            textStack.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            textStack.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: buttonStack.leadingAnchor, constant: -16),

            buttonStack.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            buttonStack.centerYAnchor.constraint(equalTo: row.centerYAnchor)
        ])
    }

    private static func makeTitleLabel(_ value: String) -> NSTextField {
        let label = NSTextField(labelWithString: value)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = AppSettings.appFont(weight: .semibold)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        return label
    }

    private static func makeDetailLabel(_ value: String) -> NSTextField {
        let label = NSTextField(labelWithString: value)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = AppSettings.appFont()
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 2
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    @discardableResult
    private static func configureActionButton(_ button: NSButton, title: String, symbolName: String) -> NSButton {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.title = title
        button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: title)
        button.imagePosition = .imageLeading
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = AppSettings.appFont()
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        return button
    }
}

final class SetupSuggestionSeparatorView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        updateThemeColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateThemeColors()
    }

    private func updateThemeColors() {
        layer?.backgroundColor = AppTheme.resolvedCGColor(NSColor.labelColor.withAlphaComponent(0.28), for: self)
    }
}

final class SearchCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.withLock {
            cancelled
        }
    }

    func cancel() {
        lock.withLock {
            cancelled = true
        }
    }
}

enum FileActionTargeting {
    static func rowIndexes(
        contextMenuTargetRow: Int?,
        contextMenuTargetIsGone: Bool = false,
        selectedRowIndexes: IndexSet,
        rowCount: Int
    ) -> IndexSet {
        // The menu was opened for a row that has left the results. Its actions must
        // not apply to the selection instead.
        guard !contextMenuTargetIsGone else { return [] }
        let validSelection = IndexSet(selectedRowIndexes.filter { row in
            row >= 0 && row < rowCount
        })

        if let contextMenuTargetRow,
           contextMenuTargetRow >= 0,
           contextMenuTargetRow < rowCount,
           !validSelection.contains(contextMenuTargetRow) {
            return IndexSet(integer: contextMenuTargetRow)
        }

        return validSelection
    }
}

@MainActor
enum FinderInfoPanel {
    static let serviceName = "Finder/Show Info"

    /// Opens Finder's info window through its system service, which needs no
    /// permission to control Finder.
    static func show(path: String) -> Bool {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.declareTypes([.string], owner: nil)
        return pasteboard.setString(path, forType: .string)
            && NSPerformService(serviceName, pasteboard)
    }
}

enum ResultIdentityRemapping {
    static func rowIndexes(recordIDs: Set<UInt64>, resultRecordIDs: [UInt64]) -> IndexSet {
        guard !recordIDs.isEmpty else { return [] }
        return IndexSet(resultRecordIDs.indices.filter { recordIDs.contains(resultRecordIDs[$0]) })
    }

    static func row(recordID: UInt64?, resultRecordIDs: [UInt64]) -> Int? {
        guard let recordID else { return nil }
        return resultRecordIDs.firstIndex(of: recordID)
    }
}

class ContextTargetingTableView: NSTableView {
    var contextMenuTargetRowDidChange: ((Int?) -> Void)?
    var contextMenuTargetRow: Int? {
        didSet {
            invalidateContextMenuTargetRow(oldValue)
            invalidateContextMenuTargetRow(contextMenuTargetRow)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        let clickedRow = row(at: location)
        setContextMenuTargetRow(clickedRow >= 0 ? clickedRow : nil)

        super.rightMouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let location = convert(event.locationInWindow, from: nil)
        let clickedRow = row(at: location)
        setContextMenuTargetRow(clickedRow >= 0 ? clickedRow : nil)

        return super.menu(for: event)
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let isTab = event.keyCode == UInt16(kVK_Tab)
            || event.charactersIgnoringModifiers == "\t"
            || event.charactersIgnoringModifiers == "\u{19}"
        if isTab, modifiers.isEmpty || modifiers == .shift {
            if modifiers == .shift {
                window?.selectPreviousKeyView(nil)
            } else {
                window?.selectNextKeyView(nil)
            }
            return
        }

        super.keyDown(with: event)
    }

    override func drawRow(_ row: Int, clipRect: NSRect) {
        super.drawRow(row, clipRect: clipRect)

        guard row == contextMenuTargetRow else { return }

        let rowRect = rect(ofRow: row).insetBy(dx: 2, dy: 1.5)
        guard rowRect.intersects(clipRect) else { return }

        let path = NSBezierPath(roundedRect: rowRect, xRadius: 4, yRadius: 4)
        path.lineWidth = 2
        NSColor.keyboardFocusIndicatorColor
            .withAlphaComponent(window?.isKeyWindow == true ? 0.95 : 0.45)
            .setStroke()
        path.stroke()
    }

    func setContextMenuTargetRow(_ row: Int?) {
        contextMenuTargetRow = row
        contextMenuTargetRowDidChange?(row)
    }

    func clearContextMenuTargetRow() {
        setContextMenuTargetRow(nil)
    }

    private func invalidateContextMenuTargetRow(_ row: Int?) {
        guard let row, row >= 0, row < numberOfRows else { return }
        setNeedsDisplay(rect(ofRow: row))
    }
}

final class FileTableView: ContextTargetingTableView {
    var openAction: (() -> Void)?
    var copyAction: (() -> Void)?
    var copyPathAction: (() -> Void)?
    var quickLookAction: (() -> Void)?
    var getInfoAction: (() -> Void)?
    var moveToTrashAction: (() -> Void)?

    @objc func copy(_ sender: Any?) {
        copyAction?()
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) {
            return !selectedRowIndexes.isEmpty
                || contextMenuTargetRow.map { $0 >= 0 && $0 < numberOfRows } == true
        }
        return super.validateUserInterfaceItem(item)
    }

    override func keyDown(with event: NSEvent) {
        if Self.isPlainReturn(event) {
            openAction?()
            return
        }

        if Self.isPlainSpace(event) {
            quickLookAction?()
            return
        }

        if Self.isCommandOnly(event, character: "o") {
            openAction?()
            return
        }

        if Self.isCommandOnly(event, character: "i") {
            getInfoAction?()
            return
        }

        if Self.isCommandOnlyDelete(event) {
            moveToTrashAction?()
            return
        }

        if Self.isCommandOption(event, character: "c") {
            copyPathAction?()
            return
        }

        if Self.isCommandOnly(event, character: "c") {
            copyAction?()
            return
        }

        super.keyDown(with: event)
    }

    private static func actionModifiers(_ event: NSEvent) -> NSEvent.ModifierFlags {
        event.modifierFlags.intersection([.command, .option, .control, .shift])
    }

    private static func isPlainSpace(_ event: NSEvent) -> Bool {
        actionModifiers(event).isEmpty
            && (event.keyCode == UInt16(kVK_Space) || event.charactersIgnoringModifiers == " ")
    }

    private static func isCommandOnly(_ event: NSEvent, character: String) -> Bool {
        actionModifiers(event) == .command
            && event.charactersIgnoringModifiers?.lowercased() == character
    }

    private static func isCommandOption(_ event: NSEvent, character: String) -> Bool {
        actionModifiers(event) == [.command, .option]
            && event.charactersIgnoringModifiers?.lowercased() == character
    }

    private static func isCommandOnlyDelete(_ event: NSEvent) -> Bool {
        actionModifiers(event) == .command
            && (event.keyCode == UInt16(kVK_Delete) || event.charactersIgnoringModifiers == "\u{8}")
    }

    private static func isPlainReturn(_ event: NSEvent) -> Bool {
        let modifiers = actionModifiers(event)
        guard modifiers.isEmpty else {
            return false
        }

        return event.keyCode == UInt16(kVK_Return)
            || event.charactersIgnoringModifiers == "\r"
            || event.charactersIgnoringModifiers == "\u{3}"
    }
}

final class SearchHistoryPopUpButton: NSPopUpButton {
    override var canBecomeKeyView: Bool { true }
}

final class SearchQueryField: NSSearchField {
    var recallPreviousSearch: (() -> Void)?
    var recallNextSearch: (() -> Void)?
    var showSearchHistory: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }

        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let character = event.charactersIgnoringModifiers?.lowercased()
        if character == "r", modifiers == [.control] {
            recallPreviousSearch?()
            return true
        }
        if character == "r", modifiers == [.control, .shift] {
            recallNextSearch?()
            return true
        }
        if character == "y", modifiers == [.command] {
            showSearchHistory?()
            return true
        }

        return super.performKeyEquivalent(with: event)
    }
}

final class SearchHistoryTableView: ContextTargetingTableView {
    var restoreAction: (() -> Void)?
    var deleteAction: (() -> Void)?
    var copyAction: (() -> Void)?

    @objc func copy(_ sender: Any?) {
        copyAction?()
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) {
            return !selectedRowIndexes.isEmpty
                || contextMenuTargetRow.map { $0 >= 0 && $0 < numberOfRows } == true
        }
        return super.validateUserInterfaceItem(item)
    }

    override func keyDown(with event: NSEvent) {
        if isPlainReturn(event) {
            restoreAction?()
            return
        }

        if isPlainDelete(event) {
            deleteAction?()
            return
        }

        if isCommandOnly(event, character: "c") {
            copyAction?()
            return
        }

        super.keyDown(with: event)
    }

    private func isPlainReturn(_ event: NSEvent) -> Bool {
        actionModifiers(event).isEmpty
            && (event.keyCode == UInt16(kVK_Return)
                || event.charactersIgnoringModifiers == "\r"
                || event.charactersIgnoringModifiers == "\u{3}")
    }

    private func isPlainDelete(_ event: NSEvent) -> Bool {
        actionModifiers(event).isEmpty
            && (event.keyCode == UInt16(kVK_Delete)
                || event.charactersIgnoringModifiers == "\u{8}"
                || event.charactersIgnoringModifiers == "\u{7f}")
    }

    private func actionModifiers(_ event: NSEvent) -> NSEvent.ModifierFlags {
        event.modifierFlags.intersection([.command, .option, .control, .shift])
    }

    private func isCommandOnly(_ event: NSEvent, character: String) -> Bool {
        actionModifiers(event) == .command
            && event.charactersIgnoringModifiers?.lowercased() == character
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
