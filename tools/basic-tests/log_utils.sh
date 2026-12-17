#!/bin/bash
# Shared archive/log helpers for tools/basic-tests scripts.
#
# Results layout (override root with RESULTS_DIR):
#   results/<YYYYMMDD>/<model>/<HHMMSS>[-pid]/
#     <log|csv files>
#     raw/          (bench mode)

# Make a string safe for use as a single path component.
sanitize_name() {
    local s="${1:-_unknown}"
    s="${s//\//_}"
    s="${s// /_}"
    printf '%s' "$s"
}

# archive_begin <script_dir> <model> <bench|log|csv> <prefix>
#
# Creates a per-run directory and starts capturing output:
#   bench : sets OUT_DIR=<run>/raw, RESULT_CSV=<run>/<prefix>-<model>.csv,
#           LOG_FILE=<run>/<prefix>-<model>.log; tees stdout+stderr to LOG_FILE
#   log   : sets LOG_FILE=<run>/<prefix>.log; tees stdout+stderr to LOG_FILE
#   csv   : sets CSV_FILE=<run>/<prefix>.csv; tees stdout only to CSV_FILE
# Returns non-zero when the run directory cannot be created.
archive_begin() {
    local script_dir="$1" model="$2" mode="$3" prefix="$4"
    local results_root safe

    results_root="${RESULTS_DIR:-${script_dir}/results}"
    safe="$(sanitize_name "${model:-_unknown}")"
    RESULT_DIR="${results_root}/$(date +%Y%m%d)/${safe}/$(date +%H%M%S)"
    [ -e "$RESULT_DIR" ] && RESULT_DIR="${RESULT_DIR}-$$"
    mkdir -p "$RESULT_DIR" 2>/dev/null || return 1

    case "$mode" in
        bench)
            OUT_DIR="${RESULT_DIR}/raw"
            mkdir -p "$OUT_DIR" 2>/dev/null || return 1
            RESULT_CSV="${RESULT_DIR}/${prefix}-${safe}.csv"
            LOG_FILE="${RESULT_DIR}/${prefix}-${safe}.log"
            ;;
        log)
            LOG_FILE="${RESULT_DIR}/${prefix}.log"
            ;;
        csv)
            CSV_FILE="${RESULT_DIR}/${prefix}.csv"
            ;;
        *)
            return 2
            ;;
    esac

    if command -v tee >/dev/null 2>&1; then
        case "$mode" in
            bench|log) exec > >(tee "$LOG_FILE") 2>&1 ;;
            csv)       exec > >(tee "$CSV_FILE") ;;
        esac
    fi
    return 0
}
