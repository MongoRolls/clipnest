import Foundation
import XCTest
@testable import ClipNestCore

final class BackupTests: XCTestCase {
    // 由独立的 Python plistlib、hashlib 和 AESGCM 实现生成，固定盐与 nonce 仅用于本样本。
    private let v1 = "Q0xJUE5FU1RCQUNLVVAxCgABAgMEBQYHCAkKCwwNDg8AAABvAAAAAAAAAAAAAAAAsOw+w/8jWsvCsXOdsBtxQxHRpl7FynU/UxSNASidxj3//9MhqXAaWhKmz0M8cVPfHKPfCxNf573TyYNmEFXYYoJRzxupIUttx/ZFLufZGKCiXx6IfnFSrIXhU5wnayiSZQJhAAAA7AAAAAAAAAAAAAAAAbpv2IjZUrAPdc7c4iGX6jFOsfgvlTT8ch/zjesyy9lNOmaZH1akk8wUmj+x+30qgC6REbt2tAtnzg4VPKpLVIhjN8QRT/7T3YOUeatiaH9s2J/VnSMqxJa5Kz6eMoR6eCwxc3NaLek0PVaWCdV7C8/FiRiqdMNRR+yAQ+Qf98WQJl9bnk78YQfMZyyivY6C+SMzlqbWSUNw6caKNmCq91S2wCuue92c8bf6gTFc9Q5vI6ICidhqD9S0NV8sUa13CUyal09PwdCcNqBy9xDiq2dbfDemC68C3dOwjK7j+2bYAAAAswAAAAAAAAAAAAAAAoVjEGEnoDx2adWFMizYq3APcvUbMbsQTgZKcIWR3Thl2iSqliZY5Wg4qiuD0FlqFUOVO5jjzkO3bSRLN61Vr0ZHhu1P+1gvYb+S7bRaAEp5jsNmMasX5ty3JL+RQuil9iAo1BUk6gQ8UFlUkh0g4gOBy3uNSnqIfJaSp6AUdlJjU+ydbAEqda3jjGoO9S+4w+/pfJiuKJIYE+DEOgEkZyb787AJ18T5AAAAUwAAAAAAAAAAAAAAA6H+w3ACNB4dzdtGt5NHQ0i2RpgEmhS65EF5qH0SEX73JLCwqNrP++/Xxwuyk+7MDdTQBmj000LbDDrh74qXAMKKGHYgyyOC"

    func testFrozenV1ArchiveAndTruncationRollback() throws {
        let (store, db, key) = try CoreTestFiles.store()
        let url = db.appendingPathExtension("clipnestbackup")
        let sample = try XCTUnwrap(Data(base64Encoded: v1))
        let existing = try store.save(.text("keep"))
        let version = store.favoritesVersion
        try sample.dropLast().write(to: url)
        XCTAssertThrowsError(try store.importBackup(from: url, password: "fixture-v1", decodeSettings: { $0 }))
        XCTAssertEqual(store.entries.map(\.id), [existing.id])
        XCTAssertEqual(store.favoritesVersion, version)
        XCTAssertTrue(store.favorites.isEmpty)
        let reopened = try HistoryStore(url: db, key: key)
        XCTAssertEqual(try reopened.load().map(\.id), [existing.id])
        try sample.write(to: url)
        XCTAssertThrowsError(try store.importBackup(from: url, password: "wrong", decodeSettings: { $0 }))
        XCTAssertEqual(try store.importBackup(from: url, password: "fixture-v1", decodeSettings: { $0 }), Data("freeze".utf8))
        let favorite = try XCTUnwrap(store.favorites.first)
        XCTAssertEqual(try store.payload(for: favorite.id), .text("frozen-v1"))
        XCTAssertEqual(try store.tags(for: favorite.id), ["frozen"])
        XCTAssertEqual(store.entries.map(\.id), [favorite.id, existing.id])
        XCTAssertEqual(favorite.date.timeIntervalSince1970, 1_735_689_600)
    }

    func testBackupMergesRichContentAndPreservesFavoriteOrder() throws {
        let (source, _, _) = try CoreTestFiles.store()
        let rich = Payload.text("hello", html: Data("<b>hello</b>".utf8), rtf: Data("{\\rtf1 hello}".utf8))
        let richID = try source.save(rich, sourceApp: "org.example.editor").id
        try source.addFavorite(richID)
        try source.setTags(["Work"], for: richID)
        let png = try Data(contentsOf: CoreTestFiles.project.appendingPathComponent("macOS/Resources/ClipNestIcon.png"))
        let (w, h) = try ClipImage.size(png)
        let image = Payload.image(png: png, width: w, height: h)
        let imageID = try source.save(image).id
        try source.addFavorite(imageID)
        _ = try source.saveOCRText("", for: imageID)
        try source.delete(imageID)
        let fileID = try source.save(.files(["/a", "/b"])).id
        let (destination, db, _) = try CoreTestFiles.store()
        let url = db.appendingPathExtension("clipnestbackup")
        let local = try destination.save(.text("local"))
        try destination.addFavorite(local.id)
        try source.exportBackup(to: url, password: "test password", settings: Data([2]), includeHistory: true)
        for _ in 0..<2 {
            XCTAssertEqual(try destination.importBackup(from: url, password: "test password", decodeSettings: { $0 }), Data([2]))
            XCTAssertEqual(destination.entries.map(\.id), [fileID, richID, local.id])
            XCTAssertEqual(destination.favorites.map(\.id), [local.id, richID, imageID])
            XCTAssertEqual(try destination.payload(for: richID), rich)
            XCTAssertEqual(try destination.payload(for: imageID), image)
            XCTAssertEqual(destination.cachedEntry(imageID)?.ocrText, "")
            XCTAssertEqual(try destination.tags(for: richID), ["Work"])
        }
    }

    func testInterruptedBackupCleanupOnlyRemovesOwnedDirectories() throws {
        let fs = FileManager.default, directory = try CoreTestFiles.database().deletingLastPathComponent()
        func workURL() -> URL { directory.appendingPathComponent(".clipnest-backup-" + UUID().uuidString) }
        let interrupted = workURL(), ordinaryFile = workURL(), link = workURL()
        let unrelated = directory.appendingPathComponent("保留")
        try fs.createDirectory(at: interrupted, withIntermediateDirectories: false)
        try fs.createDirectory(at: unrelated, withIntermediateDirectories: false)
        try Data([1]).write(to: ordinaryFile)
        try fs.createSymbolicLink(at: link, withDestinationURL: unrelated)
        try HistoryBackup.cleanInterrupted(in: directory)
        XCTAssertFalse(fs.fileExists(atPath: interrupted.path))
        XCTAssertEqual(try Data(contentsOf: ordinaryFile), Data([1]))
        XCTAssertTrue(fs.fileExists(atPath: unrelated.path))
        XCTAssertEqual(try fs.destinationOfSymbolicLink(atPath: link.path), unrelated.path)
    }

    func testEmptyBackupAndCancelledExportPreserveDestination() throws {
        let (store, db, _) = try CoreTestFiles.store()
        let url = db.appendingPathExtension("clipnestbackup")
        try store.exportBackup(to: url, password: "empty", settings: Data(), includeHistory: false)
        let bytes = try Data(contentsOf: url)
        XCTAssertEqual(try store.importBackup(from: url, password: "empty", decodeSettings: { $0 }), Data())
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertThrowsError(try store.exportBackup(to: url, password: "empty", settings: Data(), includeHistory: true,
                                                    checkCancellation: { throw CancellationError() }))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testExportKeepsSnapshotWhileLiveFavoriteChanges() throws {
        let (source, db, _) = try CoreTestFiles.store()
        let old = try source.save(.text("快照中的收藏"))
        try source.addFavorite(old.id)
        try source.setTags(["快照标签"], for: old.id)
        let output = db.deletingLastPathComponent().appendingPathComponent("exports", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let archive = output.appendingPathComponent("out.clipnestbackup")
        var changed = false
        try source.backupSource.export(to: archive, password: "export", settings: Data(), includeHistory: true) {
            // 原子写入使用的临时文件出现，表示已从数据库快照开始生成备份。
            if !changed, try !FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty {
                changed = true
                try source.removeFavorite(old.id)
                try source.delete(old.id)
                try source.save(.text("导出期间收录"))
            }
        }
        XCTAssertTrue(changed)
        XCTAssertTrue(source.favorites.isEmpty)
        let (restored, _, _) = try CoreTestFiles.store()
        _ = try restored.importBackup(from: archive, password: "export", decodeSettings: { $0 })
        XCTAssertEqual(restored.entries.map(\.id), [old.id])
        XCTAssertEqual(restored.favorites.first?.tags, ["快照标签"])
        XCTAssertEqual(try restored.payload(for: old.id), .text("快照中的收藏"))
    }

    func testCancellationDuringFinalMergeRollsBackOnlyTheImport() throws {
        let (source, db, _) = try CoreTestFiles.store()
        for i in 1...3 { try source.addFavorite(source.save(.text("备份收藏 \(i)")).id) }
        let archive = db.appendingPathExtension("clipnestbackup")
        try source.exportBackup(to: archive, password: "cancel", settings: Data(), includeHistory: true)
        let (live, url, key) = try CoreTestFiles.store()
        try live.load()
        let local = try live.save(.text("导入前"))
        var during: Entry?
        XCTAssertThrowsError(try live.backupSource.withPreparedImport(from: archive, password: "cancel", decodeSettings: { $0 },
                                                                      checkCancellation: {}) { stage in
            during = try live.save(.text("预处理期间收录"))
            try live.mergeBackup(stage) {
                if !live.favorites.isEmpty { throw CancellationError() }
            }
        }) { XCTAssertTrue($0 is CancellationError) }
        let expected = [try XCTUnwrap(during).id, local.id]
        XCTAssertEqual(live.entries.map(\.id), expected)
        XCTAssertTrue(live.favorites.isEmpty)
        let reopened = try HistoryStore(url: url, key: key)
        XCTAssertEqual(try reopened.load().map(\.id), expected)
        XCTAssertTrue(reopened.favorites.isEmpty)
    }

    func testHistoryImportUsesSpareCapacityAndChecksFingerprint() throws {
        let (source, db, _) = try CoreTestFiles.store()
        let (destination, _, _) = try CoreTestFiles.store()
        let url = db.appendingPathExtension("clipnestbackup")
        for i in 1..<Limits.defaultHistory { try destination.save(.text("local-\(i)")) }
        let localIDs = destination.entries.map(\.id)
        try source.save(.text("older"))
        let recent = try source.save(.files(["/一", "/é", "/three"]))
        try source.exportBackup(to: url, password: "test", settings: Data(), includeHistory: true)
        _ = try destination.importBackup(from: url, password: "test", decodeSettings: { $0 })
        XCTAssertEqual(destination.entries.map(\.id), [recent.id] + localIDs)

        try BackupArchive.write(to: url, password: "test") { stream in
            try stream.write(.init(kind: .preferences, settings: Data()))
            let record = try BackupArchive.Record(.text("changed"), source: nil, ocr: nil, tags: [])
            try stream.write(.init(kind: .favorite, id: recent.id, date: recent.date, record: record))
            try stream.write(.init(kind: .end))
        }
        XCTAssertThrowsError(try destination.importBackup(from: url, password: "test", decodeSettings: { $0 }))
        XCTAssertTrue(destination.favorites.isEmpty)
        XCTAssertEqual(destination.entries.map(\.id), [recent.id] + localIDs)
    }

    func testLocalFavoriteReferencesAndMissingMetadataSurviveMerge() throws {
        let (source, db, _) = try CoreTestFiles.store(), (live, liveDB, key) = try CoreTestFiles.store()
        let imageData = try Data(contentsOf: CoreTestFiles.project.appendingPathComponent("macOS/Resources/ClipNestIcon.png"))
        let size = try ClipImage.size(imageData), image = Payload.image(png: imageData, width: size.0, height: size.1)
        let photo = try source.save(image, sourceApp: "org.example.source")
        try source.setTags(["备份"], for: photo.id)
        _ = try source.saveOCRText("图片文字", for: photo.id)
        try live.save(image)
        try live.addFavorite(photo.id)
        try live.setTags(["本机"], for: photo.id)
        let archive = db.appendingPathExtension("clipnestbackup")
        try source.exportBackup(to: archive, password: "metadata", settings: Data(), includeHistory: true)
        _ = try live.importBackup(from: archive, password: "metadata", decodeSettings: { $0 })
        for entry in [try XCTUnwrap(live.entries.first), try XCTUnwrap(live.favorites.first)] {
            XCTAssertEqual(entry.ocrText, "图片文字")
            XCTAssertEqual(entry.sourceAppBundleID, "org.example.source")
            XCTAssertEqual(entry.tags, ["本机", "备份"])
        }
        try live.delete(photo.id)
        let date = Date(timeIntervalSince1970: 1_700_000_001)
        try BackupArchive.write(to: archive, password: "reference") { stream in
            try stream.write(.init(kind: .preferences, settings: Data()))
            try stream.write(.init(kind: .history, id: photo.id, date: date))
            try stream.write(.init(kind: .end))
        }
        _ = try live.importBackup(from: archive, password: "reference", decodeSettings: { $0 })
        let reopened = try HistoryStore(url: liveDB, key: key)
        XCTAssertEqual(try reopened.load().first?.date, date)
        XCTAssertEqual(reopened.entries.first?.ocrText, "图片文字")
        XCTAssertEqual(try reopened.payload(for: photo.id), image)
        XCTAssertEqual(reopened.favorites.first?.tags, ["本机", "备份"])
    }
}
