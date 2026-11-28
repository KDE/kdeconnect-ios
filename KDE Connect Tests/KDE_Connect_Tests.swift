/*
 * SPDX-FileCopyrightText: 2021 Lucas Wang <lucas.wang@tuta.io>
 *
 * SPDX-License-Identifier: GPL-2.0-only OR GPL-3.0-only OR LicenseRef-KDE-Accepted-GPL
 */

// Original header below:
//
//  KDE_Connect_Tests.swift
//  KDE Connect Tests
//
//  Created by Lucas Wang on 2021-06-17.
//

import XCTest
@testable import KDE_Connect

// Intentional naming matching app target name
// swiftlint:disable:next type_name
class KDE_Connect_Tests: XCTestCase {
    override func setUpWithError() throws {
        // Put setup code here. This method is called before the invocation of each test method in the class.
    }

    override func tearDownWithError() throws {
        // Put teardown code here. This method is called after the invocation of each test method in the class.
    }

    func testExample() throws {
        // This is an example of a functional test case.
        // Use XCTAssert and related functions to verify your tests produce the correct results.
    }

    func testShareHandoffRecovery() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let batch = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let item = batch.appendingPathComponent("0", isDirectory: true)
        try FileManager.default.createDirectory(at: item, withIntermediateDirectories: true)
        let file = item.appendingPathComponent("photo.jpg")
        try Data([1, 2, 3]).write(to: file)

        // An app launched while the extension is copying must not import the batch.
        XCTAssertTrue(ShareExtensionInbox.pendingBatchDirectories(in: root).isEmpty)
        try ShareExtensionInbox.markBatchReady(batch)

        // Recovery reads persisted state without receiving an open-URL event.
        XCTAssertEqual(ShareExtensionInbox.pendingBatchDirectories(in: root).map(\.lastPathComponent), [batch.lastPathComponent])
        let recoveredFiles = ShareExtensionInbox.files(inBatch: batch)
        XCTAssertEqual(recoveredFiles.map(\.lastPathComponent), [file.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(recoveredFiles.first)), Data([1, 2, 3]))
#if !os(macOS)
        XCTAssertEqual(PendingShare(batchDirectory: batch)?.files, recoveredFiles)
#endif

        // Sending clears the handoff but keeps the payload available to the transfer.
        ShareExtensionInbox.markBatchHandled(batch)
        XCTAssertTrue(ShareExtensionInbox.pendingBatchDirectories(in: root).isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), Data([1, 2, 3]))
#if !os(macOS)
        XCTAssertNil(PendingShare(batchDirectory: batch))
#endif
    }

    func testCancelledShareIsNotRecovered() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let batch = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try ShareExtensionInbox.markBatchReady(batch)
        ShareExtensionInbox.removeBatch(batch)

        XCTAssertTrue(ShareExtensionInbox.pendingBatchDirectories(in: root).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: batch.path))
    }

    func testPerformanceExample() throws {
        // This is an example of a performance test case.
        self.measure {
            // Put the code you want to measure the time of here.
        }
    }
}
