import CoreServices
import Foundation

// Each watch has its own stream. If we have to replace it, we only need
// to ask Unison to rescan this part of the replica. Commands, callbacks
// and cleanup all run on the main queue.
final class Watch {
  private let logical: Path
  private let path: Path
  private let follow: Bool
  private let changed: (Path) -> Void
  private var location: Location
  private var stream: FSEventStreamRef?

  init(root: Path, logical: Path, follow: Bool, changed: @escaping (Path) -> Void) throws {
    self.logical = logical
    self.path = root + logical
    self.follow = follow
    self.changed = changed
    location = try Location(path, follow: follow)
    try install(location)
  }

  deinit {
    if let stream { stop(stream) }
  }

  func covers(_ descendant: Location) -> Bool {
    descendant.dependencies == location.dependencies
      && descendant.directory.path.starts(with: location.directory.path)
  }

  private func stop(_ stream: FSEventStreamRef) {
    FSEventStreamStop(stream)
    FSEventStreamInvalidate(stream)
    FSEventStreamRelease(stream)
  }

  private func start(_ roots: [String]) throws -> FSEventStreamRef {
    var context = FSEventStreamContext()
    context.info = Unmanaged.passUnretained(self).toOpaque()
    let callback: FSEventStreamCallback = { stream, context, count, paths, flags, _ in
      let watch = Unmanaged<Watch>.fromOpaque(context!).takeUnretainedValue()
      let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>?.self)
      do {
        for i in 0..<count {
          // We've already asked Unison to rescan everything this stream covered.
          guard watch.stream == stream else { break }
          try watch.event(names[i].flatMap(String.init(validatingCString:)), flags: flags[i])
        }
      } catch {
        fail(error)
      }
    }
    let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot
    guard
      let stream = FSEventStreamCreate(
        nil, callback, &context, roots as CFArray,
        FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
        0.1, FSEventStreamCreateFlags(flags)
      )
    else { throw MonitorError("Cannot create FSEvents stream for \(absolute(path))") }
    FSEventStreamSetDispatchQueue(stream, .main)
    guard FSEventStreamStart(stream) else {
      FSEventStreamInvalidate(stream)
      FSEventStreamRelease(stream)
      throw MonitorError(
        "Cannot start FSEvents for \(absolute(path)). macOS may have run out of event streams.")
    }
    return stream
  }

  private func install(_ candidate: Location) throws {
    var next = candidate
    var depth = Int.max
    // The directory can change between looking it up and starting the
    // stream. Check again before we tell Unison it's safe to start scanning.
    for _ in 0..<4 {
      let replacement = try start(next.roots)
      if let stream { stop(stream) }
      stream = replacement
      location = next
      next = try Location(path, follow: follow, anchorDepth: depth)
      if next == location { return }
      changed(logical)
      // If something keeps swapping the directory out from under us,
      // try its parent. We still need to follow any symlinks on the way.
      if location.directory != next.directory && location.dependencies == next.dependencies {
        let before = location.directory.path.count
        let after = next.directory.path.count
        depth = before == after ? max(0, before - 1) : min(before, after)
        next = try Location(path, follow: follow, anchorDepth: depth)
      }
    }
    throw MonitorError("Watch path kept changing: \(absolute(path))")
  }

  func refresh(force: Bool = false, report: Bool = false) throws {
    let next = try Location(path, follow: follow)
    let replace = force || next != location
    if replace { try install(next) }
    if replace || report { changed(logical) }
  }

  func event(_ name: String?, flags: FSEventStreamEventFlags) throws {
    let lost =
      kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped
      | kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged
      | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount
    guard flags & UInt32(lost) == 0, let name, name.utf8.first == 47 else {
      try refresh(force: true)
      return
    }
    let event = components(name)
    let dir = location.directory
    if location.dependencies.contains(where: { $0.matches(event) }) {
      try refresh(report: true)
    } else if dir.matches(event, child: location.child) {
      if location.child != nil || event.count <= dir.path.count {
        try refresh(report: true)
        return
      }
      let aliases =
        kFSEventStreamEventFlagItemIsHardlink | kFSEventStreamEventFlagItemIsLastHardlink
      // Unison scans recursively anyway, so MustScanSubDirs is fine here.
      // For a hard link we don't know which other names to report.
      changed(flags & UInt32(aliases) == 0 ? logical + event.dropFirst(dir.path.count) : logical)
    } else if flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 {
      try refresh(force: true)
    }
  }
}
