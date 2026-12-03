import XCTest

@testable import ClickToKnow

/// 设置页数值输入的手输解析：合法值原样、非法值保留原值、越界收敛到边界。
/// 交互层（TextField + Stepper）不启动 GUI，这里只锁解析规则。
final class NumericInputTests: XCTestCase {
    func testParsesValidNumberIgnoringSurroundingWhitespace() {
        let range = 0...9999
        XCTAssertEqual(NumericInput.committedValue(from: "128", current: 8, range: range), 128)
        XCTAssertEqual(NumericInput.committedValue(from: "  128  ", current: 8, range: range), 128)
        XCTAssertEqual(NumericInput.committedValue(from: "0", current: 8, range: range), 0, "0 是合法值，不回退默认")
    }

    /// 空串 / 非数字 / 小数：保留当前生效值，不把 0 或默认值悄悄写进配置
    func testInvalidInputKeepsCurrentValue() {
        let range = 0...9999
        XCTAssertEqual(NumericInput.committedValue(from: "", current: 8, range: range), 8)
        XCTAssertEqual(NumericInput.committedValue(from: "  ", current: 8, range: range), 8)
        XCTAssertEqual(NumericInput.committedValue(from: "abc", current: 8, range: range), 8)
        XCTAssertEqual(NumericInput.committedValue(from: "12.5", current: 8, range: range), 8)
    }

    /// 越界取最近边界（负数收敛到下限，超大值收敛到上限）
    func testOutOfRangeClampsToNearestBound() {
        XCTAssertEqual(NumericInput.committedValue(from: "-5", current: 8, range: 0...9999), 0)
        XCTAssertEqual(NumericInput.committedValue(from: "100000", current: 8, range: 0...9999), 9999)
        XCTAssertEqual(NumericInput.committedValue(from: "5000", current: 200, range: 0...2000), 2000)
    }
}
