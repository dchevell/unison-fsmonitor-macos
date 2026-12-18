# unison-fsmonitor for macOS

[Unison](https://github.com/bcpierce00/unison) supports filesystem event-driven
synchronisation via `-repeat watch`, but relies on third parties to implement
the `unison-fsmonitor` file monitoring process on macOS.

The two most popular alternatives were either very buggy, unmaintained or both.
This project provides a macOS-only implementation of `unison-fsmonitor` written
in Swift.

- macOS 12 or later
- Apple silicon and Intel
- Tested with Unison 2.54.0
- No third-party dependencies

## Installation

The [Homebrew cask](https://github.com/dchevell/homebrew-tap) installs the
signed and notarised release.

```sh
brew install --cask dchevell/tap/unison-fsmonitor
```

If you installed `unison-fsmonitor` manually in Homebrew's `bin` directory,
move that copy aside first.

For a manual installation, download the binary and its SHA-256 checksum from
[Releases](https://github.com/dchevell/unison-fsmonitor-macos/releases/latest).

```sh
shasum -a 256 -c unison-fsmonitor-macos.tar.gz.sha256
tar -xzf unison-fsmonitor-macos.tar.gz
```

Install `unison-fsmonitor` alongside the Unison executable or in a directory
on Unison's `PATH`.

Unison searches for `unison-fsmonitor-2.54` before `unison-fsmonitor`,
checking alongside its own executable and then `PATH` for each name.

When synchronising over SSH, each host requires its own compatible filesystem
monitor.

## Usage

```sh
unison myprofile -repeat watch
```

No additional configuration is required. Unison starts and manages the monitor
automatically.

Use `-debug fswatch` to verify which executable Unison has located.

## Implementation

Implements version 1 of Unison's
[filesystem monitoring protocol](https://github.com/bcpierce00/unison/blob/v2.54.0/src/fswatch.ml)
using Apple's [FSEvents](https://developer.apple.com/documentation/coreservices/file_system_events)
API directly.

- Uses recursive FSEvents streams with file-level notifications and 100 ms batching.
- Supports multiple replicas, overlapping watches and followed symbolic links.
- Monitors configured paths that don't yet exist, including missing intermediate directories.
- Re-establishes monitoring when watched directories are moved, deleted or replaced.
- Requests recursive rescans when events are dropped or precise change information is unavailable.
- Bounds the number of pending change notifications during sustained filesystem activity.

Monitoring is entirely event-driven, with no polling or persistent state.
Changes made remotely on network filesystems may not generate local FSEvents
notifications.

## Building from source

Requires Swift 6 and the macOS SDK.

```sh
swift build -c release
```

The executable is written to `.build/release/unison-fsmonitor`.

## Testing

The Python tests require Python 3.13 or later. The integration tests also
require Unison 2.54.0 and use isolated temporary replicas, configuration
and archives.

```sh
swift test
python3 Tests/helper.py -v
python3 Tests/unison.py -v
```

The following command measures CPU usage, memory, wakeups and notification
latency, including a burst of 10,000 files.

```sh
python3 Tests/measure.py .build/release/unison-fsmonitor
```

## Licence

[MIT](LICENSE) © 2026 Dave Chevell
