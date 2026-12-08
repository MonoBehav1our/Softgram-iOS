import XCTest
@testable import TelegramCore

final class ShadowStorageSettingsTests: XCTestCase {
    func testSecretChatRetentionRequiresAnExplicitChoice() {
        XCTAssertFalse(ShadowStorageSettings.defaultEnabled(.secretChats))
        XCTAssertTrue(ShadowStorageSettings.defaultEnabled(.deletedMessages))
        XCTAssertTrue(ShadowStorageSettings.defaultEnabled(.editHistory))
    }
}
