# unison-fsmonitor for macOS

If you run [Unison](https://github.com/bcpierce00/unison) with `-repeat watch`,
it starts a little program called `unison-fsmonitor` to tell it when something
changes. This is my take on that program for macOS. It's written in Swift and
uses Apple's [FSEvents](https://developer.apple.com/library/archive/documentation/Darwin/Conceptual/FSEvents_ProgGuide/UsingtheFSEventsFramework/UsingtheFSEventsFramework.html)
directly.

One of the things I wanted to work was syncing a directory that doesn't
exist yet. Say you've got `path = Documents/Notes` in your profile and the
other Mac doesn't even have a `Documents` directory. If the monitor can't
watch `Notes` and never replies, Unison sits there waiting for it.

The trick is to watch the nearest directory that does exist. That lets
Unison get on with the first sync. Even if the path is missing on both
sides, you can create it later and Unison will pick it up.

## Getting a copy

I've tested this with Unison 2.54.0. The deployment target is macOS 12.

If you've got Swift 6 and the macOS SDK, building it yourself is probably
the easiest option. There are no other dependencies. From the repo directory
run the following.

```sh
swift build -c release
helper="$PWD/.build/release/unison-fsmonitor"
```

I'll put signed builds on the [releases page](https://github.com/dchevell/unison-fsmonitor-macos/releases)
once Apple has notarised them.

If you want to try what's on `main`, [GitHub Actions](https://github.com/dchevell/unison-fsmonitor-macos/actions/workflows/build.yml?query=branch%3Amain)
builds a single executable for Apple silicon and Intel. Sign in to GitHub,
open a successful run and download `unison-fsmonitor-macos` under **Artifacts**.
These builds have an ad hoc signature and haven't been notarised by Apple.
If macOS blocks one, I'd build it locally.

Unzip the Actions download first. For either download, run the following
from the directory containing the archive and its checksum.

```sh
shasum -a 256 -c unison-fsmonitor-macos.tar.gz.sha256
tar -xzf unison-fsmonitor-macos.tar.gz
helper="$PWD/unison-fsmonitor"
```

## Trying it out

If you've already got a copy of `unison-fsmonitor` installed, you can try
this one without replacing it. In the same shell, substitute your own
profile name for `myprofile`.

```sh
bin=$(mktemp -d)
ln -s "$helper" "$bin/unison-fsmonitor-2.54"
PATH="$bin:$PATH" unison myprofile -repeat watch -debug fswatch
```

Look for `...found` in the debug output to see which copy Unison actually
started. [Unison looks for the versioned name first](https://github.com/bcpierce00/unison/blob/v2.54.0/src/fswatch.ml),
then `unison-fsmonitor`. For each name it looks alongside Unison itself
before checking `PATH`.

To keep using it, copy `unison-fsmonitor` somewhere on
Unison's `PATH`, bearing that search order in mind. If you're syncing two
Macs over SSH, each Mac needs its own copy of a monitor.

## How it works

Unison does the scanning and syncing. The monitor just tells it where to
look. There's no polling and nothing to start separately.

* FSEvents watches directories recursively and batches changes for about
  100 ms. Before replying `OK` to Unison, we start the stream and check
  we're still watching the same directory. If it keeps getting replaced
  while we're doing that, we can watch its parent until it settles down.
  A change of case only counts as a different name on a case-sensitive
  volume.
* If Unison follows a symlink, we watch the target and keep an eye on the
  link itself. Unison gets the path it knows about, even if the file is
  somewhere outside the replica. Even the `stage` in `stage/../data`
  matters. Replace it with a symlink and `..` can take you somewhere else.
* If macOS drops events, moves the watched root or gives us a rescan
  request without a usable path, we set up the watch again and ask Unison
  to rescan that part of the replica. If we can't set up the watch, we
  send `ERROR` and exit.
* We keep up to 4,096 pending paths per replica. After that we ask Unison
  to scan their closest common parent. Changes that come in while we're
  replying go into the next batch.

One detail worth mentioning if you're reading the protocol docs is that
the reply to `WAIT` is `CHANGES`, plural. That's what [Unison's own monitor](https://github.com/bcpierce00/unison/blob/v2.54.0/src/fsmonitor/watchercommon.ml)
sends.

This relies on local filesystems that deliver FSEvents and filenames that
can be represented in UTF-8. If macOS gives us no indication that anything
changed, we won't know about it. That can happen with remote writes to a
network share or edits through a hard link outside the watched directories.

If you list a lot of individual files from the same busy directory in your
profile, each can end up with its own stream watching the same parent.
That costs more CPU than watching the directory once.

## Running the tests

After building the release executable, run these from the repo directory.
The Python tests use Python 3.13 or later. The last one also needs Unison
2.54.0 on your `PATH`.

```sh
swift test
python3 Tests/helper.py -v
python3 Tests/unison.py -v
```

The Swift tests simulate dropped events and check that real edits still
come through afterwards. `helper.py` talks directly to the executable.
`unison.py` runs Unison with its own temporary home, archives and replicas.
It checks which helper Unison started, waits for both sides to settle,
then makes a change and checks the first report. Otherwise an unrelated
scan could pick up the edit later and the test would still pass.

If you're curious about CPU, memory, wakeups or how quickly changes come
through, you can also run this against any copy of the helper. It includes
a burst of 10,000 files.

```sh
python3 Tests/measure.py .build/release/unison-fsmonitor
```

## Licence

[MIT](LICENSE) © 2026 Dave Chevell
