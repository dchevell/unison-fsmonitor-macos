import Foundation

// Swift can treat '/' and a combining mark as one Character. Split on the byte instead.
typealias Path = [String]

func components(_ path: String) -> Path {
  path.utf8.split(separator: 47).map { String(decoding: $0, as: UTF8.self) }
}

func absolute(_ path: Path) -> String {
  "/" + path.joined(separator: "/")
}

struct MonitorError: Error, CustomStringConvertible {
  let description: String

  init(_ message: String) {
    description = message
  }
}

// A new directory can have exactly the same path as the one we were watching.
struct Directory: Equatable {
  let path: Path
  private let identity: NSObject
  let caseSensitive: Bool

  init(_ name: String) throws {
    // realpath can leave /System/Volumes/Data in the name. FSEvents
    // reports the shorter path, even if we registered the longer one.
    let url = URL(fileURLWithPath: name, isDirectory: true)
    let values: URLResourceValues
    do {
      values = try url.resourceValues(forKeys: [
        .canonicalPathKey, .fileResourceIdentifierKey, .isDirectoryKey,
        .volumeSupportsCaseSensitiveNamesKey,
      ])
    } catch let error as CocoaError {
      if let cause = error.underlying as? POSIXError {
        throw LookupError(name, code: cause.code.rawValue)
      }
      throw MonitorError("Cannot look up \(name): \(error.localizedDescription)")
    }
    guard values.isDirectory == true else { throw LookupError(name, code: ENOTDIR) }
    guard let canonical = values.canonicalPath, let id = values.fileResourceIdentifier as? NSObject
    else {
      throw MonitorError("Cannot identify watch directory \(name)")
    }
    path = components(canonical)
    identity = id
    caseSensitive = values.volumeSupportsCaseSensitiveNames == true
  }

  func matches(_ event: Path, child: String? = nil) -> Bool {
    // FSEvents can roll a few changes up into a single event for a parent
    // directory. By the time we get it, the path might be gone altogether.
    let target = child.map { path + [$0] } ?? path
    return zip(event, target).allSatisfy {
      $0 == $1 || (!caseSensitive && $0.caseInsensitiveCompare($1) == .orderedSame)
    }
  }
}

private struct LookupError: Error, CustomStringConvertible {
  let name: String
  let code: Int32
  let pathChanged: Bool

  init(_ name: String, code: Int32 = errno, readingLink: Bool = false) {
    self.name = name
    self.code = code
    // readlink returns EINVAL if the entry is no longer a symlink.
    pathChanged = code == ENOENT || code == ENOTDIR || (readingLink && code == EINVAL)
  }

  var description: String { "\(name): \(String(cString: strerror(code)))" }
}

func linkTarget(_ name: String) throws -> String {
  var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX))
  let count = buffer.withUnsafeMutableBytes { bytes in
    readlink(name, bytes.bindMemory(to: CChar.self).baseAddress, bytes.count)
  }
  guard count >= 0 else { throw LookupError(name, readingLink: true) }
  guard count < buffer.count else { throw LookupError(name, code: ENAMETOOLONG) }
  guard let target = String(bytes: buffer[..<count], encoding: .utf8) else {
    throw MonitorError("Invalid UTF-8 in link target at \(name)")
  }
  return target
}

struct Location: Equatable {
  struct Dependency: Equatable {
    let directory: Directory
    let child: String?

    func matches(_ event: Path) -> Bool {
      // Replacing stage can change where stage/../data points. Editing a file in stage can't.
      (child != nil || event.count <= directory.path.count)
        && directory.matches(event, child: child)
    }
  }

  let directory: Directory
  // If we're watching a parent, this is the only child we're interested in.
  let child: String?
  let dependencies: [Dependency]

  var roots: [String] {
    Array(Set(([directory] + dependencies.map(\.directory)).map { absolute($0.path) }))
  }

  init(
    _ path: Path, follow: Bool, anchorDepth: Int = .max,
    readLink: (String) throws -> String = linkTarget
  ) throws {
    // A link or its parent can disappear between lstat and readlink.
    // Start from scratch as the replacement might point somewhere else.
    var retries = 0
    while true {
      do {
        self = try Location(
          resolving: path, follow: follow, anchorDepth: anchorDepth, readLink: readLink)
        return
      } catch let error as LookupError where error.pathChanged {
        guard retries < 8 else { throw MonitorError("Watch path kept changing: \(absolute(path))") }
        retries += 1
      }
    }
  }

  private init(
    resolving path: Path, follow: Bool, anchorDepth: Int,
    readLink: (String) throws -> String
  ) throws {
    var todo = Array(path.reversed())
    var parent: Path = []
    var dependencies: [Dependency] = []
    var child: String?
    var hops = 0
    while let name = todo.popLast() {
      if name == "." { continue }
      if name == ".." {
        // We can't just cancel out stage/.. in stage/../data. If stage
        // becomes a symlink, .. takes us to its target's parent.
        // WatchRoot already covers the parents of directories we watch.
        if !parent.isEmpty
          && !dependencies.contains(where: { $0.directory.path.starts(with: parent) })
        {
          dependencies.append(Dependency(directory: try Directory(absolute(parent)), child: nil))
        }
        _ = parent.popLast()
        continue
      }
      let full = absolute(parent + [name])
      var info = stat()
      if lstat(full, &info) != 0 {
        let error = LookupError(full)
        guard error.pathChanged else { throw error }
        child = name
        break
      }
      switch info.st_mode & S_IFMT {
      case S_IFDIR:
        parent.append(name)
      case S_IFLNK where follow || !todo.isEmpty:
        hops += 1
        guard hops <= MAXSYMLINKS else { throw MonitorError("Too many links at \(full)") }
        let base = absolute(parent)
        var volume = statfs()
        guard statfs(base, &volume) == 0 else { throw LookupError(base) }
        // We'd end up watching / just to follow /tmp. The link is on a read-only volume.
        if volume.f_flags & UInt32(MNT_RDONLY) == 0 {
          dependencies.append(Dependency(directory: try Directory(base), child: name))
        }
        let target = try readLink(full)
        if target.utf8.first == 47 { parent.removeAll() }
        todo.append(contentsOf: components(target).reversed())
      default:
        child = name
      }
      if child != nil { break }
    }
    while parent.count > anchorDepth { child = parent.removeLast() }
    while true {
      do {
        self.directory = try Directory(absolute(parent))
        break
      } catch let error as LookupError where error.pathChanged && !parent.isEmpty {
        // It was there when we called lstat. Try its parent.
        child = parent.removeLast()
      }
    }
    self.child = child
    self.dependencies = dependencies
  }
}
