import Foundation

private func send(_ line: String) {
  do {
    try FileHandle.standardOutput.write(contentsOf: Data((line + "\n").utf8))
  } catch {
    exit(EXIT_FAILURE)
  }
}

func fail(_ error: Error) -> Never {
  // If a watch fails between commands, Unison can hit a broken pipe
  // before it reads the error. It passes our stderr through.
  let message = String(describing: error)
  let line = message.split(whereSeparator: \.isNewline).joined(separator: " ")
  try? FileHandle.standardError.write(contentsOf: Data("unison-fsmonitor: \(line)\n".utf8))
  send("ERROR " + quote(message))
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
