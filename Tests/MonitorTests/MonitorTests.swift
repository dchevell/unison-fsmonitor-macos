import CoreServices
import Foundation
import Testing

@testable import Monitor

@MainActor
struct MonitorTests {
  private let files = FileManager.default
  private let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    .appendingPathComponent(UUID().uuidString)

  @Test func protocolAndEncoding() throws {
    var lines: [String] = []
    let monitor = Monitor { lines.append($0) }
    try monitor.command("VERSION 1")
    try monitor.command("RESET absent")
    try monitor.command("START r%201 \(quote(temp.path)) ")
    try monitor.command("DIR ")
    try monitor.command("DIR space%20%25%0a%09+%23/%C3%A9")
    try monitor.command("DONE")
    try monitor.command("WAIT r%201")
    try monitor.command("WAIT other")
    try monitor.command("CHANGES r%201")
    try monitor.command("RESET r%201")
    try monitor.command("CHANGES r%201")
    #expect(lines == ["VERSION 1", "OK", "OK", "OK", "DONE", "DONE"])
    try monitor.command("START r \(quote(temp.path))")
    try monitor.command("DIR")
    try monitor.command("LINK")
    try monitor.command("DONE")
    #expect(lines.suffix(3) == ["OK", "OK", "OK"])
    let special = "a/💻 %#+\n\t/\u{301}x"
    #expect(quote(special).removingPercentEncoding == special)
    #expect(components(special) == ["a", "💻 %#+\n\t", "\u{301}x"])
    for bad in [
      "", "BOGUS", "DIR x", "DONE", "START x", "START r /x ../x",
      "START x relative ", "RESET %", "WAIT %GG", "WAIT %00",
    ] {
      #expect(throws: MonitorError.self) { try monitor.command(bad) }
    }
    #expect(throws: MonitorError.self) { try Monitor { _ in }.command("VERSION 2") }
  }

  @Test func snapshotsAndPressure() {
    var dirty = Changes()
    dirty.insert(["foo", "bar"])
    dirty.insert(["foo"])
    dirty.insert(["foo"])
    dirty.insert(["foobar"])
    let first = dirty.take()
    dirty.insert(["foo", "later"])
    #expect(first == [["foo"], ["foobar"]])
    #expect(dirty.take() == [["foo", "later"]])
    #expect(dirty.isEmpty)
  }

  @Test func overflowKeepsUnrelatedChangesSeparate() {
    var dirty = Changes()
    for i in 0..<4096 { dirty.insert(["busy", String(i)]) }
    dirty.insert(["busy", "0"])
    #expect(dirty.take().count == 4096)

    dirty.insert(["keep", "file"])
    for i in 0..<6000 { dirty.insert(["busy", "build", String(i)]) }
    dirty.insert(["other", "a"])
    dirty.insert(["other", "b"])
    #expect(dirty.take() == [["busy", "build"], ["keep", "file"], ["other"]])

    for i in 0..<4097 { dirty.insert([String(i), "file"]) }
    dirty.insert(["later"])
    #expect(dirty.take() == [[]])
    dirty.insert(["file"])
    dirty.insert([])
    #expect(dirty.take() == [[]])
    #expect(dirty.isEmpty)
  }

  @Test func lossAndCoalescing() async throws {
    try files.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: temp) }
    let base = temp.appendingPathComponent("scope")
    try files.createDirectory(at: base, withIntermediateDirectories: false)
    var changes: [Path] = []
    let watch = try Watch(root: components(temp.path), logical: ["scope"], follow: false) {
      changes.append($0)
    }
    let physical = absolute(try Directory(base.path).path)
    let scan = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
    try watch.event(physical + "/nested", flags: scan)
    #expect(changes == [["scope", "nested"]])
    try watch.event(physical + "/alias", flags: UInt32(kFSEventStreamEventFlagItemIsHardlink))
    #expect(changes.last == ["scope"])
    for flag in [
      kFSEventStreamEventFlagUserDropped, kFSEventStreamEventFlagKernelDropped,
      kFSEventStreamEventFlagEventIdsWrapped, kFSEventStreamEventFlagRootChanged,
      kFSEventStreamEventFlagMount, kFSEventStreamEventFlagUnmount,
    ] {
      changes.removeAll()
      try watch.event(physical + "/possibly-misleading", flags: UInt32(flag))
      #expect(changes == [["scope"]])
    }
    // Even without a path, we need to pick up the replacement directory.
    try files.removeItem(at: base)
    changes.removeAll()
    try watch.event(nil, flags: scan)
    #expect(changes == [["scope"]])
    // These are real FSEvents from here on. Seeing the directory come
    // back is only half the test. We also need to see a file inside it.
    defer { withExtendedLifetime(watch) {} }
    changes.removeAll()
    try files.createDirectory(at: base, withIntermediateDirectories: false)
    for _ in 0..<60 where changes.isEmpty { try await Task.sleep(nanoseconds: 50_000_000) }
    #expect(changes.contains(["scope"]))
    try Data("new".utf8).write(to: base.appendingPathComponent("independent"))
    let expected = ["scope", "independent"]
    for _ in 0..<60 where !changes.contains(expected) {
      try await Task.sleep(nanoseconds: 50_000_000)
    }
    #expect(changes.contains(expected))
  }

  @Test func failedRecoveryThrows() throws {
    try files.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: temp) }
    let watch = try Watch(root: components(temp.path), logical: ["link"], follow: true) { _ in }
    try files.createSymbolicLink(atPath: temp.path + "/link", withDestinationPath: "link")
    #expect(throws: MonitorError.self) { try watch.event(nil, flags: 0) }
  }

  @Test func readLinkTarget() throws {
    let target = String(repeating: "../café and tea/", count: 40) + "💻"
    try files.createSymbolicLink(atPath: temp.path, withDestinationPath: target)
    defer { try? files.removeItem(at: temp) }
    #expect(try linkTarget(temp.path) == target)
  }

  @Test func linkReplacedDuringLookup() throws {
    try files.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: temp) }
    let path = try Directory(temp.path).path + ["current"]
    let name = absolute(path)
    for replace in [false, true] {
      try files.createSymbolicLink(atPath: name, withDestinationPath: "old")
      let location = try Location(path, follow: true) { link in
        #expect(link == name)
        try files.removeItem(atPath: link)
        if replace { try Data().write(to: URL(fileURLWithPath: link)) }
        return try linkTarget(link)
      }
      #expect(location.directory.path == path.dropLast())
      #expect(location.child == "current")
      #expect(location.dependencies.isEmpty)
    }
  }

  @Test func linkLookupHasABoundedRetry() throws {
    try files.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: temp) }
    let path = try Directory(temp.path).path + ["current"]
    try files.createSymbolicLink(atPath: absolute(path), withDestinationPath: "target")
    var attempts = 0
    #expect(throws: MonitorError.self) {
      try Location(path, follow: true) { _ in
        attempts += 1
        return try linkTarget(absolute(path + ["missing"]))
      }
    }
    #expect(attempts == 9)
  }

  @Test func caseAndNormalization() throws {
    let dir = temp.appendingPathComponent("Café")
    try files.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: temp) }
    let location = try Location(components(dir.path), follow: false)
    let parent = try Directory(temp.path).path
    #expect(location.directory.matches(parent + ["Cafe\u{301}", "child"]))
    #expect(location.directory.matches(parent + ["CAFÉ"]) == !location.directory.caseSensitive)
    #expect(!location.directory.matches(parent + ["Caféteria"]))
  }

  @Test func directoryIdentityWithoutReadAccess() throws {
    let dir = temp.appendingPathComponent("dir")
    try files.createDirectory(at: dir, withIntermediateDirectories: true)
    defer {
      try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
      try? files.removeItem(at: temp)
    }
    let original = try Directory(dir.path)
    try files.moveItem(at: dir, to: temp.appendingPathComponent("old"))
    try files.createDirectory(at: dir, withIntermediateDirectories: false)
    let replacement = try Directory(dir.path)
    #expect(replacement != original)
    try files.setAttributes([.posixPermissions: 0o100], ofItemAtPath: dir.path)
    #expect(try Directory(dir.path) == replacement)
  }
}
