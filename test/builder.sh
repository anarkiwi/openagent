#!/usr/bin/env bash
# Run run.sh and entrypoint.sh in a container with docker and the network
# stubbed, checking the hand-off of agent-guards' fleet/builder.py: its options
# reach the session, an image without it adds nothing, nothing is imported from
# the project directory, and the entrypoint seeds the builder.
# Usage: test/builder.sh
# The quoted heredocs are written out as scripts, so nothing expands here.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "${1:-}" != --inside ]]; then
    exec docker run --rm --network none --tmpfs /scratch:mode=1777,exec -v "${ROOT}:/repo:ro" \
        python:3.12-slim bash /repo/test/builder.sh --inside
fi

STEPS=5
step() { printf '[%d/%d] %s\n' "$1" "${STEPS}" "$2"; }
fail() {
    echo "!! $1" >&2
    cat /tmp/run.log >&2 || true
    exit 1
}

groupadd -g 3001 sw
groupadd -g 998 docker
useradd -m -u 3001 -g sw openagent
cat >/usr/local/bin/docker <<'STUB'
#!/usr/local/bin/python3
import os, sys

argv = sys.argv[1:]
image = "sha256:" + "f" * 64
if argv[0] == "build":
    assert "--pull" in argv
    label = [a.split("=", 1)[1] for a in argv if a.startswith("io.anarkiwi.agent.")]
    with open("/tmp/labels", "w", encoding="utf-8") as out:
        print(image, *label, file=out)
    with open("/tmp/builds", "a", encoding="utf-8") as out:
        print(argv[argv.index("-t") + 1], file=out)
    with open(argv[argv.index("--iidfile") + 1], "w", encoding="utf-8") as out:
        print(image, file=out)
elif argv[:3] == ["image", "inspect", "--format"]:
    if not os.path.exists("/tmp/labels"):
        sys.exit(1)
    print(open("/tmp/labels", encoding="utf-8").read())
elif "cat" in argv:
    if not os.path.exists("/tmp/builder.py"):
        sys.exit("cat: no such file")
    sys.stdout.write(open("/tmp/builder.py", encoding="utf-8").read())
elif argv[:2] == ["info", "-f"]:
    print("stubhost")
elif argv[:2] == ["image", "inspect"]:
    print("sha256:stub")
elif argv[:1] == ["inspect"]:
    sys.exit(1)
elif argv[:1] == ["create"]:
    with open("/tmp/session.args", "w", encoding="utf-8") as out:
        out.write("\0".join(argv))
STUB
printf '#!/bin/sh\nexit 7\n' >/usr/local/bin/curl
printf '#!/bin/sh\necho "Mem: 8589934592 8589934592"\n' >/usr/local/bin/free
chmod +x /usr/local/bin/docker /usr/local/bin/curl /usr/local/bin/free
install -d -m 0777 /tmp/project
echo 'open("/tmp/imported", "w")' >/tmp/project/json.py

session() {
    rm -f /tmp/session.args
    (cd /tmp/project && runuser -u openagent -- env HOME=/home/openagent "$@" /repo/run.sh) \
        >/tmp/run.log 2>&1 || fail "run.sh $* failed"
    tr '\0' '\n' </tmp/session.args
}
# The options run.sh put on the session, as consecutive lines.
has() { [[ $'\n'"$1"$'\n' == *$'\n'"$2"$'\n'* ]]; }

step 1 "an image without fleet/builder.py adds nothing"
args="$(session)"
if grep -q BUILDER_STUB <<<"${args}" || grep -qi builder /tmp/run.log; then
    fail "a builder appeared from an image without the script"
fi

cat >/tmp/builder.py <<'STUB'
import json
import sys

options = ["-e", "BUILDER_STUB=" + json.dumps(sys.argv[1:]), "-v", "/a b:/a b:ro"]
sys.stdout.write("".join(option + "\0" for option in options))
STUB

step 2 "its options reach the session"
args="$(session)"
has "${args}" $'-e\nBUILDER_STUB=["args"]\n-v\n/a b:/a b:ro' || fail "options missing: ${args}"
[[ ! -e /tmp/imported ]] || fail "the host python imported from the project directory"

step 3 "AGENT_BUILDER names another builder, or none"
has "$(session AGENT_BUILDER=other)" 'BUILDER_STUB=["args", "other"]' || fail "name not passed"
has "$(session AGENT_BUILDER=)" 'BUILDER_STUB=["args", ""]' || fail "empty name not passed"

step 4 "image reuse, invalidation and refresh"
[[ $(cat /tmp/builds) == openagent:local-3001 ]] || fail "unexpected builds"
has "${args}" "sha256:$(printf 'f%.0s' {1..64})" || fail "session used mutable tag"
session AGENT_REBUILD=1 >/dev/null
session AGENT_REFRESH_HOURS=0 >/dev/null
session AGENT_BASE="registry/base@sha256:$(printf '1%.0s' {1..64})" >/dev/null
session OPENCODE_DIST="registry/dist@sha256:$(printf '2%.0s' {1..64})" >/dev/null
sed -i 's/ [0-9]*$/ 1/' /tmp/labels
chown openagent /tmp/labels
session OPENCODE_DIST="registry/dist@sha256:$(printf '2%.0s' {1..64})" AGENT_TIMING=1 >/dev/null
grep -q "session image" /tmp/run.log || fail "no timings"
[[ $(wc -l </tmp/builds) == 6 ]] || fail "stale cached image"

step 5 "the entrypoint seeds the builder"
install /repo/launcher.sh /usr/local/bin/launcher.sh
install -d /usr/local/lib/agent-guards/fleet
printf '#!/bin/sh\necho "$@" >/tmp/seeded\n' >/usr/local/lib/agent-guards/fleet/builder.py
chmod +x /usr/local/lib/agent-guards/fleet/builder.py
# The rest of the entrypoint needs the built image, so only its start is run.
runuser -u openagent -- env HOME=/home/openagent timeout 60 /repo/entrypoint.sh >/tmp/run.log 2>&1 || true
[[ "$(cat /tmp/seeded)" == seed ]] || fail "entrypoint.sh did not seed the builder"
echo ">> builder hand-off ok"
