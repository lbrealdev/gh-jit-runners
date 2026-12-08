#!/usr/bin/env bash
# Ephemeral GitHub Actions runner loop (or daily prune).
#
# Two registration modes, chosen by what is set in /etc/gh-runner.env:
#   REPOS="owner/a owner/b"  repository-level JIT, one repo per cycle. Needs no
#                            organization permission and no runner group.
#   ORG + GROUP_ID           organization-level JIT into a runner group.
#
# Reads GH_TOKEN, LABELS, CPUS, MEMORY, SWAP (and REPOS or ORG+GROUP_ID) from
# the environment. Does not change the host firewall.
set -euo pipefail

IMAGE=ghcr.io/actions/actions-runner:latest
CACHE_LIMIT_BYTES=$((8 * 1024 * 1024 * 1024))
# Bind-mounted cache directories, as "host-subdir:container-path".
# A Docker volume only holds ~/.cache well. rustup keeps the extracted
# toolchain (about 1.3 GB) in ~/.rustup, cargo keeps the registry and binaries
# in ~/.cargo, and mise keeps installed tools in ~/.local; without those three,
# every ephemeral container re-downloads the whole toolchain.
# Bind mounts, not named volumes: the image ships none of these directories, and
# Docker materialises a missing volume mountpoint as root:root inside it, so the
# runner (uid 1001) cannot write. A host directory created here with the right
# owner has no such race and can be inspected with plain ls.
CACHE_ROOT=${CACHE_ROOT:-/var/lib/gh-runner-cache}
CACHE_PATHS=(
  "cache:/home/runner/.cache"
  "rustup:/home/runner/.rustup"
  "cargo:/home/runner/.cargo"
  "local:/home/runner/.local"
)
API=https://api.github.com
# Upper bound for one cycle, in seconds. Two things depend on it:
#   1. A runner that loses its broker session retries internally and never exits,
#      so `docker start -a` would block forever and the loop would stop minting.
#   2. With REPOS set, the loop registers against one repository at a time. If
#      that repository has nothing queued, the runner sits idle until this fires
#      and the rotation moves on. Probing the queue instead would need Actions:read,
#      which a token scoped only to Administration does not have.
# So: keep it comfortably above your slowest job, and no larger than you are
# willing to starve the other repositories in REPOS.
JOB_TIMEOUT=${JOB_TIMEOUT:-900}

# Rotates through REPOS so both repositories get served by one VM.
REPO_CURSOR=0
# When REPO_ONLY is set, this loop serves exactly that repository and never
# rotates. Run one unit per repository to get parallel service instead of
# one loop round-robining between them.
REPO_ONLY=${REPO_ONLY:-}

usage() {
  echo "Usage: $0 [run|prune]"
  echo "run (default): pull the runner image, mint a JIT config, run one job, repeat."
  echo "prune: docker system prune, and empty the caches when they exceed 8 GB."
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "$1 is required." >&2
    exit 1
  }
}

# Convert Docker size suffixes (b/k/m/g) to bytes. k/m/g are binary (1024).
# SWAP is Docker --memory-swap: the total of memory plus swap, not extra swap.
docker_bytes() {
  local raw=${1:?missing size}
  local lower=${raw,,}
  local n unit
  if [[ "$lower" =~ ^([0-9]+)([bkmgt]i?b?)?$ ]]; then
    n=${BASH_REMATCH[1]}
    unit=${BASH_REMATCH[2]}
  else
    echo "Invalid size: $raw" >&2
    return 1
  fi
  case "$unit" in
    '' | b) printf '%s\n' "$n" ;;
    k | kb | ki | kib) printf '%s\n' "$((n * 1024))" ;;
    m | mb | mi | mib) printf '%s\n' "$((n * 1024 * 1024))" ;;
    g | gb | gi | gib) printf '%s\n' "$((n * 1024 * 1024 * 1024))" ;;
    t | tb | ti | tib) printf '%s\n' "$((n * 1024 * 1024 * 1024 * 1024))" ;;
    *)
      echo "Invalid size unit: $raw" >&2
      return 1
      ;;
  esac
}

labels_to_json() {
  jq -nc --arg s "$1" '
    ($s
      | split(",")
      | map(gsub("^\\s+|\\s+$"; ""))
      | map(select(length > 0)))
    as $parsed
    # A JIT config replaces the default labels instead of adding to them, so
    # "self-hosted" has to be sent explicitly or runs-on: [self-hosted, x]
    # never matches and jobs sit in the queue forever.
    | (if ($parsed | index("self-hosted")) then $parsed else (["self-hosted"] + $parsed) end)
  '
}

runner_name() {
  local host ts
  host=$(hostname -s 2>/dev/null || hostname)
  host=$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9-')
  [[ -n "$host" ]] || host=runner
  ts=$(date +%s)
  printf '%s\n' "${host}-${ts}-${RANDOM}"
}

# Authorization is passed on curl's stdin via --config, never on argv.
# The endpoint is built from $1 so both registration modes share this code.
github_post_jit() {
  local endpoint=$1 data=$2 out=$3
  {
    printf 'header = "Authorization: Bearer %s"\n' "$GH_TOKEN"
    printf 'header = "Accept: application/vnd.github+json"\n'
    printf 'header = "X-GitHub-Api-Version: 2022-11-28"\n'
  } | curl -q --config - -sS -L --proto-redir =https \
    -o "$out" \
    -w '%{http_code}' \
    -X POST \
    -H 'Content-Type: application/json' \
    --data "$data" \
    "${API}${endpoint}"
}

require_run_env() {
  : "${GH_TOKEN:?GH_TOKEN is required}"
  : "${LABELS:?LABELS is required}"
  : "${CPUS:?CPUS is required}"
  : "${MEMORY:?MEMORY is required}"
  : "${SWAP:?SWAP is required}"

  if [[ -n "${REPOS:-}" ]]; then
    # Repository mode: needs no organization permission, so a fine-grained PAT
    # scoped to these repositories (Administration: read/write) is enough.
    REPO_LIST=()
    read -ra REPO_LIST <<<"${REPOS//,/ }";
    if [[ "${#REPO_LIST[@]}" -lt 1 ]]; then
      echo "REPOS is set but empty." >&2
      exit 1
    fi
    if [[ -n "$REPO_ONLY" ]]; then
      local found=0
      local q
      for q in "${REPO_LIST[@]}"; do
        [[ "$q" == "$REPO_ONLY" ]] && found=1
      done
      if ((found == 0)); then
        echo "REPO_ONLY='${REPO_ONLY}' is not in REPOS." >&2
        exit 1
      fi
    fi

    local r
    for r in "${REPO_LIST[@]}"; do
      if [[ ! "$r" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
        echo "REPOS entry '${r}' must look like owner/repo." >&2
        exit 1
      fi
    done
  else
    : "${ORG:?ORG is required when REPOS is not set}"
    : "${GROUP_ID:?GROUP_ID is required when REPOS is not set}"
    [[ "$GROUP_ID" =~ ^[0-9]+$ ]] || {
      echo "GROUP_ID must be an integer." >&2
      exit 1
    }
  fi

  local mem_b swap_b
  mem_b=$(docker_bytes "$MEMORY")
  swap_b=$(docker_bytes "$SWAP")
  if ((swap_b < mem_b)); then
    echo "SWAP (${SWAP}) must be >= MEMORY (${MEMORY}). SWAP is Docker --memory-swap (memory + swap total)." >&2
    exit 1
  fi
}

# Cycle state is global so cleanup_cycle can see it. run_once is NOT called in a
# subshell: an orphaned subshell outlives the parent on SIGTERM and keeps
# minting JIT configs, which registers phantom runners. The caller calls
# cleanup_cycle explicitly at the end of every cycle instead of relying on an
# EXIT trap.
CYCLE_ENVFILE=""
CYCLE_BODY=""
CYCLE_CID=""

cleanup_cycle() {
  if [[ -n "${CYCLE_ENVFILE}" && -f "${CYCLE_ENVFILE}" ]]; then
    rm -f -- "${CYCLE_ENVFILE}"
  fi
  if [[ -n "${CYCLE_BODY}" && -f "${CYCLE_BODY}" ]]; then
    rm -f -- "${CYCLE_BODY}"
  fi
  if [[ -n "${CYCLE_CID}" ]]; then
    docker rm -f -- "${CYCLE_CID}" >/dev/null 2>&1 || true
  fi
  CYCLE_ENVFILE=""
  CYCLE_BODY=""
  CYCLE_CID=""
}

run_once() {
  local encoded="" code="" name="" labels_json="" payload=""
  local ec
  local -a docker_args

  cleanup_cycle

  docker pull --quiet "$IMAGE" >/dev/null

  name=$(runner_name)
  labels_json=$(labels_to_json "$LABELS")
  if [[ "$(jq -r 'length' <<<"$labels_json")" -lt 1 ]]; then
    echo "LABELS must contain at least one label." >&2
    return 1
  fi

  local endpoint target
  if [[ -n "${REPOS:-}" ]]; then
    # Plain round-robin. Probing for queued runs would need Actions:read, which a
    # token scoped only to Administration does not have, so rotation is driven by
    # JOB_TIMEOUT instead: an idle repository releases the runner when the cycle
    # ceiling fires.
    if [[ -n "$REPO_ONLY" ]]; then
      target=$REPO_ONLY
    else
      target=${REPO_LIST[$((REPO_CURSOR % ${#REPO_LIST[@]}))]}
      REPO_CURSOR=$((REPO_CURSOR + 1))
    fi
    endpoint="/repos/${target}/actions/runners/generate-jitconfig"
    # The repository endpoint requires runner_group_id too; the repository's
    # default runner group is always id 1.
    payload=$(jq -nc \
      --arg name "$name" \
      --argjson labels "$labels_json" \
      '{name: $name, runner_group_id: 1, labels: $labels, work_folder: "_work"}')
  else
    target=$ORG
    endpoint="/orgs/${ORG}/actions/runners/generate-jitconfig"
    payload=$(jq -nc \
      --arg name "$name" \
      --argjson group "$GROUP_ID" \
      --argjson labels "$labels_json" \
      '{name: $name, runner_group_id: $group, labels: $labels, work_folder: "_work"}')
  fi

  umask 077
  CYCLE_BODY=$(mktemp)
  chmod 600 -- "$CYCLE_BODY"
  code=$(github_post_jit "$endpoint" "$payload" "$CYCLE_BODY")
  if [[ "$code" != "201" ]]; then
    echo "generate-jitconfig failed for ${target}: HTTP ${code}" >&2
    return 1
  fi
  encoded=$(jq -er '.encoded_jit_config' <"$CYCLE_BODY")
  rm -f -- "$CYCLE_BODY"
  CYCLE_BODY=""

  CYCLE_ENVFILE=$(mktemp)
  chmod 600 -- "$CYCLE_ENVFILE"
  printf 'ACTIONS_RUNNER_INPUT_JITCONFIG=%s\n' "$encoded" >"$CYCLE_ENVFILE"
  unset encoded

  docker_args=(
    --env-file "$CYCLE_ENVFILE"
    --cpus "$CPUS"
    --memory "$MEMORY"
    --memory-swap "$SWAP"
    --pids-limit 1024
    # exec: mise and rustup extract installers into /tmp and run them; a
    # noexec mount makes rustup-init fail with "Permission denied".
    --tmpfs "/tmp:size=1g,exec"
  )
  if [[ "${ENABLE_CACHE:-0}" == "1" ]]; then
    # Create the host directories with the runner's uid before Docker mounts
    # them. Docker creates a missing bind source as root, and the runner could
    # not write to it.
    local entry dir path
    for entry in "${CACHE_PATHS[@]}"; do
      dir=${entry%%:*}
      path=${entry#*:}
      install -d -o 1001 -g 1001 -m 0755 "${CACHE_ROOT}/${dir}"
      # install -d sets the mode but not always the owner of a directory that
      # already exists, and the loop must fix a directory left root-owned.
      chown 1001:1001 "${CACHE_ROOT}/${dir}"
      docker_args+=(--mount "type=bind,source=${CACHE_ROOT}/${dir},target=${path}")
    done
  fi

  CYCLE_CID=$(docker create "${docker_args[@]}" "$IMAGE" ./run.sh)
  rm -f -- "$CYCLE_ENVFILE"
  CYCLE_ENVFILE=""

  ec=0
  if command -v timeout >/dev/null 2>&1; then
    timeout --signal=TERM --kill-after=30 "$JOB_TIMEOUT" docker start -a "$CYCLE_CID" || ec=$?
  else
    docker start -a "$CYCLE_CID" || ec=$?
  fi
  if [[ "$ec" -eq 124 ]]; then
    echo "cycle hit JOB_TIMEOUT=${JOB_TIMEOUT}s; container killed, starting fresh." >&2
  fi
  docker rm -f -- "$CYCLE_CID" >/dev/null 2>&1 || true
  CYCLE_CID=""
  if [[ "$ec" -eq 137 ]]; then
    echo "runner container exited 137 (OOM). Grow MEMORY/SWAP or the VM." >&2
  fi
  return 0
}

run_loop() {
  local backoff=5
  local max_backoff=300

  need_cmd docker
  need_cmd curl
  need_cmd jq
  require_run_env

  local rc
  while true; do
    rc=0
    run_once || rc=$?
    cleanup_cycle

    case "$rc" in
      0)
        backoff=5
        docker image prune -f >/dev/null || true
        sleep 2
        ;;
      2)
        # Nothing queued anywhere. Idle briefly without touching the backoff;
        # this is the normal resting state, not a failure.
        backoff=5
        sleep 15
        ;;
      *)
        echo "cycle failed; sleeping ${backoff}s" >&2
        sleep "$backoff"
        backoff=$((backoff * 2))
        if ((backoff > max_backoff)); then
          backoff=$max_backoff
        fi
        ;;
    esac
  done
}

prune() {
  local total=0
  local entry dir

  need_cmd docker
  docker system prune -af --filter until=72h

  if [[ ! -d "$CACHE_ROOT" ]]; then
    return 0
  fi

  total=$(du -sb "$CACHE_ROOT" | cut -f1)
  if [[ ! "$total" =~ ^[0-9]+$ ]]; then
    echo "Could not measure ${CACHE_ROOT}." >&2
    return 1
  fi
  if ((total > CACHE_LIMIT_BYTES)); then
    echo "${CACHE_ROOT} holds ${total} bytes, over ${CACHE_LIMIT_BYTES}; emptying." >&2
    for entry in "${CACHE_PATHS[@]}"; do
      dir=${entry%%:*}
      find "${CACHE_ROOT}/${dir}" -mindepth 1 -delete 2>/dev/null || true
    done
  fi
}

case "${1:-run}" in
  run) run_loop ;;
  prune) prune ;;
  -h | --help)
    usage
    exit 0
    ;;
  *)
    echo "Unknown argument: $1" >&2
    usage >&2
    exit 2
    ;;
esac
