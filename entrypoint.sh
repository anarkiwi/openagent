#!/usr/bin/env bash
# Generate the opencode config from what the Ollama server currently holds,
# then hand over to opencode.
set -euo pipefail

# opencode is exec'd directly rather than from a login shell, so the image's
# profile.d umask never runs.
umask 002

# The builder run.sh passed in, written where buildx reads it.
BUILDER=/usr/local/lib/agent-guards/fleet/builder.py
if [[ -x "${BUILDER}" ]]; then
    "${BUILDER}" seed
fi

# A venv with the numeric stack, kept in the host-backed /tmp that run.sh
# empties of everything else, and activated so opencode's shell commands use
# it. It is recreated whenever its interpreter cannot import pip from it (first
# start, a half-written venv, or a base image whose python version moved, which
# leaves the venv's packages under a site-packages the new interpreter never
# reads), and the packages are installed only when one fails to import.
# setuptools and wheel are explicit because ensurepip supplies neither.
VENV=/tmp/venv
if ! "${VENV}/bin/python" -c 'import pip' 2>/dev/null; then
    python3 -m venv --clear "${VENV}"
fi
# shellcheck disable=SC1091
source "${VENV}/bin/activate"
if ! python -c 'import numpy, scipy, sklearn, setuptools, wheel, pylint, pysayme' 2>/dev/null; then
    pip install --progress-bar on setuptools wheel numpy scipy scikit-learn pylint pysayme
fi

CONFIG="${HOME}/.config/opencode/opencode.json"
opencode-config > "${CONFIG}"
if ! jq -e '.model' "${CONFIG}" >/dev/null; then
    echo "!! ${OPENAGENT_MODEL} is not a tool-capable model on ${OLLAMA_HOST}" >&2
    exit 1
fi

# Permission requests are auto-approved unless a rule denies them; the guards
# plugin still vetoes each call. Only the TUI and run take --auto, and the
# other subcommands reject it.
case "${1:-}" in
    run) set -- run --auto "${@:2}" ;;
    "" | -*) set -- --auto "$@" ;;
esac

exec opencode "$@"
