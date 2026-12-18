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

## Limitations

The monitor relies entirely on FSEvents. Remote changes on a network share
can go unreported. On macOS 27.4, if a file has had more than one hard link,
FSEvents can miss the deletion of the last one. If either affects you, use
`-repeat watch+300` to have Unison do a full scan every five minutes as
well as responding to events.

Unison handles ignore rules. Activity in an ignored directory can still wake
it up. If there are more than 4,096 pending paths, the monitor groups them
by their first path component and asks Unison to scan the closest common
parent in each group.

Each independent watch and followed symlink uses an FSEvents stream.
Following lots of links in a busy directory can increase CPU usage and
exhaust the available streams. If the monitor can't establish or restore
a watch, it reports the error and exits.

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
