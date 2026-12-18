import Foundation

func quote(_ value: String) -> String {
  value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!
}

private func relative(_ value: String) throws -> Path {
  let parts = components(value)
  guard parts.joined(separator: "/") == value, !parts.contains(".."), !parts.contains(".") else {
    throw MonitorError("Invalid relative path \(value)")
  }
  return parts
}

struct Changes {
  private static let limit = 4096
  private var paths = Set<Path>()
  private var prefixes: [String: Path] = [:]
  private var wholeReplica = false
  var isEmpty: Bool { !wholeReplica && paths.isEmpty && prefixes.isEmpty }

  mutating func insert(_ path: Path) {
    guard !wholeReplica else { return }
    guard !path.isEmpty else {
      wholeReplica = true
      return
    }
    if prefixes.isEmpty {
      paths.insert(path)
      guard paths.count > Self.limit else { return }
      // A busy build directory and one edit elsewhere shouldn't force
      // Unison to scan the whole replica. Keep the two reports separate.
      for pending in paths { merge(pending) }
      paths.removeAll()
    } else {
      merge(path)
    }
    wholeReplica = prefixes.count > Self.limit
  }

  private mutating func merge(_ path: Path) {
    let top = path[0]
    var prefix = prefixes[top] ?? path
    while !path.starts(with: prefix) { prefix.removeLast() }
    prefixes[top] = prefix
  }

  mutating func take() -> [Path] {
    defer { self = Changes() }
    if wholeReplica { return [[]] }
    if !prefixes.isEmpty { return prefixes.values.sorted { $0.lexicographicallyPrecedes($1) } }
    var result: [Path] = []
    for path in paths.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
      if let last = result.last, path.starts(with: last) { continue }
      result.append(path)
    }
    return result
  }
}

private final class Replica {
  let root: Path
  var roots: [Path: Watch] = [:]
  var links: [Path: Watch] = [:]
  var changes = Changes()

  init(_ root: Path) {
    self.root = root
  }

  func includes(_ path: Path, under base: Path) -> Bool {
    guard path.count >= base.count else { return false }
    for i in base.indices where path[i] != base[i] {
      // It's the volume the name lives on that counts. A symlink might
      // point to a volume with different rules about case.
      guard path[i].caseInsensitiveCompare(base[i]) == .orderedSame,
        pathconf(absolute(root + base.prefix(i)), _PC_CASE_SENSITIVE) == 0
      else { return false }
    }
    return true
  }

  func covers(_ base: Path) throws -> Bool {
    // Unison sends START for incremental scans too. We may already be
    // watching this path, unless a symlink took us somewhere else.
    var parent = base
    while parent.popLast() != nil {
      if let watch = links[parent] ?? roots[parent] {
        try watch.refresh()
        return try watch.covers(Location(root + base, follow: false))
      }
    }
    return false
  }
}

@MainActor final class Monitor {
  private let send: (String) -> Void
  private var negotiated = false
  private var debug = false
  private var replicas: [String: Replica] = [:]
  private var waiting = Set<String>()
  private var scan: (id: String, base: Path, stale: Set<Path>)?

  init(send: @escaping (String) -> Void) {
    self.send = send
    send("VERSION 1")
  }

  private func wake() {
    guard !waiting.isEmpty else { return }
    let ready = waiting.filter { replicas[$0]?.changes.isEmpty == false }
    if !ready.isEmpty {
      waiting.removeAll()
      send("CHANGES " + ready.sorted().map(quote).joined(separator: " "))
    }
  }

  private func watch(_ replica: Replica, _ path: Path, follow: Bool) throws -> Watch {
    try Watch(root: replica.root, logical: path, follow: follow) {
      [weak self, weak replica] change in
      replica?.changes.insert(change)
      self?.wake()
    }
  }

  func command(_ line: String) throws {
    if debug { try FileHandle.standardError.write(contentsOf: Data("fsmonitor: \(line)\n".utf8)) }
    if !negotiated {
      guard line == "VERSION 1" else { throw MonitorError("Expected VERSION 1") }
      negotiated = true
      return
    }

    let fields = line.split(separator: " ", omittingEmptySubsequences: false)
    let args = try fields.dropFirst().map { field in
      guard let value = field.removingPercentEncoding, !value.utf8.contains(0) else {
        throw MonitorError("Invalid percent-encoded argument")
      }
      return value
    }
    let cmd = fields[0]
    if cmd != "WAIT" { waiting.removeAll() }
    if let scan, let replica = replicas[scan.id] {
      switch (cmd, args.count) {
      case ("DIR", 0...1):
        // START or LINK already covers the directories underneath it.
        _ = try relative(args.first ?? "")
        send("OK")
      case ("LINK", 0...1):
        let path = scan.base + (try relative(args.first ?? ""))
        if let existing = replica.links[path] {
          try existing.refresh()
        } else {
          replica.links[path] = try watch(replica, path, follow: true)
        }
        self.scan?.stale.remove(path)
        send("OK")
      case ("DONE", 0):
        for path in scan.stale { replica.links.removeValue(forKey: path) }
        self.scan = nil
      default:
        throw MonitorError("Invalid scan command \(cmd)")
      }
      return
    }

    switch (cmd, args.count) {
    case ("DEBUG", 0):
      debug = true
    case ("START", 2...3):
      let id = args[0]
      let root = components(args[1])
      let base = try relative(args.count == 3 ? args[2] : "")
      let replica = replicas[id] ?? Replica(root)
      guard !id.isEmpty, args[1].utf8.first == 47, root == replica.root else {
        throw MonitorError("Invalid replica in START")
      }
      replicas[id] = replica
      if let existing = replica.roots[base] {
        try existing.refresh()
      } else if try !replica.covers(base) {
        replica.roots[base] = try watch(replica, base, follow: false)
        // Otherwise we'd report the same edit once for each spelling.
        // Ask for a rescan in case the old stream still had events queued.
        for old in replica.roots.keys
        where old != base && old.count == base.count
          && replica.includes(old, under: base)
        {
          replica.roots.removeValue(forKey: old)
          replica.changes.insert(base)
        }
      }
      scan = (id, base, Set(replica.links.keys.filter { replica.includes($0, under: base) }))
      send("OK")
    case ("WAIT", 1):
      waiting.insert(args[0])
      wake()
    case ("CHANGES", 1):
      let batch = replicas[args[0]]?.changes.take() ?? []
      for path in batch { send("RECURSIVE " + quote(path.joined(separator: "/"))) }
      send("DONE")
    case ("RESET", 1):
      replicas.removeValue(forKey: args[0])
    default:
      throw MonitorError("Invalid command \(cmd)")
    }
  }
}
