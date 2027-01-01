import AppKit
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

@MainActor
final class IndicatorLiveTextTests: XCTestCase {
    private func width(_ text: String) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold)]).width
    }

    func testShortTextIsShownWhole() {
        XCTAssertEqual(IndicatorWindow.lastWords(of: "Hello world"), "Hello world")
        XCTAssertEqual(IndicatorWindow.lastWords(of: ""), "")
    }

    func testLongTextKeepsOnlyTheLastWholeWordsThatFit() {
        let text = "Сделай так, чтобы индикатор был\nмаленький, как раньше"
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let shown = IndicatorWindow.lastWords(of: text)
        let count = shown.split(separator: " ").count

        XCTAssertEqual(shown, words.suffix(count).joined(separator: " "))
        XCTAssertLessThanOrEqual(width(shown), IndicatorWindow.textWidth)
        XCTAssertGreaterThan(width(words.suffix(count + 1).joined(separator: " ")), IndicatorWindow.textWidth)
    }

    func testOverlongLastWordIsKept() {
        let word = String(repeating: "語", count: 40)
        XCTAssertEqual(IndicatorWindow.lastWords(of: "before " + word), word)
    }

    func testLiveTextDoesNotEnlargeTheIndicator() {
        let viewModel = IndicatorViewModel()
        defer { viewModel.cleanup() }
        viewModel.state = .recording
        viewModel.liveText = String(repeating: "long live transcript ", count: 9)
        let view = NSHostingView(rootView: IndicatorWindow(viewModel: viewModel))
        XCTAssertEqual(view.fittingSize, IndicatorWindow.windowSize)
    }
}
