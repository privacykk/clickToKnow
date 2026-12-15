import XCTest

@testable import ClickToKnow

/// 共享 session（阶段四 4.1）：Provider / Fetcher 的 `session:` 默认参数必须拿到同一个 session，
/// 且保留压低的超时——每次查询新建 session 意味着每次都要重做 TCP + TLS 握手，
/// 划词是高频短请求场景，握手开销比请求本身还显眼。
final class LLMProviderSupportSessionTests: XCTestCase {
    /// 默认参数必须走共享实例（否则 6 处默认参数仍各自新建 session，等于没改）
    func test_makeSessionReturnsTheSharedSession() {
        XCTAssertTrue(LLMProviderSupport.makeSession() === LLMProviderSupport.shared)
        XCTAssertTrue(LLMProviderSupport.makeSession() === LLMProviderSupport.makeSession())
    }

    /// 超时配置不能被共享改造顺手改掉：卡住时悬浮窗要尽快给结果，而不是拖到 60s
    func test_sharedSessionKeepsTightTimeouts() {
        let configuration = LLMProviderSupport.shared.configuration
        XCTAssertEqual(configuration.timeoutIntervalForRequest, 20)
        XCTAssertEqual(configuration.timeoutIntervalForResource, 45)
    }
}
