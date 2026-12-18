"""Update the tap after the signed download has been published and verified."""

import base64
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path


def update(cask: str, version: str, digest: str) -> str:
    current = re.search(r'^  version "(\d+\.\d+\.\d+)"$', cask, re.MULTILINE)
    checksum = re.search(r'^  sha256 "([a-f0-9]{64})"$', cask, re.MULTILINE)
    if not current or not checksum or not re.fullmatch(r"\d+\.\d+\.\d+", version):
        raise ValueError("Unexpected cask or release version")

    # Re-running an old release mustn't roll the tap back.
    if tuple(map(int, version.split("."))) < tuple(map(int, current[1].split("."))):
        return cask
    if version == current[1] and digest != checksum[1]:
        raise ValueError(f"The download for {version} has changed")

    return cask.replace(current[0], f'  version "{version}"').replace(checksum[0], f'  sha256 "{digest}"')


def main(tag: str) -> None:
    endpoint = "repos/dchevell/homebrew-tap/contents/Casks/unison-fsmonitor.rb"
    file = json.loads(subprocess.check_output(["gh", "api", endpoint]))
    cask = base64.b64decode(file["content"]).decode()
    archive = Path("unison-fsmonitor-macos.tar.gz")
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    version = tag.removeprefix("v")
    updated = update(cask, version, digest)
    if updated == cask:
        print("The tap is already up to date.")
        return

    change = {
        "branch": "main",
        "sha": file["sha"],
        "message": f"Update unison-fsmonitor to {version}",
        "content": base64.b64encode(updated.encode()).decode(),
    }
    subprocess.run(["gh", "api", "--method", "PUT", endpoint, "--input", "-", "--silent"],
                   input=json.dumps(change), text=True, check=True)


if __name__ == "__main__":
    main(sys.argv[1])
