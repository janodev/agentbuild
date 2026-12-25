import AgentBuildCore
import Darwin
import Foundation
import Testing

@Suite("Result bundle tree")
struct ResultBundleTreeTests {
    private static let files = ["Info.plist", "Data/data.0"]
    private static let mutations = ["bytes", "permissions", "flags", "date", "attribute", "link", "rename", "replace"]

    @Test(arguments: [false, true])
    func readingFilesIsNotAMutation(isPreparation: Bool) throws {
        let fixture = try TreeFixture(fileCount: 50)
        defer { fixture.remove() }
        let tree = try fixture.tree(allowsRootSQLitePreparation: isPreparation)
        for file in fixture.files { try fixture.setAccessTime(file) }
        try tree.validateUnchanged()
        try tree.revalidate()
        #expect(try tree.readFile(relativePath: "Info.plist", maximumBytes: 64) == Data("original".utf8))
    }

    @Test(arguments: files, mutations)
    func restoredChangesStillCount(file: String, mutation: String) throws {
        // The preparation tree does not watch writes to the root, so there the
        // file's own identity has to reveal the change.
        for isPreparation in [false, true] {
            let fixture = try TreeFixture(fileCount: 1)
            defer { fixture.remove() }
            let tree = try fixture.tree(allowsRootSQLitePreparation: isPreparation)
            try tree.revalidate()
            try fixture.changeAndRestore(file, mutation)
            #expect(try Data(contentsOf: fixture.url(file)) == Data("original".utf8))
            for _ in 0..<2 {
                #expect(throws: ResultBundleFailure.self) { try tree.validateUnchanged() }
                #expect(throws: ResultBundleFailure.self) { try tree.revalidate() }
                #expect(throws: ResultBundleFailure.self) { try tree.readFile(relativePath: file, maximumBytes: 64) }
            }
        }
    }

    @Test func onlyIndexFilesMayAppearDuringPreparation() throws {
        let fixture = try TreeFixture(fileCount: 1)
        defer { fixture.remove() }
        let tree = try fixture.tree(allowsRootSQLitePreparation: true)
        try fixture.write("database.sqlite3")
        try tree.validateSQLitePreparation()
        try fixture.write("other")
        #expect(throws: ResultBundleFailure(operation: "unexpected result indexing entry", code: EPROTO)) {
            try tree.validateSQLitePreparation()
        }
    }

    @Test func keepsOnlyDirectoriesOpen() throws {
        // More entries than the former limit of 4,096.
        let fixture = try TreeFixture(fileCount: 5_000)
        defer { fixture.remove() }
        let tree = try fixture.tree()
        #expect(tree.records.count == 5_003)
        #expect(fixture.openPaths() == [fixture.result, fixture.result + "/Data"])
        try tree.revalidate()
        #expect(fixture.openPaths() == [fixture.result, fixture.result + "/Data"])
    }

    @Test func entryLimitIncludesTheRoot() throws {
        let fixture = try TreeFixture(fileCount: 6)
        defer { fixture.remove() }
        // The root, Info.plist, Data and six files.
        #expect(try fixture.tree(maximumEntries: 9).records.count == 9)
        #expect(throws: ResultBundleFailure(operation: "result tree entry limit", code: EFBIG)) {
            try fixture.tree(maximumEntries: 8)
        }
        #expect(fixture.openPaths().isEmpty)
    }

    @Test func directoryLimitProtectsOpenFiles() throws {
        try ResultBundleTree.ensureDescriptorBudget()
        let fixture = try TreeFixture(fileCount: 0)
        defer { fixture.remove() }
        // The root and Data are directories too.
        for index in 0..<(ResultBundleTree.maximumDirectories - 2) { try fixture.makeDirectory("Data/\(index)") }
        #expect(try fixture.tree().records.count == ResultBundleTree.maximumDirectories + 1)
        try fixture.makeDirectory("Data/extra")
        #expect(throws: ResultBundleFailure(operation: "result tree directory limit", code: EFBIG)) { try fixture.tree() }
        #expect(fixture.openPaths().isEmpty)
    }
}

private struct TreeFixture {
    let parent: String
    let files: [String]
    var result: String { parent + "/result.xcresult" }

    init(fileCount: Int) throws {
        // The kernel reports open files by their real path.
        let temporary = try #require(realpath(NSTemporaryDirectory(), nil))
        defer { free(temporary) }
        parent = String(cString: temporary) + "/result-tree-" + UUID().uuidString
        files = ["Info.plist"] + (0..<fileCount).map { "Data/data.\($0)" }
        try FileManager.default.createDirectory(atPath: parent + "/result.xcresult/Data", withIntermediateDirectories: true)
        for file in files { try write(file) }
    }

    func remove() { try? FileManager.default.removeItem(atPath: parent) }
    func url(_ file: String) -> URL { URL(filePath: result + "/" + file) }

    func tree(maximumEntries: Int = ResultBundleTree.maximumEntries,
              allowsRootSQLitePreparation: Bool = false) throws -> ResultBundleTree {
        let descriptor = open(parent, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(descriptor >= 0)
        // The tree borrows its parent, which these tests keep open until the process ends.
        return try ResultBundleTree(parent: descriptor, name: "result.xcresult", maximumEntries: maximumEntries,
                                    allowsRootSQLitePreparation: allowsRootSQLitePreparation)
    }

    func write(_ file: String, _ text: String = "original") throws {
        try Data(text.utf8).write(to: url(file))
        try #require(chmod(url(file).path, 0o600) == 0)
    }

    func makeDirectory(_ name: String) throws {
        try #require(mkdir(url(name).path, 0o700) == 0)
    }

    func changeAndRestore(_ file: String, _ mutation: String) throws {
        let path = url(file).path
        var before = stat()
        try #require(lstat(path, &before) == 0)
        switch mutation {
        case "bytes":
            let descriptor = open(path, O_WRONLY)
            try #require(descriptor >= 0)
            defer { close(descriptor) }
            try #require(pwrite(descriptor, "modified", 8, 0) == 8)
            try #require(pwrite(descriptor, "original", 8, 0) == 8)
        case "permissions":
            try #require(chmod(path, 0o640) == 0)
            try #require(chmod(path, 0o600) == 0)
        case "flags":
            try #require(chflags(path, UInt32(UF_HIDDEN)) == 0)
            try #require(chflags(path, 0) == 0)
        case "date":
            var other = [timespec(tv_sec: 100, tv_nsec: 0), timespec(tv_sec: 100, tv_nsec: 0)]
            try #require(utimensat(AT_FDCWD, path, &other, 0) == 0)
        case "attribute":
            try #require(setxattr(path, "test", "x", 1, 0, 0) == 0)
            try #require(removexattr(path, "test", 0) == 0)
        case "link":
            try #require(link(path, parent + "/link") == 0)
            try #require(unlink(parent + "/link") == 0)
        case "rename":
            try #require(rename(path, parent + "/moved") == 0)
            try #require(rename(parent + "/moved", path) == 0)
        case "replace":
            try #require(unlink(path) == 0)
            try write(file)
        default: Issue.record("Unknown mutation")
        }
        // Setting a date is a change of its own. Do it only where the mutation
        // altered the date, so that the others have to be noticed by themselves.
        if ["bytes", "date", "replace"].contains(mutation) {
            var dates = [before.st_atimespec, before.st_mtimespec]
            try #require(utimensat(AT_FDCWD, path, &dates, 0) == 0)
        }
        var after = stat()
        try #require(lstat(path, &after) == 0)
        try #require(after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec)
        try #require(after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec)
    }

    /// Sets the access time as a read would, which reports an attribute event.
    func setAccessTime(_ file: String) throws {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = attrgroup_t(ATTR_CMN_ACCTIME)
        var time = timespec(tv_sec: 100, tv_nsec: 0)
        try #require(setattrlist(url(file).path, &attributes, &time, MemoryLayout<timespec>.size, 0) == 0)
    }

    /// Paths this process has open inside the result.
    func openPaths() -> Set<String> {
        var paths: Set<String> = []
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        for descriptor in 0..<getdtablesize() where fcntl(descriptor, F_GETPATH, &buffer) == 0 {
            let path = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            if path.hasPrefix(result) { paths.insert(path) }
        }
        return paths
    }
}
