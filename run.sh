#!/usr/bin/env bash
# Build and run an opencode session backed by a local Ollama server.
#
# Two containers: one Ollama server per host (OLLAMA_NAME), shared by every
# session on it and keeping its weights under the shared scratch mount, and
# one opencode container per session, run as the invoking identity with its
# UID/GID and home path so bind-mounted paths keep their ownership. The two
# meet on a user-defined docker network, so the server is never published on
# a host port. The server is stopped when the last session on the host exits.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=launcher.sh
source "${SCRIPT_DIR}/launcher.sh"

# The shared identities exist with the same UID/GID on every host, so keys and
# file ownership follow the account rather than the machine.
CONTAINER_USER="$(id -un)"
OPENAGENT_USERS="${OPENAGENT_USERS:-claude ansible openagent}"
if [[ " ${OPENAGENT_USERS} " != *" ${CONTAINER_USER} "* ]]; then
    echo "!! run.sh must run as one of: ${OPENAGENT_USERS}, not ${CONTAINER_USER}" >&2
    exit 1
fi
CONTAINER_UID="$(id -u)"
CONTAINER_GROUP="${CONTAINER_GROUP:-sw}"
CONTAINER_GID="$(getent group "${CONTAINER_GROUP}" | cut -d: -f3)"
DOCKER_GID="$(getent group docker | cut -d: -f3)"

# The host is the one whose daemon runs the containers, which is not
# hostname when run.sh itself runs inside a container.
HOST="${OPENAGENT_HOST:-$(docker info -f '{{.Name}}')}"
HOST="${HOST%%.*}"
REPO_NAME="$(basename "$(pwd)")"
NAME="openagent-${HOST}-${REPO_NAME}"

# The terminal's title is the container name, written here and nowhere else:
# the client's own title updates are switched off in the image, so a window
# always says which container it holds, and "(exited)" once it is gone.
set_title() {
    if [[ -t 1 ]]; then
        printf '\033]0;%s\007' "$1"
    fi
}
set_title "${NAME}"

# hosts/<hostname>.sh is sourced before the defaults below are applied, so it
# can set its own defaults with ${VAR:-value} and the caller's environment
# still wins over both. It may also append docker flags for the session
# (HOST_DOCKER_ARGS) or the server (OLLAMA_DOCKER_ARGS), such as --gpus.
HOST_DOCKER_ARGS=()
OLLAMA_DOCKER_ARGS=()
HOST_CONFIG="${SCRIPT_DIR}/hosts/${HOST}.sh"
if [[ -f "${HOST_CONFIG}" ]]; then
    # shellcheck disable=SC1090
    source "${HOST_CONFIG}"
fi

SCRATCH="${SCRATCH:-/scratch}"
OLLAMA_DIR="${OLLAMA_DIR:-${SCRATCH}/ollama}"
# Directories the session sees at their host paths, whitespace-separated.
OPENAGENT_MOUNTS="${OPENAGENT_MOUNTS:-${SCRATCH}/openagent ${SCRATCH}/tmp ${SCRATCH}/datasets}"
OLLAMA_NAME="${OLLAMA_NAME:-openagent-ollama}"
NETWORK="${NETWORK:-openagent}"
OPENAGENT_MODEL="${OPENAGENT_MODEL:-qwen3:4b}"
OLLAMA_CONTEXT_LENGTH="${OLLAMA_CONTEXT_LENGTH:-196608}"
OLLAMA_KV_CACHE_TYPE="${OLLAMA_KV_CACHE_TYPE:-q8_0}"
OLLAMA_FLASH_ATTENTION="${OLLAMA_FLASH_ATTENTION:-1}"
GGML_CUDA_DISABLE_GRAPHS="${GGML_CUDA_DISABLE_GRAPHS:-}"
OLLAMA_KEEP_ALIVE="${OLLAMA_KEEP_ALIVE:--1}"
OPENAGENT_OUTPUT_LIMIT="${OPENAGENT_OUTPUT_LIMIT:-32768}"
OPENAGENT_THINK="${OPENAGENT_THINK:-xhigh}"
OPENAGENT_VISION="${OPENAGENT_VISION:-}"
OPENAGENT_DRAFT="${OPENAGENT_DRAFT:-}"

PIDS_LIMIT="${PIDS_LIMIT:-2048}"
HOST_MEM_BYTES="$(free -b | awk '/^Mem:/{print $2}')"
MEMORY_LIMIT="${MEMORY_LIMIT:-$(((HOST_MEM_BYTES - 1073741824) / 1048576))m}"

# Print the resolved configuration and stop, without building or running.
if [[ -n "${OPENAGENT_DRY_RUN:-}" ]]; then
    for var in HOST OPENAGENT_MODEL OLLAMA_CONTEXT_LENGTH OLLAMA_KV_CACHE_TYPE \
        OLLAMA_FLASH_ATTENTION GGML_CUDA_DISABLE_GRAPHS OLLAMA_KEEP_ALIVE OPENAGENT_OUTPUT_LIMIT OPENAGENT_THINK OPENAGENT_VISION \
        OPENAGENT_DRAFT OLLAMA_DIR OPENAGENT_MOUNTS; do
        printf '%s=%s\n' "${var}" "${!var}"
    done
    printf 'HOST_DOCKER_ARGS=%s\nOLLAMA_DOCKER_ARGS=%s\n' \
        "${HOST_DOCKER_ARGS[*]}" "${OLLAMA_DOCKER_ARGS[*]}"
    exit 0
fi

# The checkout belongs to one identity, so git refuses the others' build-time
# commit lookup; the images do not use it.
export BUILDX_GIT_INFO=0
IMAGE="${IMAGE:-openagent:local-${CONTAINER_UID}}"
IMAGE_FILES=(.dockerignore package.json package-lock.json entrypoint.sh overlay.sh launcher.sh opencode-config.sh)
for ref in "${AGENT_BASE:-}" "${OPENCODE_DIST:-}"; do
    if [[ -n ${ref} && ! ${ref} =~ ^[^[:space:]]+@sha256:[0-9a-f]{64}$ ]]; then
        echo "!! AGENT_BASE and OPENCODE_DIST require digest-pinned image references" >&2
        exit 1
    fi
done
agent_phase configuration
# The server runs the stock Ollama image pinned in Dockerfile.ollama, which
# exists only for dependabot to track: building it would refetch the base image
# whenever the build cache lacks it, though the image store holds it.
OLLAMA_IMAGE="$(awk '$1 == "FROM" {print $2; exit}' "${SCRIPT_DIR}/Dockerfile.ollama")"
if ! docker image inspect "${OLLAMA_IMAGE}" >/dev/null 2>&1; then
    echo ">> pulling ${OLLAMA_IMAGE}" >&2
    docker pull "${OLLAMA_IMAGE}" >&2
fi
agent_phase "server image"
agent_image "${IMAGE}" Dockerfile.opencode opencode \
    --build-arg "AGENT_BASE=${AGENT_BASE:-agent-base}" \
    --build-arg "OPENCODE_DIST=${OPENCODE_DIST:-opencode}" \
    --build-arg "CONTAINER_USER=${CONTAINER_USER}" \
    --build-arg "CONTAINER_GROUP=${CONTAINER_GROUP}" \
    --build-arg "UID=${CONTAINER_UID}" \
    --build-arg "GID=${CONTAINER_GID}" \
    --build-arg "DOCKER_GID=${DOCKER_GID}" \
    --build-arg "HOME_DIR=${HOME}"
agent_phase "session image"

# BUILDER: the identity's remote buildx builder (AGENT_BUILDER, default
# finf-build) as docker run options, from agent-guards' fleet/builder.py in the
# image just built; none where the identity has no such builder. -I keeps the
# host's python from importing out of the project directory.
BUILDER_ARGS=()
mapfile -d '' BUILDER_ARGS < <(
    docker run --rm --network none --entrypoint cat "${IMAGE}" \
        /usr/local/lib/agent-guards/fleet/builder.py 2>/dev/null |
        python3 -I - args ${AGENT_BUILDER+"${AGENT_BUILDER}"})

agent_phase "builder settings"
docker network inspect "${NETWORK}" >/dev/null 2>&1 ||
    docker network create "${NETWORK}" >/dev/null

# The server runs as the store's owner whichever identity starts it: Ollama
# creates parts of the store with fixed owner-only modes, so a second writing
# identity would be locked out of them.
mkdir -p "${OLLAMA_DIR}/models"
STORE_OWNER="$(stat -c %u:%g "${OLLAMA_DIR}/models")"

# Several hosts serve from the one models directory, so no server may prune
# blobs it does not recognise: they may be another host's download in flight.
OLLAMA_RUN_ARGS=(
    --network "${NETWORK}"
    --restart unless-stopped
    --user "${STORE_OWNER}"
    -v "${OLLAMA_DIR}:${OLLAMA_DIR}"
    -e "HOME=${OLLAMA_DIR}"
    -e "OLLAMA_MODELS=${OLLAMA_DIR}/models"
    -e OLLAMA_HOST=0.0.0.0:11434
    -e OLLAMA_NOPRUNE=1
    -e OLLAMA_NO_CLOUD=1
    -e "OLLAMA_FLASH_ATTENTION=${OLLAMA_FLASH_ATTENTION}"
    -e "OLLAMA_CONTEXT_LENGTH=${OLLAMA_CONTEXT_LENGTH}"
    -e "OLLAMA_KV_CACHE_TYPE=${OLLAMA_KV_CACHE_TYPE}"
    -e "OLLAMA_KEEP_ALIVE=${OLLAMA_KEEP_ALIVE}"
    ${GGML_CUDA_DISABLE_GRAPHS:+-e "GGML_CUDA_DISABLE_GRAPHS=${GGML_CUDA_DISABLE_GRAPHS}"}
    --entrypoint /bin/sh
    "${OLLAMA_DOCKER_ARGS[@]}"
)
# umask 002 keeps what the server writes to the store group-writable wherever
# Ollama does not fix the mode itself.
OLLAMA_CMD=(-c 'umask 002 && exec /bin/ollama serve')
# Debugging aid: the server keeps every inference request body under its /tmp.
[[ -n "${OLLAMA_DEBUG_LOG_REQUESTS:-}" ]] &&
    OLLAMA_RUN_ARGS+=(-e "OLLAMA_DEBUG_LOG_REQUESTS=${OLLAMA_DEBUG_LOG_REQUESTS}")

# The server runs only while the host has sessions: the last one to exit stops
# it. Starting a server through to creating the session container, and the
# exit check, hold one host-wide lock, so a session never counts as absent
# while it is still starting.
SERVER_LOCK="${OLLAMA_DIR}/.${OLLAMA_NAME}-${HOST}.lock"
[[ -f "${SERVER_LOCK}" ]] || install -m 0664 /dev/null "${SERVER_LOCK}"
exec 8>"${SERVER_LOCK}"
flock 8

# The server is shared, so it is replaced only when what it would be started
# with has changed: the image or any of its run arguments. The spec is stored
# as a label and compared, rather than recreating on every run and cutting off
# the host's other sessions; a stopped server with the same spec is restarted.
SPEC="$(printf '%s\n' "$(docker image inspect -f '{{.Id}}' "${OLLAMA_IMAGE}")" \
    "${OLLAMA_RUN_ARGS[@]}" "${OLLAMA_CMD[@]}" | sha256sum | cut -c1-64)"
RUNNING="$(docker inspect -f '{{.State.Running}} {{index .Config.Labels "openagent.spec"}}' \
    "${OLLAMA_NAME}" 2>/dev/null || true)"
if [[ "${RUNNING}" == "false ${SPEC}" ]]; then
    docker start "${OLLAMA_NAME}" >/dev/null
elif [[ "${RUNNING}" != "true ${SPEC}" ]]; then
    if [[ -n "${RUNNING}" ]]; then
        echo ">> replacing ${OLLAMA_NAME}" >&2
        docker rm -f "${OLLAMA_NAME}" >/dev/null
    fi
    docker run -d --name "${OLLAMA_NAME}" --label "openagent.spec=${SPEC}" \
        "${OLLAMA_RUN_ARGS[@]}" "${OLLAMA_IMAGE}" "${OLLAMA_CMD[@]}" >/dev/null
fi

ready=0
for _ in $(seq 60); do
    if docker exec "${OLLAMA_NAME}" ollama list >/dev/null 2>&1; then
        ready=1
        break
    fi
    sleep 1
done
if [[ ${ready} != 1 ]]; then
    echo "!! Ollama failed to start" >&2
    exit 1
fi
agent_phase "Ollama ready"

# A missing model is made under a lock in the shared directory, so hosts
# starting together download or derive it once between them; the check repeats
# under the lock because the winner populates the store while the others wait.
has_model() {
    docker exec "${OLLAMA_NAME}" ollama show "$1" >/dev/null 2>&1
}
ensure_model() {
    local model="$1"
    shift
    has_model "${model}" && return 0
    local lock="${OLLAMA_DIR}/.pull.lock"
    [[ -f "${lock}" ]] || install -m 0664 /dev/null "${lock}"
    (
        flock 9
        has_model "${model}" || "$@"
    ) 9>"${lock}"
}
TTY=()
[[ -t 1 ]] && TTY=(-t)
if ! SHOW="$(docker exec "${OLLAMA_NAME}" ollama show "${OPENAGENT_MODEL}" 2>/dev/null)"; then
    ensure_model "${OPENAGENT_MODEL}" \
        docker exec "${TTY[@]}" "${OLLAMA_NAME}" ollama pull "${OPENAGENT_MODEL}"
    SHOW="$(docker exec "${OLLAMA_NAME}" ollama show "${OPENAGENT_MODEL}")"
fi

# A model is served as a copy sharing its blobs, without what the session does
# not need: unless OPENAGENT_VISION is set, its vision projector ("-text"), and
# unless OPENAGENT_DRAFT is set, its multi-token prediction draft ("-nodraft"),
# so their VRAM goes to layers instead. "ollama show" writes the weights as the
# Modelfile's first FROM and each projector as a later one; a draft_num_predict
# of 0 starts the server without speculative decoding.
# shellcheck disable=SC2317,SC2329 # invoked through ensure_model
derive() {
    docker exec "${OLLAMA_NAME}" ollama show --modelfile "$1" |
        awk -v proj="$3" -v draft="$4" '
            f || !/^(FROM |#|$)/ {f = 1}
            draft && /^PARAMETER draft_num_predict / {next}
            f || !/^FROM / || !(proj && n++)
            END {if (draft) print "PARAMETER draft_num_predict 0"}' |
        docker exec -i "${OLLAMA_NAME}" ollama create "$2" -f /dev/stdin
}
DROP_PROJ=0
DROP_DRAFT=0
SUFFIX=""
if [[ -z "${OPENAGENT_VISION}" && "${SHOW}" =~ $'\n'\ *Projector\ *$'\n' ]]; then
    DROP_PROJ=1
    SUFFIX+="-text"
fi
if [[ -z "${OPENAGENT_DRAFT}" && "${SHOW}" =~ \ draft_num_predict\ +[1-9] ]]; then
    DROP_DRAFT=1
    SUFFIX+="-nodraft"
fi
if [[ -n "${SUFFIX}" ]]; then
    ensure_model "${OPENAGENT_MODEL}${SUFFIX}" derive "${OPENAGENT_MODEL}" \
        "${OPENAGENT_MODEL}${SUFFIX}" "${DROP_PROJ}" "${DROP_DRAFT}"
    OPENAGENT_MODEL="${OPENAGENT_MODEL}${SUFFIX}"
fi

agent_phase "model selection"

# Host-backed /tmp, one directory per session name, emptied here so a session
# never inherits the previous one's scratch. The venv the entrypoint keeps in
# it is the one exception, so installed packages survive restarts.
TMP_DIR="${SCRATCH}/tmp/${NAME}"
mkdir -p "${TMP_DIR}"
find "${TMP_DIR}" -mindepth 1 -maxdepth 1 ! -name venv -exec rm -rf {} +

# Optional host state, mounted only where it exists: docker would otherwise
# materialise a missing source as a root-owned directory on the host. Each
# target is mounted once, as docker refuses a duplicate mount point.
MOUNTS=()
declare -A MOUNTED=([/tmp]=1)
mount_if() {
    [[ -e "$1" && -z "${MOUNTED[$1]:-}" ]] || return 0
    MOUNTED[$1]=1
    MOUNTS+=(-v "$1:$1${2:+:$2}")
}
mount_if "$(pwd)"
read -ra paths <<<"${OPENAGENT_MOUNTS}"
for path in "${paths[@]}"; do
    mount_if "${path}"
done
mount_if /etc/pip.conf ro
mount_if /etc/apt/apt.conf ro
mount_if "${HOME}/.gitconfig" ro
mount_if "${HOME}/.config/gh"
if [[ -d "${HOME}/.ssh" ]]; then
    # ~/.ssh stays read-only; ssh records new host keys in a writable directory
    # beside it (see the image's ssh_config).
    install -d -m 0700 "${HOME}/.ssh/known_hosts.d"
    mount_if "${HOME}/.ssh" ro
    mount_if "${HOME}/.ssh/known_hosts.d"
fi
while IFS= read -r -d '' path; do
    mount_if "${path}" ro
done < <(find /etc/apt/apt.conf.d -maxdepth 1 -iname '*proxy*' -print0 2>/dev/null)

TTY=(-i)
[[ -t 0 ]] && TTY=(-it)

docker create --rm "${TTY[@]}" \
    --name "${NAME}" \
    --init \
    --network "${NETWORK}" \
    --pids-limit "${PIDS_LIMIT}" \
    --memory "${MEMORY_LIMIT}" \
    "${HOST_DOCKER_ARGS[@]}" \
    "${BUILDER_ARGS[@]}" \
    -e "OLLAMA_HOST=http://${OLLAMA_NAME}:11434" \
    -e "OLLAMA_CONTEXT_LENGTH=${OLLAMA_CONTEXT_LENGTH}" \
    -e "OPENAGENT_MODEL=${OPENAGENT_MODEL}" \
    -e "OPENAGENT_OUTPUT_LIMIT=${OPENAGENT_OUTPUT_LIMIT}" \
    -e "OPENAGENT_THINK=${OPENAGENT_THINK}" \
    -e AGENT_TIMING \
    -e GH_TOKEN \
    -v "${TMP_DIR}:/tmp" \
    -v /var/run/docker.sock:/var/run/docker.sock \
    "${MOUNTS[@]}" \
    -w "$(pwd)" \
    "${IMAGE}" "$@" >/dev/null
flock -u 8
agent_phase "session creation"

STATUS=0
docker start -ai "${NAME}" || STATUS=$?
set_title "${NAME} (exited)"

flock 8
if ! grep -qvx "${OLLAMA_NAME}" < <(docker ps -a --filter "network=${NETWORK}" \
    --filter status=created --filter status=running --format '{{.Names}}'); then
    docker stop "${OLLAMA_NAME}" >/dev/null 2>&1 || true
fi
exit "${STATUS}"
