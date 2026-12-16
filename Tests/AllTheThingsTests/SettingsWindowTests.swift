@testable import AllTheThings
import AppKit
import ATTCore
import Carbon.HIToolbox
import Foundation
import Testing

@Suite("Settings window")
struct SettingsWindowTests {
    @MainActor
    @Test("hotkeys have their own page and diagnostics stay on General")
    func hotkeysHaveTheirOwnPageAndDiagnosticsStayOnGeneral() throws {
        let suiteName = "AllTheThingsSettingsTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }

        AppSettings.registerDefaults(defaults)
        let index = FileIndex(applicationName: "AllTheThingsSettingsTests-\(UUID().uuidString)", loadsSnapshotImmediately: false)
        let controller = SettingsWindowController(defaults: defaults, index: index, reindexHandler: {})
        controller.loadWindow()
        defer {
            controller.close()
        }

        controller.selectSection(.general)
        let generalStrings = visibleStrings(in: controller.window?.contentView)
        #expect(generalStrings.contains("Diagnostics"))
        #expect(generalStrings.contains("Diagnostic detail"))
        #expect(generalStrings.contains("Status footer"))
        #expect(generalStrings.contains("Remember table sort between launches"))
        #expect(generalStrings.contains("Search history retention"))
        #expect(!generalStrings.contains("Global search hotkey"))
        #expect(!generalStrings.contains("Global app search hotkey"))
        #expect(!generalStrings.contains { $0.contains("Full Disk Access") })

        controller.selectSection(.hotkeys)
        let hotkeyStrings = visibleStrings(in: controller.window?.contentView)
        #expect(hotkeyStrings.contains("Global Shortcuts"))
        #expect(hotkeyStrings.contains("Global search hotkey"))
        #expect(hotkeyStrings.contains("Global app search hotkey"))
        #expect(!hotkeyStrings.contains("Diagnostic detail"))
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        let hotkeysCard = try #require(firstView(withIdentifier: "hotkeysSettingsCard", in: controller.window?.contentView))
        #expect(abs(hotkeysCard.frame.height - 149) < 1)

        controller.selectSection(.indexedFolders)
        let indexedFolderStrings = visibleStrings(in: controller.window?.contentView)
        #expect(indexedFolderStrings.contains("Search Performance"))
        #expect(indexedFolderStrings.contains("Created"))
        #expect(indexedFolderStrings.contains("Root"))
        #expect(indexedFolderStrings.contains("Folder Access"))
        #expect(indexedFolderStrings.contains { $0.contains("Full Disk Access") })
        #expect(indexedFolderStrings.contains("Open Full Disk Access Settings"))
    }

    @MainActor
    @Test("appearance page shows a synchronized theme preview selector")
    func appearancePageShowsSynchronizedThemePreviewSelector() throws {
        let suiteName = "AllTheThingsSettingsTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }

        AppSettings.registerDefaults(defaults)
        AppSettings.saveThemePreference(.dark, defaults: defaults)
        let index = FileIndex(applicationName: "AllTheThingsSettingsTests-\(UUID().uuidString)", loadsSnapshotImmediately: false)
        let controller = SettingsWindowController(defaults: defaults, index: index, reindexHandler: {})
        controller.loadWindow()
        defer {
            controller.close()
        }

        controller.selectSection(.appearance)
        controller.window?.contentView?.layoutSubtreeIfNeeded()

        let preview = try #require(
            firstView(withIdentifier: "themePreviewSelector", in: controller.window?.contentView)
                as? ThemePreviewSelectorControl
        )
        #expect(preview.selectedPreference == .dark)

        let appearanceStrings = visibleStrings(in: controller.window?.contentView)
        #expect(appearanceStrings.contains("System"))
        #expect(appearanceStrings.contains("Light"))
        #expect(appearanceStrings.contains("Dark"))
        #expect(firstView(ofType: NSSegmentedControl.self, in: controller.window?.contentView) == nil)

        preview.selectPreference(.light, sendsAction: true)
        #expect(AppSettings.themePreference(defaults: defaults) == .light)
        #expect(preview.selectedPreference == .light)
    }

    @MainActor
    @Test("general page toggles remember table sort between launches")
    func generalPageTogglesRememberTableSortBetweenLaunches() throws {
        let suiteName = "AllTheThingsSettingsTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }

        AppSettings.registerDefaults(defaults)
        let index = FileIndex(applicationName: "AllTheThingsSettingsTests-\(UUID().uuidString)", loadsSnapshotImmediately: false)
        let controller = SettingsWindowController(defaults: defaults, index: index, reindexHandler: {})
        controller.loadWindow()
        defer {
            controller.close()
        }

        controller.selectSection(.general)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        let rememberSwitch = try #require(
            firstView(withIdentifier: "rememberSortBetweenLaunchesSwitch", in: controller.window?.contentView) as? NSSwitch
        )
        #expect(rememberSwitch.state == .off)
        #expect(!AppSettings.rememberSortBetweenLaunches(defaults: defaults))

        let historyRetention = try #require(
            firstView(withIdentifier: "searchHistoryRetentionComboBox", in: controller.window?.contentView)
                as? NSComboBox
        )
        #expect(historyRetention.stringValue == "50")
        historyRetention.stringValue = "75"
        _ = historyRetention.sendAction(historyRetention.action, to: historyRetention.target)
        #expect(AppSettings.searchHistoryRetention(defaults: defaults) == .limited(75))

        rememberSwitch.state = .on
        _ = rememberSwitch.sendAction(rememberSwitch.action, to: rememberSwitch.target)
        #expect(AppSettings.rememberSortBetweenLaunches(defaults: defaults))

        rememberSwitch.state = .off
        _ = rememberSwitch.sendAction(rememberSwitch.action, to: rememberSwitch.target)
        #expect(!AppSettings.rememberSortBetweenLaunches(defaults: defaults))
    }

    @Test("indexed folders exposes the refinement limit and saves zero as unlimited")
    @MainActor
    func refinementTimeLimitControl() throws {
        let suiteName = "AllTheThingsSettingsTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        AppSettings.registerDefaults(defaults)
        let index = FileIndex(applicationName: suiteName, loadsSnapshotImmediately: false)
        defer { try? FileManager.default.removeItem(at: index.dataDirectoryURL) }
        let controller = SettingsWindowController(defaults: defaults, index: index, reindexHandler: {})
        controller.loadWindow()
        defer { controller.close() }
        controller.selectSection(.indexedFolders)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        let field = try #require(firstView(
            withIdentifier: "searchRefinementTimeLimitField", in: controller.window?.contentView
        ) as? NSTextField)
        #expect(field.stringValue == "60")
        #expect(field.frame.width >= 80)
        for value in ["120", "0"] {
            field.stringValue = value
            _ = field.sendAction(field.action, to: field.target)
            #expect(AppSettings.searchRefinementTimeLimit(defaults: defaults) == Double(value))
        }
        field.stringValue = "-1"
        _ = field.sendAction(field.action, to: field.target)
        #expect(field.stringValue == "0")
    }

    @MainActor
    @Test("hotkey recorder captures command shortcuts via performKeyEquivalent and ignores modified escape")
    func hotkeyRecorderCapturesCommandShortcutsViaPerformKeyEquivalent() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 140),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let recorder = HotKeyRecorderView()
        window.contentView?.addSubview(recorder)
        #expect(window.makeFirstResponder(recorder))

        var cancelCount = 0
        recorder.onCancel = { cancelCount += 1 }

        let cmdShiftSpace = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: " ",
            charactersIgnoringModifiers: " ",
            isARepeat: false,
            keyCode: UInt16(kVK_Space)
        ))
        #expect(recorder.performKeyEquivalent(with: cmdShiftSpace))
        #expect(recorder.recordedHotKey == GlobalHotKey.defaultSearch)
        #expect(cancelCount == 0)

        let cmdEscape = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false,
            keyCode: UInt16(kVK_Escape)
        ))
        #expect(recorder.performKeyEquivalent(with: cmdEscape))
        #expect(cancelCount == 0)

        let plainEscape = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false,
            keyCode: UInt16(kVK_Escape)
        ))
        recorder.keyDown(with: plainEscape)
        #expect(cancelCount == 1)
    }

    @MainActor
    private func visibleStrings(in view: NSView?) -> [String] {
        guard let view, !view.isHidden else { return [] }

        var strings: [String] = []
        if let textField = view as? NSTextField, !textField.stringValue.isEmpty {
            strings.append(textField.stringValue)
        }
        if let button = view as? NSButton, !button.title.isEmpty {
            strings.append(button.title)
        }

        for subview in view.subviews {
            strings.append(contentsOf: visibleStrings(in: subview))
        }
        return strings
    }

    @MainActor
    private func firstView(withIdentifier identifier: String, in view: NSView?) -> NSView? {
        guard let view, !view.isHidden else { return nil }
        if view.identifier?.rawValue == identifier {
            return view
        }

        for subview in view.subviews {
            if let match = firstView(withIdentifier: identifier, in: subview) {
                return match
            }
        }
        return nil
    }

    @MainActor
    private func firstView<T: NSView>(ofType type: T.Type, in view: NSView?) -> T? {
        guard let view, !view.isHidden else { return nil }
        if let match = view as? T {
            return match
        }

        for subview in view.subviews {
            if let match = firstView(ofType: type, in: subview) {
                return match
            }
        }
        return nil
    }
}
