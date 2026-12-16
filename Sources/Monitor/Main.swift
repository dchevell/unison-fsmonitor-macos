import Foundation

private func send(_ line: String) {
  do {
    try FileHandle.standardOutput.write(contentsOf: Data((line + "\n").utf8))
  } catch {
    exit(EXIT_FAILURE)
  }
}

func fail(_ error: Error) -> Never {
  send("ERROR " + quote(String(describing: error)))
  exit(EXIT_FAILURE)
}

@main
struct Main {
  static func main() {
    signal(SIGPIPE, SIG_IGN)
    let monitor = Monitor(send: send)
    // We still need to deliver events while Unison's waiting for a reply.
    DispatchQueue.global().async {
      while let line = readLine() {
        DispatchQueue.main.sync {
          do { try monitor.command(line) } catch { fail(error) }
        }
      }
      exit(EXIT_SUCCESS)
    }
    CFRunLoopRun()
  }
}
