"""Publish the two newest signed channel records to an isolated, fast-forward-only ref."""
import base64
import json
import os
from pathlib import Path
import re
import subprocess
import time

BRANCH = "update-feed"
FILE = "macos-arm64.json"


def version(record):
    value = json.loads(base64.b64decode(record["payload"]))["version"]
    match = re.fullmatch(r"(\d+)\.(\d+)\.(\d+)(?:-(alpha|beta|rc)\.(\d+))?", value)
    if not match:
        raise ValueError("Unexpected release version")
    major, minor, patch, channel, number = match.groups()
    return (int(major), int(minor), int(patch), ("alpha", "beta", "rc", None).index(channel), int(number or 0))


def merge(records):
    latest = {}
    for record in records:
        order = version(record)
        stable = order[3] == 3
        if stable not in latest or version(latest[stable]) < order:
            latest[stable] = record
    return list(latest.values())


def api(path, payload=None, method="POST"):
    args = ["gh", "api", "repos/" + os.environ["GITHUB_REPOSITORY"] + "/" + path]
    if payload is not None:
        args += ["--method", method, "--input", "-"]
    return json.loads(subprocess.check_output(args, input=json.dumps(payload).encode() if payload else None))


def publish(record):
    ref = "refs/heads/" + BRANCH
    parent = next((r["object"]["sha"] for r in api("git/matching-refs/heads/" + BRANCH) if r["ref"] == ref), None)
    old = []
    if parent:
        content = api("contents/" + FILE + "?ref=" + parent)["content"]
        old = json.loads(base64.b64decode(content))
    new = merge([*old, record])
    if new == old:
        return
    tree = api("git/trees", {"tree": [{"path": FILE, "type": "blob", "mode": "100644",
                                       "content": json.dumps(new) + "\n"}]})
    commit = api("git/commits", {"tree": tree["sha"], "parents": [parent] if parent else [],
                                  "message": "chore(updates): " + os.environ["GITHUB_REF_NAME"]})
    if parent:
        api("git/refs/heads/" + BRANCH, {"sha": commit["sha"], "force": False}, "PATCH")
    else:
        api("git/refs", {"ref": ref, "sha": commit["sha"]})


if __name__ == "__main__":
    signed = json.loads(Path("update.json").read_text())
    for attempt in range(3):
        try:
            publish(signed)
            break
        except subprocess.CalledProcessError:
            if attempt == 2:
                raise
            time.sleep(2)
