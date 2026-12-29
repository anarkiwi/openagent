#!/usr/bin/env bash
# Generate the opencode config from what the Ollama server currently holds,
# then hand over to opencode.
set -euo pipefail

# opencode is exec'd directly rather than from a login shell, so the image's
# profile.d umask never runs.
umask 002
# shellcheck disable=SC1091
source /usr/local/bin/launcher.sh

# The builder run.sh passed in, written where buildx reads it.
BUILDER=/usr/local/lib/agent-guards/fleet/builder.py
if [[ -x "${BUILDER}" ]]; then
    "${BUILDER}" seed
fi

# shellcheck disable=SC1091
source /usr/local/bin/overlay.sh
agent_phase "session environment"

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

agent_phase "model configuration"
exec opencode "$@"
