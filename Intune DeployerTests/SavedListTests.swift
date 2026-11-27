import Foundation
import Testing
@testable import Intune_Deployer

@MainActor
@Suite("Saved lists")
struct SavedListTests {
    @Test("A save that fails is said, and the next save that succeeds clears it")
    func failedSaveIsReported() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "IntuneDeployerTests-savedlist-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        let list = SavedList<String>(fileURL: folder.appending(path: "item-edits.json"), name: "item edits")
        #expect(list.load().isEmpty)
        list.save(["one"])
        #expect(list.saveProblem == nil)

        // the folder can't be written (as with a full disk)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        list.save(["one", "two"])
        #expect(list.saveProblem?.hasPrefix("The item edits couldn’t be saved, so the last change is lost when the app quits") == true,
                "\(list.saveProblem ?? "nil")")
        #expect(list.problem == nil, "a failed save doesn't stop later saves")

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        list.save(["one", "two"])
        #expect(list.saveProblem == nil)
        #expect(list.load() == ["one", "two"])
    }
}
