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
  let device: dev_t
  let inode: ino_t
  let caseSensitive: Bool

  init(_ name: String) throws {
    guard let resolved = realpath(name, nil) else { throw failure(name) }
    defer { free(resolved) }
    var info = stat()
    guard stat(resolved, &info) == 0 else { throw failure(name) }
    guard info.st_mode & S_IFMT == S_IFDIR, let string = String(validatingCString: resolved) else {
      throw MonitorError("Invalid watch directory \(name)")
    }
    path = components(string)
    device = info.st_dev
    inode = info.st_ino
    caseSensitive = pathconf(resolved, _PC_CASE_SENSITIVE) == 1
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

private func failure(_ name: String) -> MonitorError {
  MonitorError("\(name): \(String(cString: strerror(errno)))")
}

struct Location: Equatable {
  struct Link: Equatable {
    let parent: Directory
    let name: String
  }

  let directory: Directory
  // If we're watching a parent, this is the only child we're interested in.
  let child: String?
  let links: [Link]

  var roots: [String] {
    Array(Set(([directory] + links.map(\.parent)).map { absolute($0.path) }))
  }

  // realpath alone would give us the right directory, but we'd have no
  // idea if someone changed a symlink along the way.
  init(_ path: Path, follow: Bool) throws {
    var todo = Array(path.reversed())
    var parent: Path = []
    var links: [Link] = []
    var child: String?
    var hops = 0
    while let name = todo.popLast() {
      if name == "." { continue }
      if name == ".." {
        _ = parent.popLast()
        continue
      }
      let full = absolute(parent + [name])
      var info = stat()
      if lstat(full, &info) != 0 {
        guard errno == ENOENT || errno == ENOTDIR else { throw failure(full) }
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
        guard statfs(base, &volume) == 0 else { throw failure(base) }
        // We'd end up watching / just to follow /tmp. The link is on a read-only volume.
        if volume.f_flags & UInt32(MNT_RDONLY) == 0 {
          links.append(Link(parent: try Directory(base), name: name))
        }
        let target = try FileManager.default.destinationOfSymbolicLink(atPath: full)
        if target.utf8.first == 47 { parent.removeAll() }
        todo.append(contentsOf: components(target).reversed())
      default:
        child = name
      }
      if child != nil { break }
    }
    self.directory = try Directory(absolute(parent))
    self.child = child
    self.links = links
  }
}
