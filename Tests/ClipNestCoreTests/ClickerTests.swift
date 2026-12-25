import Carbon
import XCTest
@testable import ClipNestCore

final class ClickerTests: XCTestCase {
    func testHoldingShortcutTogglesOnlyOnce() {
        var key = ClickerKeyState()
        XCTAssertTrue(key.shouldToggle(pressed: true))
        XCTAssertFalse(key.shouldToggle(pressed: true))
        XCTAssertFalse(key.shouldToggle(pressed: false))
        XCTAssertTrue(key.shouldToggle(pressed: true))
    }

    func testOldPreferencesStayDisabled() throws {
        let data = try PropertyListSerialization.data(fromPropertyList: [
            "open": ["code": kVK_ANSI_V, "modifiers": cmdKey | shiftKey],
            "pin": ["code": kVK_F7, "modifiers": 0],
            "confirm": "enter", "number": "fn"
        ], format: .binary, options: 0)
        let kb = try PropertyListDecoder().decode(KeyboardSettings.self, from: data)
        XCTAssertEqual(kb.pin?.code, kVK_F7)
        XCTAssertFalse(kb.clicker.enabled)
        XCTAssertNil(kb.clicker.shortcut)
        XCTAssertEqual(kb.clicker.rate, 10)
        XCTAssertEqual(kb.clicker.interval, 0.1)
    }

    func testShortcutOnlyActiveWhenConfiguredAndEnabled() throws {
        var kb = KeyboardSettings()
        kb.clicker.unlocked = true
        kb.clicker.enabled = true
        XCTAssertTrue(kb.clicker.shortcutEnabled)
        XCTAssertNil(kb.clicker.activeShortcut)
        XCTAssertFalse(kb.clicker.allowsStart(from: .shortcut))
        XCTAssertTrue(kb.clicker.allowsStart(from: .menu))
        let key = OpenShortcut(code: kVK_F6, modifiers: 0)
        kb.clicker.shortcut = key
        XCTAssertEqual(kb.clicker.activeShortcut, key)
        kb.clicker.enabled = false
        kb.clicker.unlocked = false
        kb.clicker.rate = 27
        let data = try PropertyListEncoder().encode(kb)
        let saved = try PropertyListDecoder().decode(KeyboardSettings.self, from: data)
        XCTAssertEqual(kb, saved)
        XCTAssertNil(saved.clicker.activeShortcut)
        XCTAssertEqual(saved.clicker.shortcut, key)
    }

    func testMasterSwitchRequiresManualUnlockAfterReload() throws {
        var config = ClickerSettings()
        config.rate = 17
        config.shortcut = OpenShortcut(code: kVK_F6, modifiers: 0)
        config.enabled = true
        XCTAssertFalse(config.allowsStart(from: .menu))
        XCTAssertFalse(config.allowsStart(from: .shortcut))
        XCTAssertNil(config.activeShortcut)
        config.unlocked = true
        XCTAssertTrue(config.allowsStart(from: .shortcut))
        let data = try PropertyListEncoder().encode(config)
        let restored = try PropertyListDecoder().decode(ClickerSettings.self, from: data)
        XCTAssertEqual(restored.rate, 17)
        XCTAssertEqual(restored.shortcut, config.shortcut)
        XCTAssertTrue(restored.enabled)
        XCTAssertFalse(restored.shortcutEnabled)
        XCTAssertNil(restored.activeShortcut)
        XCTAssertFalse(restored.allowsStart(from: .menu))
        config.enabled = false
        XCTAssertTrue(config.allowsStart(from: .menu))
        XCTAssertFalse(config.allowsStart(from: .shortcut))
        config.unlocked = false
        XCTAssertFalse(config.allowsStart(from: .menu))
    }

    func testRateAndConflicts() throws {
        var kb = KeyboardSettings()
        kb.clicker.enabled = true
        kb.clicker.shortcut = OpenShortcut(code: kVK_F6, modifiers: 0)
        for rate in [1, 50] {
            kb.clicker.rate = rate
            try kb.validate(layout: { _ in nil })
            XCTAssertEqual(kb.clicker.interval, 1 / Double(rate))
        }
        for rate in [0, 51] {
            kb.clicker.rate = rate
            XCTAssertThrowsError(try kb.validate(layout: { _ in nil }))
        }
        kb.clicker.rate = 10
        kb.pin = kb.clicker.shortcut
        XCTAssertThrowsError(try kb.validate(layout: { _ in nil }))
        kb.clicker.shortcut = kb.open
        XCTAssertThrowsError(try kb.validate(layout: { _ in nil }))
        kb.clicker.shortcut = OpenShortcut(code: kVK_Escape, modifiers: 0)
        XCTAssertThrowsError(try kb.validate(layout: { _ in nil }))
    }
}
