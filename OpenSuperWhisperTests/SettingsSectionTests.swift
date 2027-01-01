import AppKit
import KeyboardShortcuts
import XCTest
@testable import OpenSuperWhisper

final class SettingsSectionTests: XCTestCase {
    func testEverySectionHasATitleAndAnExistingSymbol() {
        XCTAssertEqual(SettingsSection.allCases.first, .general)
        let symbols = SettingsSection.allCases.map(\.icon) + RecordingTrigger.allCases.map(\.icon)
            + ["hare", "waveform", "leaf"]
        for symbol in symbols {
            XCTAssertNotNil(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), symbol)
        }
    }

    @MainActor
    func testEveryStatusMenuItemGetsAnIcon() {
        let menu = NSMenu()
        for title in AppDelegate.menuIcons.keys { menu.addItem(withTitle: title, action: nil, keyEquivalent: "") }
        menu.addItem(.separator())
        AppDelegate.addIcons(to: menu)
        for item in menu.items where !item.isSeparatorItem { XCTAssertNotNil(item.image, item.title) }
    }

    func testTriggerFollowsTheStoredHotkeys() {
        XCTAssertEqual(RecordingTrigger(modifier: .none, mouse: .none), .keyCombination)
        XCTAssertEqual(RecordingTrigger(modifier: .rightOption, mouse: .none), .modifier)
        XCTAssertEqual(RecordingTrigger(modifier: .none, mouse: .middle), .mouse)
    }

    func testCombinationHighlightsItsKeyAndModifiers() {
        let shortcut = KeyboardShortcuts.Shortcut(.backtick, modifiers: [.option, .command])
        XCTAssertEqual(RecordingTrigger.keyCodes(for: shortcut),
                       [50, ModifierKey.leftOption.keyCode, ModifierKey.leftCommand.keyCode])
        XCTAssertEqual(RecordingTrigger.keyCodes(for: nil), [])
    }
}

@MainActor
final class TinyLanguageListTests: XCTestCase {
    func testAvailableLanguagesLeaveOutInstalledOnesAndStartWithTheUsersOwn() throws {
        let pack = try XCTUnwrap(TinyCatalog.packs.first { $0.languages.contains("ru") })
        let all = TinyLanguageList.available(installed: [], query: "", local: "ru")
        XCTAssertEqual(all.first, "ru")
        XCTAssertEqual(Set(all).count, all.count)

        let rest = TinyLanguageList.available(installed: [pack], query: "", local: "ru")
        XCTAssertTrue(Set(rest).isDisjoint(with: pack.languages))
        XCTAssertEqual(rest.count, all.count - Set(pack.languages).count)
    }

    func testSearchMatchesTheLanguageName() {
        XCTAssertEqual(TinyLanguageList.available(installed: [], query: "vietnam", local: "en"), ["vi"])
        XCTAssertEqual(TinyLanguageList.available(installed: [], query: "no such language", local: "en"), [])
    }
}
