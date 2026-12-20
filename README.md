# openagent

Containerized [opencode](https://opencode.ai) sessions backed by a local
[Ollama](https://ollama.com) server.

## Use

    ./run.sh                  # build, start the host's Ollama server, open the opencode TUI
    ./run.sh run "<prompt>"   # any opencode args replace the TUI
    OPENAGENT_MODEL=qwen3:8b ./run.sh

Must be run as one of the shared `claude`, `ansible` or `openagent` identities. One Ollama server
container (`openagent-ollama`) runs per host and is shared by every session on
it; weights live under `/scratch/ollama`, shared by every host. The session
model (`OPENAGENT_MODEL`, default `qwen3:4b`, overridable per host) is pulled on first use, and every
tool-capable model the server holds is offered in opencode; a model's vision projector and
speculative-decoding draft are dropped unless `OPENAGENT_VISION` or
`OPENAGENT_DRAFT` is set. Host extras such as
`--gpus` are opt-in via `hosts/<hostname>.sh`.

## Guards and directives

The guards, `agent-wait`, `pr-wait`, the opencode plugin that runs the guards before each
tool call, and the global `AGENTS.md` come from the pinned
[agent-guards](https://github.com/anarkiwi/agent-guards) image, shared with
the claude and chatgpt containers. Edit directives in its
`directives/AGENTS.md.j2` and guards in its `guards/`; dependabot bumps the
pin here.

See [docs/container.md](docs/container.md).
