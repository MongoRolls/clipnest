import Carbon
import Foundation
import XCTest
@testable import ClipNestCore

final class KeyRoutingTests: XCTestCase {
    private static let usKeys: [Int: String] = [
        kVK_ANSI_A: "a", kVK_ANSI_C: "c", kVK_ANSI_D: "d", kVK_ANSI_F: "f",
        kVK_ANSI_I: "i", kVK_ANSI_K: "k", kVK_ANSI_L: "l", kVK_ANSI_P: "p", kVK_ANSI_Q: "q",
        kVK_ANSI_T: "t", kVK_ANSI_V: "v", kVK_ANSI_W: "w", kVK_ANSI_X: "x",
        kVK_ANSI_Z: "z", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_Semicolon: ";", kVK_ANSI_Comma: ","
    ]
    private static func usLayout(_ code: Int) -> String? { usKeys[code] }

    func testShortcutRecordingFeedback() throws {
        let mask = controlKey | optionKey
        XCTAssertEqual(OpenShortcut.recordingTitle(mask), "⌃ + ⌥ + …")
        XCTAssertEqual(OpenShortcut.recordingTitle(controlKey), "⌃ + …")
        XCTAssertFalse(OpenShortcut.recordingTitle(0).contains("+"))
        XCTAssertTrue(OpenShortcut.recordingHint(0, allowsClear: true).contains("Delete"))
        XCTAssertFalse(OpenShortcut.recordingHint(0, allowsClear: false).contains("Delete"))
        XCTAssertTrue(OpenShortcut.recordingHint(shiftKey, allowsClear: true).contains("⌘"))
        XCTAssertTrue(OpenShortcut.recordingHint(mask, allowsClear: true).contains("Esc"))
        let key = OpenShortcut(code: kVK_ANSI_A, modifiers: mask)
        try key.validateCombination()
        XCTAssertEqual(key.displayTitle(layout: Self.usLayout), "⌃⌥A")
    }

    private func decodePlist(_ dict: [String: Any]) throws -> KeyboardSettings {
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
        return try PropertyListDecoder().decode(KeyboardSettings.self, from: data)
    }

    func testOpenShortcutValidationAndCodableCompatibility() throws {
        for (code, expected) in [
            (kVK_Space, L("空格")), (kVK_Return, L("回车")), (kVK_LeftArrow, "←"),
            (kVK_ForwardDelete, "⌦"), (kVK_F1, "F1"), (kVK_F20, "F20")
        ] {
            XCTAssertEqual(OpenShortcut.keyTitle(code, layout: Self.usLayout), expected)
        }
        XCTAssertEqual(OpenShortcut.keyTitle(kVK_ANSI_A, layout: { _ in nil }), L("键码 %ld", kVK_ANSI_A))

        let valid: [KeyboardSettings] = [
            KeyboardSettings(), KeyboardSettings(number: .command),
            KeyboardSettings(open: OpenShortcut(code: kVK_ANSI_Semicolon, modifiers: cmdKey | controlKey)),
            KeyboardSettings(open: OpenShortcut(code: kVK_ANSI_T, modifiers: cmdKey))
        ] + [kVK_F1, kVK_F8, kVK_F20].map { KeyboardSettings(open: OpenShortcut(code: $0, modifiers: 0)) }
        for config in valid { try config.validate(layout: Self.usLayout) }

        let invalid: [(Int, Int)] = [
            (kVK_Space, 0), (kVK_ANSI_K, shiftKey), (kVK_Escape, cmdKey),
            (kVK_Control, cmdKey), (-1, optionKey), (kVK_ANSI_T, cmdKey | 0x10000),
            (kVK_ANSI_Q, cmdKey), (kVK_Delete, cmdKey), (kVK_Delete, cmdKey | optionKey),
            (kVK_ANSI_F, cmdKey), (kVK_ANSI_I, cmdKey), (kVK_ANSI_D, cmdKey),
            (kVK_ANSI_L, cmdKey), (kVK_ANSI_C, cmdKey), (kVK_ANSI_V, cmdKey),
            (kVK_ANSI_Z, cmdKey), (kVK_ANSI_2, controlKey)
        ]
        for (code, modifiers) in invalid {
            XCTAssertThrowsError(try KeyboardSettings(open: OpenShortcut(code: code, modifiers: modifiers), number: .control).validate(layout: Self.usLayout))
        }
        for modifiers in [cmdKey, cmdKey | shiftKey] {
            XCTAssertThrowsError(try KeyboardSettings(open: OpenShortcut(code: kVK_Return, modifiers: modifiers), confirm: .commandEnter).validate(layout: Self.usLayout))
        }

        // 验证已发布的 PropertyList 键名与枚举原始值保持兼容。
        let settings = KeyboardSettings(open: OpenShortcut(code: kVK_ANSI_K, modifiers: cmdKey | optionKey), confirm: .commandEnter, number: .control)
        let oldCommandK = KeyboardSettings(open: OpenShortcut(code: kVK_ANSI_K, modifiers: cmdKey))
        XCTAssertThrowsError(try oldCommandK.validate(layout: Self.usLayout))
        XCTAssertNoThrow(try oldCommandK.validate(layout: Self.usLayout, preserving: oldCommandK))
        let data = try PropertyListEncoder().encode(settings)
        let raw = try XCTUnwrap(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(raw["confirm"] as? String, "commandEnter")
        XCTAssertEqual(raw["number"] as? String, "control")
        let openDict = try XCTUnwrap(raw["open"] as? [String: Int])
        XCTAssertEqual(openDict["code"], kVK_ANSI_K)
        XCTAssertEqual(openDict["modifiers"], cmdKey | optionKey)
        XCTAssertEqual(try PropertyListDecoder().decode(KeyboardSettings.self, from: data), settings)

        // 旧版不含 pin 字段、或包含旧开发版 capture/pinDisabled 字段的偏好均可无损读取。
        let baseOpen = ["code": kVK_ANSI_V, "modifiers": cmdKey | shiftKey]
        XCTAssertNil(try decodePlist(["open": baseOpen, "confirm": "enter", "number": "fn"]).pin)
        let migrated = try decodePlist([
            "open": baseOpen, "capture": ["code": kVK_ANSI_1, "modifiers": cmdKey],
            "pin": ["code": kVK_ANSI_P, "modifiers": cmdKey | optionKey], "confirm": "enter", "number": "command"
        ])
        XCTAssertEqual(migrated.pin, OpenShortcut(code: kVK_ANSI_P, modifiers: cmdKey | optionKey))
        try migrated.validate(layout: Self.usLayout)
        XCTAssertNil(try decodePlist(["open": baseOpen, "pinDisabled": true, "confirm": "enter", "number": "fn"]).pin)

        let customPin = KeyboardSettings(open: OpenShortcut(), pin: OpenShortcut(code: kVK_ANSI_P, modifiers: cmdKey | optionKey))
        XCTAssertEqual(try PropertyListDecoder().decode(KeyboardSettings.self, from: PropertyListEncoder().encode(customPin)), customPin)

        // 拒绝全局热键彼此重复、与数字选取冲突以及与面板贴图 ⌘P 冲突。
        for conflict in [
            KeyboardSettings(open: OpenShortcut(code: kVK_ANSI_K, modifiers: cmdKey | optionKey),
                             pin: OpenShortcut(code: kVK_ANSI_K, modifiers: cmdKey | optionKey)),
            KeyboardSettings(pin: OpenShortcut(code: kVK_ANSI_1, modifiers: cmdKey), number: .command),
            KeyboardSettings(pin: OpenShortcut(code: kVK_ANSI_P, modifiers: cmdKey))
        ] {
            XCTAssertThrowsError(try conflict.validate(layout: Self.usLayout))
        }
    }

    func testHistoryShortcutIndexAndLabels() {
        XCTAssertEqual(HistoryShortcut.fn.index(characters: "1", modifiers: .function), 0)
        XCTAssertEqual(HistoryShortcut.fn.index(characters: "9", modifiers: .function), 8)
        for modifiers: KeyModifiers in [[], .command, [.function, .command], [.function, .option], [.function, .shift], [.function, .control]] {
            XCTAssertNil(HistoryShortcut.fn.index(characters: "1", modifiers: modifiers))
        }
        for characters: String? in ["0", "10", "a", "\u{F704}", nil] {
            XCTAssertNil(HistoryShortcut.fn.index(characters: characters, modifiers: .function))
        }
        XCTAssertEqual(HistoryShortcut.fn.label(for: 0), "fn 1")
        XCTAssertEqual(HistoryShortcut.fn.label(for: 8), "fn 9")
        XCTAssertEqual(HistoryShortcut.fn.label(for: 9), "")
    }

    func testPanelKeyRouting() {
        let keyboard = KeyboardSettings()
        func route(_ code: Int, _ chars: String? = nil, _ mods: KeyModifiers = [],
                   kb: KeyboardSettings = keyboard, state: PanelKeyState = .init()) -> PanelKeyAction? {
            PanelKeyRouting.action(for: KeyStroke(code: code, characters: chars, modifiers: mods), keyboard: kb, state: state)
        }

        let numbered = route(kVK_ANSI_1, "1", .function)
        XCTAssertEqual(route(kVK_ANSI_K, "k", .command), .shortcut(.transform))
        XCTAssertEqual(route(kVK_Escape, nil, [], state: .init(commands: true)), .shortcut(.close))
        XCTAssertEqual(numbered, .numbered(0))
        XCTAssertTrue(numbered?.needsResults == true)

        let spaceCases: [(PanelKeyState, PanelKeyAction?)] = [
            (.init(searchEmpty: true, hasEntries: true), .togglePreview),
            (.init(searchEmpty: false, previewOpen: false, hasEntries: true), nil),
            (.init(searchEmpty: false, previewOpen: true, hasEntries: true), .togglePreview),
            (.init(commands: true, searchEmpty: true, hasEntries: true), nil),
            (.init(searchEmpty: true, previewOpen: false, hasEntries: false), nil)
        ]
        for (state, expected) in spaceCases { XCTAssertEqual(route(kVK_Space, " ", state: state), expected) }

        XCTAssertEqual(route(kVK_Delete, "\u{7f}", .command, state: .init(searchEmpty: true)), .shortcut(.delete))
        XCTAssertNil(route(kVK_Delete, "\u{7f}", .command, state: .init(searchEmpty: false)))
        XCTAssertEqual(route(kVK_Delete, "\u{7f}", [.command, .shift], state: .init(commands: false, searchEmpty: false)), .shortcut(.delete))
        XCTAssertNil(route(kVK_Delete, "\u{7f}", [.command, .shift], state: .init(commands: true)))

        let undo = route(kVK_ANSI_Z, "z", .command, state: .init(canUndoDelete: true))
        XCTAssertEqual(undo, .undoDelete)
        XCTAssertFalse(undo?.needsResults == true)
        XCTAssertNil(route(kVK_ANSI_Z, "z", .command, state: .init(canUndoDelete: false)))

        let pin = route(kVK_ANSI_P, "p", .command)
        XCTAssertEqual(pin, .shortcut(.pin))
        XCTAssertTrue(pin?.needsResults == true)

        let directCases: [(Int, String?, KeyModifiers, PanelKeyAction?)] = [
            (kVK_ANSI_Comma, ",", .command, nil), (kVK_ANSI_Q, "q", .command, nil),
            (kVK_ANSI_F, "f", .command, .shortcut(.search)), (kVK_ANSI_I, "i", .command, .togglePreview),
            (kVK_ANSI_D, "d", .command, .shortcut(.favorite)), (kVK_ANSI_L, "l", .command, .shortcut(.lists)),
            (kVK_Delete, "\u{7f}", [.command, .option], .shortcut(.clear)), (kVK_Escape, "\u{1b}", [], .shortcut(.close)),
            (kVK_DownArrow, nil, [], .step(1)), (kVK_UpArrow, nil, [], .step(-1)),
            (kVK_Return, "\r", [], .confirm), (kVK_Return, "\r", .shift, .confirmText),
            (kVK_ANSI_KeypadEnter, "\r", .function, .confirm)
        ]
        for (code, chars, mods, expected) in directCases { XCTAssertEqual(route(code, chars, mods), expected) }

        XCTAssertEqual(route(kVK_Return, "\r", state: .init(commands: true, searching: false)), .runCommand)
        XCTAssertNil(route(kVK_Return, "\r", .shift, state: .init(commands: true, searching: false)))

        let cmdEnter = KeyboardSettings(confirm: .commandEnter)
        XCTAssertNil(route(kVK_Return, "\r", kb: cmdEnter))
        XCTAssertEqual(route(kVK_Return, "\r", .command, kb: cmdEnter), .confirm)
        XCTAssertEqual(route(kVK_Return, "\r", [.command, .shift], kb: cmdEnter), .confirmText)

        let tabConfirm = KeyboardSettings(confirm: .tab)
        XCTAssertEqual(route(kVK_Tab, "\t", kb: tabConfirm), .confirm)
        XCTAssertEqual(route(kVK_Tab, "\t", .shift, kb: tabConfirm), .confirmText)
    }
}
