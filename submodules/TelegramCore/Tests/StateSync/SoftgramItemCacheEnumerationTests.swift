import Foundation
import XCTest
import Postbox
@testable import TelegramCore

final class SoftgramItemCacheEnumerationTests: StateSyncTestCase {
    private func entry(_ value: String) -> CodableEntry {
        return CodableEntry(data: Data(value.utf8))
    }

    func testEnumerationIncludesEmptyKeyAndIsolatesSignedCollectionsWithinTransaction() {
        let empty = ItemCacheEntryId(collectionId: -1, key: ValueBoxKey(length: 0))
        let target = ItemCacheEntryId(collectionId: -1, key: ValueBoxKey("shared"))
        let lowerCollection = ItemCacheEntryId(collectionId: -2, key: ValueBoxKey("shared"))
        let upperCollection = ItemCacheEntryId(collectionId: 0, key: ValueBoxKey("shared"))
        let otherEmpty = ItemCacheEntryId(collectionId: 0, key: ValueBoxKey(length: 0))

        self.fixture.transaction { transaction -> Void in
            transaction.putItemCacheEntry(id: empty, entry: self.entry("empty"))
            transaction.putItemCacheEntry(id: target, entry: self.entry("target"))
            transaction.putItemCacheEntry(id: lowerCollection, entry: self.entry("lower"))
            transaction.putItemCacheEntry(id: upperCollection, entry: self.entry("upper"))
            transaction.putItemCacheEntry(id: otherEmpty, entry: self.entry("other empty"))

            var entries = transaction.getItemCacheEntries(collectionId: -1)
            XCTAssertEqual(Set(entries.map { $0.0 }), Set([empty, target]))
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: entries.map { ($0.0, $0.1.data) }), [empty: Data("empty".utf8), target: Data("target".utf8)])

            transaction.putItemCacheEntry(id: target, entry: self.entry("updated"))
            transaction.removeItemCacheEntry(id: empty)
            entries = transaction.getItemCacheEntries(collectionId: -1)
            XCTAssertEqual(entries.count, 1)
            XCTAssertEqual(entries[0].0, target)
            XCTAssertEqual(entries[0].1.data, Data("updated".utf8))
            XCTAssertEqual(transaction.getItemCacheEntries(collectionId: -2).map { $0.0 }, [lowerCollection])
            XCTAssertEqual(Set(transaction.getItemCacheEntries(collectionId: 0).map { $0.0 }), Set([upperCollection, otherEmpty]))
        }
    }
}
