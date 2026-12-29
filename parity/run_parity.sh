#!/usr/bin/env bash
# ARC-AGI-3 parity runner: original side and Harbor side, fully serial (one game at a time) to
# avoid provider rate limits.
#
# A game that ends from a provider/infra error is rerun from scratch, up to MAX_ATTEMPTS times.
# Invalid attempts are kept and listed in the summary.
#
# Usage:
#   bash parity/run_parity.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FORK_DIR="${FORK_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"
ADAPTERS_DIR="${ADAPTERS_DIR:-$(cd "$FORK_DIR/../adapters" && pwd)}"
OUT="${OUT:-$FORK_DIR/../arc-agi-3-parity-out}"  # outside both repos

CONFIG="${CONFIG:-deepseek-v4-1-flash-low-provider-adapter-parity}"
GAMES=(${GAMES:-vc33-5430563c lp85-305b61c3 sb26-7fbdac44 tu93-0768757b s5i5-18d95033})
RUNS="${RUNS:-2}"
MAX_ATTEMPTS="${MAX_ATTEMPTS:-3}"
COOLDOWN_SEC="${COOLDOWN_SEC:-120}"  # pause after an invalid attempt
DATASET="$ADAPTERS_DIR/datasets/arc-agi-3-parity"

VALID_OUTCOMES="WIN GAME_OVER TIMEOUT MAX_ACTIONS"

mkdir -p "$OUT/original" "$OUT/harbor"
LOG="$OUT/run_parity.log"
exec > >(tee -a "$LOG") 2>&1

log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $*"; }

# Prints the outcome from a run_meta.json, or nothing
outcome_of() {
    python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("outcome") or "")' "$1" 2>/dev/null
}

is_valid_outcome() {
    [[ -n "$1" && " $VALID_OUTCOMES " == *" $1 "* ]]
}

preflight() {
    log "Preflight"
    local ok=1
    grep -q '^BASETEN_API_KEY=.\+' "$FORK_DIR/.env" 2>/dev/null || { log "ERROR: BASETEN_API_KEY missing in $FORK_DIR/.env"; ok=0; }
    grep -q '^ARC_API_KEY=.\+' "$FORK_DIR/.env" 2>/dev/null || { log "ERROR: ARC_API_KEY missing in $FORK_DIR/.env"; ok=0; }
    grep -q '^BASETEN_API_KEY=.\+' "$ADAPTERS_DIR/.env" 2>/dev/null || { log "ERROR: BASETEN_API_KEY missing in $ADAPTERS_DIR/.env"; ok=0; }
    docker info >/dev/null 2>&1 || { log "ERROR: Docker is not running (or this user can't access it)"; ok=0; }
    command -v uv >/dev/null || { log "ERROR: uv not installed"; ok=0; }
    (cd "$FORK_DIR" && uv run main.py --list-configs 2>/dev/null | grep -q "$CONFIG") || { log "ERROR: config $CONFIG not found in fork"; ok=0; }
    [[ $ok == 1 ]] || exit 1

    # Record exactly what ran
    mkdir -p "$OUT/provenance"
    git -C "$FORK_DIR" rev-parse HEAD > "$OUT/provenance/fork_head.txt"
    git -C "$FORK_DIR" diff > "$OUT/provenance/fork.diff"
    git -C "$ADAPTERS_DIR" rev-parse HEAD > "$OUT/provenance/adapters_head.txt"
    git -C "$ADAPTERS_DIR" diff -- src/arc-agi-3 > "$OUT/provenance/adapters.diff"
    { echo "config=$CONFIG"; echo "games=${GAMES[*]}"; echo "runs=$RUNS"; date -u; } > "$OUT/provenance/settings.txt"
    log "Preflight OK"
}

generate_dataset() {
    log "Generating parity dataset at $DATASET"
    (cd "$ADAPTERS_DIR/src/arc-agi-3" && uv run arc-agi-3 --output-dir "$DATASET" --split parity \
        --max-actions-multiplier 5 --agent-timeout-sec 3600 --overwrite) || { log "ERROR: dataset generation failed"; exit 1; }
}

run_original() {
    local run=$1 game=$2 dest="$OUT/original/run$run/$game"

    if [[ -f "$dest/VALID" ]]; then log "original run$run $game: already valid, skipping"; return; fi

    for attempt in $(seq 1 "$MAX_ATTEMPTS"); do
        rm -rf "$dest"; mkdir -p "$dest"; touch "$dest/.start"
        log "original run$run $game: attempt $attempt"

        (cd "$FORK_DIR" && OPERATION_MODE=competition timeout 3h uv run main.py --config "$CONFIG" -g "$game") \
            > "$dest/stdout.log" 2>&1

        cp "$FORK_DIR/logs.log" "$dest/logs.log" 2>/dev/null
        mkdir -p "$dest/recordings"
        find "$FORK_DIR/recordings" -maxdepth 1 -name "$game*" -newer "$dest/.start" -exec mv {} "$dest/recordings/" \;

        local meta outcome
        meta=$(find "$dest/recordings" -name run_meta.json | head -1)
        outcome=$([[ -n "$meta" ]] && outcome_of "$meta")

        if is_valid_outcome "$outcome"; then
            echo "$outcome" > "$dest/VALID"
            log "original run$run $game: VALID ($outcome)"
            return
        fi

        log "original run$run $game: INVALID (outcome='${outcome:-none}'); keeping as $dest.invalid-a$attempt"
        mv "$dest" "$dest.invalid-a$attempt"
        sleep "$COOLDOWN_SEC"
    done
    log "original run$run $game: FAILED after $MAX_ATTEMPTS attempts"
}

run_harbor() {
    local run=$1 game=$2 jobs="$OUT/harbor/run$run" name="$game"

    if [[ -f "$jobs/$name/VALID" ]]; then log "harbor run$run $game: already valid, skipping"; return; fi

    for attempt in $(seq 1 "$MAX_ATTEMPTS"); do
        rm -rf "${jobs:?}/$name"; mkdir -p "$jobs"
        log "harbor run$run $game: attempt $attempt"

        (cd "$ADAPTERS_DIR" && PYTHONPATH=src/arc-agi-3 timeout 3h uv run -p 3.13 --no-project \
            --with-editable "src/arc-agi-3[parity]" --with-editable "$FORK_DIR" \
            harbor run -p "$DATASET" -i "*$game*" -a arc_agi_3_agent:ArcAgi3Agent -m "$CONFIG" \
            -n 1 -r 0 --agent-timeout-multiplier 2 --env-file .env \
            -o "$jobs" --job-name "$name") > "$jobs/$name.stdout.log" 2>&1

        local meta outcome reward
        meta=$(find "$jobs/$name" -path "*agent/benchmarking/run_meta.json" 2>/dev/null | head -1)
        outcome=$([[ -n "$meta" ]] && outcome_of "$meta")
        reward=$(find "$jobs/$name" -path "*verifier/reward.txt" 2>/dev/null | head -1)

        if is_valid_outcome "$outcome" && [[ -n "$reward" ]]; then
            mv "$jobs/$name.stdout.log" "$jobs/$name/stdout.log"
            echo "$outcome" > "$jobs/$name/VALID"
            log "harbor run$run $game: VALID ($outcome, reward $(cat "$reward"))"
            return
        fi

        log "harbor run$run $game: INVALID (outcome='${outcome:-none}', reward file: ${reward:-none}); keeping as $name.invalid-a$attempt"
        mv "$jobs/$name" "$jobs/$name.invalid-a$attempt" 2>/dev/null
        mv "$jobs/$name.stdout.log" "$jobs/$name.invalid-a$attempt.stdout.log" 2>/dev/null
        sleep "$COOLDOWN_SEC"
    done
    log "harbor run$run $game: FAILED after $MAX_ATTEMPTS attempts"
}

preflight
generate_dataset

for run in $(seq 1 "$RUNS"); do
    for game in "${GAMES[@]}"; do run_original "$run" "$game"; done
    for game in "${GAMES[@]}"; do run_harbor "$run" "$game"; done
done

log "All runs finished. Scoring:"
python3 "$SCRIPT_DIR/score_parity.py" "$OUT"
