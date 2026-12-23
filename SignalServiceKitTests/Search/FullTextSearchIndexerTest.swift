//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import GRDB
import LibSignalClient
import XCTest

@testable import SignalServiceKit

final class FullTextSearchIndexerTest: SSKBaseTest {

    override func setUp() {
        super.setUp()
        write { tx in
            (DependenciesBridge.shared.registrationStateChangeManager as! RegistrationStateChangeManagerImpl).registerForTests(
                localIdentifiers: .forUnitTests,
                tx: tx,
            )
        }
    }

    // MARK: - Helpers

    private var databaseStorage: SDSDatabaseStorage { SSKEnvironment.shared.databaseStorageRef }

    private func insertIncomingMessage(body: String?) -> TSIncomingMessage {
        write { tx in
            let authorAci = Aci.randomForTesting()
            let thread = TSContactThread.getOrCreateThread(
                withContactAddress: SignalServiceAddress(authorAci),
                transaction: tx,
            )
            let message = TSIncomingMessageBuilder.withDefaultValues(
                thread: thread,
                authorAci: authorAci,
                messageBody: body.map { AttachmentContentValidatorMock.mockValidatedBody($0) },
            ).build()
            message.anyInsert(transaction: tx)
            return message
        }
    }

    private struct IndexedRow: Equatable {
        let rowId: Int64
        let content: String
    }

    private func indexedRow(for message: TSMessage) -> IndexedRow? {
        databaseStorage.read { tx in
            let row = failIfThrows {
                try Row.fetchOne(
                    tx.database,
                    sql: """
                    SELECT id, \(FullTextSearchIndexer.ftsContentColumn)
                    FROM \(FullTextSearchIndexer.contentTableName)
                    WHERE \(FullTextSearchIndexer.collectionColumn) = 'TSInteraction'
                    AND \(FullTextSearchIndexer.uniqueIdColumn) = ?
                    """,
                    arguments: [message.uniqueId],
                )
            }
            return row.map { IndexedRow(rowId: $0[0], content: $0[1]) }
        }
    }

    private func searchMessageIds(_ searchText: String) -> [String] {
        databaseStorage.read { tx in
            var result = [String]()
            FullTextSearchIndexer.search(for: searchText, maxResults: 10, tx: tx) { message, _, _ in
                result.append(message.uniqueId)
            }
            return result
        }
    }

    /// Fails if the FTS index is inconsistent with its content table.
    private func assertFTSIndexIsConsistent(file: StaticString = #filePath, line: UInt = #line) {
        let table = FullTextSearchIndexer.ftsTableName
        let error: Error? = write { tx in
            do {
                try tx.database.execute(sql: "INSERT INTO \(table)(\(table), rank) VALUES ('integrity-check', 1)")
                return nil
            } catch {
                return error
            }
        }
        XCTAssertNil(error, "FTS integrity check failed", file: file, line: line)
    }

    // MARK: - Tests

    func testMarkingAsReadDoesNotRewriteIndexRow() throws {
        let message = insertIncomingMessage(body: "Pick up the marmalade")
        let originalRow = try XCTUnwrap(indexedRow(for: message))

        // Marking as read updates the message (and so calls
        // FullTextSearchIndexer.update) without changing its text.
        write { tx in
            message.markAsRead(
                atTimestamp: Date.ows_millisecondTimestamp(),
                thread: message.thread(tx: tx)!,
                circumstance: .onLinkedDevice,
                shouldClearNotifications: false,
                transaction: tx,
            )
        }

        XCTAssertEqual(indexedRow(for: message), originalRow, "Index row should not be rewritten")
        XCTAssertEqual(searchMessageIds("marmalade"), [message.uniqueId])
        assertFTSIndexIsConsistent()
    }

    func testUpdateWithChangedContentReindexes() throws {
        let message = insertIncomingMessage(body: "Pick up the marmalade")
        let originalRow = try XCTUnwrap(indexedRow(for: message))

        write { tx in
            message.update(withMessageBody: "Pick up the jam", transaction: tx)
        }

        let updatedRow = try XCTUnwrap(indexedRow(for: message))
        XCTAssertNotEqual(updatedRow.rowId, originalRow.rowId)
        XCTAssertEqual(updatedRow.content, FullTextSearchIndexer.normalizeText("Pick up the jam"))
        XCTAssertEqual(searchMessageIds("marmalade"), [])
        XCTAssertEqual(searchMessageIds("jam"), [message.uniqueId])
        assertFTSIndexIsConsistent()
    }

    func testUpdateWithBodyChangeThatNormalizesToSameContentDoesNotRewriteIndexRow() throws {
        let message = insertIncomingMessage(body: "Pick up the marmalade")
        let originalRow = try XCTUnwrap(indexedRow(for: message))

        // The comparison is against normalized content, so a body change that
        // normalizes to the same content doesn't need a reindex.
        write { tx in
            message.update(withMessageBody: "  Pick up the marmalade  ", transaction: tx)
        }

        XCTAssertEqual(indexedRow(for: message), originalRow)
        XCTAssertEqual(searchMessageIds("marmalade"), [message.uniqueId])
        assertFTSIndexIsConsistent()
    }

    func testUpdateRemovesIndexRowWhenBodyIsRemoved() {
        let message = insertIncomingMessage(body: "Pick up the marmalade")
        XCTAssertNotNil(indexedRow(for: message))

        write { tx in
            message.update(withMessageBody: nil, transaction: tx)
        }

        XCTAssertNil(indexedRow(for: message))
        XCTAssertEqual(searchMessageIds("marmalade"), [])
        assertFTSIndexIsConsistent()
    }

    func testUpdateRemovesIndexRowForPastEditRevision() {
        let message = insertIncomingMessage(body: "Pick up the marmalade")
        XCTAssertNotNil(indexedRow(for: message))

        write { tx in
            message.anyUpdateMessage(transaction: tx) { $0.editState = .pastRevision }
        }

        XCTAssertNil(indexedRow(for: message))
        XCTAssertEqual(searchMessageIds("marmalade"), [])
        assertFTSIndexIsConsistent()
    }

    func testUpdateRemovesIndexRowForRemotelyDeletedMessage() {
        let message = insertIncomingMessage(body: "Pick up the marmalade")
        XCTAssertNotNil(indexedRow(for: message))

        write { tx in
            message.updateWithRemotelyDeletedAndRemoveRenderableContent(with: tx)
        }

        XCTAssertNil(indexedRow(for: message))
        XCTAssertEqual(searchMessageIds("marmalade"), [])
        assertFTSIndexIsConsistent()
    }

    func testUpdateLeavesUnindexedMessageUnindexed() {
        let message = insertIncomingMessage(body: nil)
        XCTAssertNil(indexedRow(for: message))

        write { tx in
            message.markAsRead(
                atTimestamp: Date.ows_millisecondTimestamp(),
                thread: message.thread(tx: tx)!,
                circumstance: .onLinkedDevice,
                shouldClearNotifications: false,
                transaction: tx,
            )
        }

        XCTAssertNil(indexedRow(for: message))
        assertFTSIndexIsConsistent()
    }

    func testUpdateIndexesMessageMissingFromIndex() {
        let message = insertIncomingMessage(body: "Pick up the marmalade")
        write { tx in
            FullTextSearchIndexer.delete(message, tx: tx)
        }
        XCTAssertNil(indexedRow(for: message))

        write { tx in
            FullTextSearchIndexer.update(message, tx: tx)
        }

        XCTAssertEqual(indexedRow(for: message)?.content, FullTextSearchIndexer.normalizeText("Pick up the marmalade"))
        XCTAssertEqual(searchMessageIds("marmalade"), [message.uniqueId])
        assertFTSIndexIsConsistent()
    }
}
