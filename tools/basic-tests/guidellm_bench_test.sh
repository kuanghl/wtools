#!/bin/bash
# GuideLLM benchmark sweep: 8 prompt/output-length profiles x concurrency {1,2,4,8,16}
# Uses a local tokenizer path to avoid HuggingFace network requests.
#
# Optimization notes:
#   1. Each configuration runs a fixed number of requests using the max_requests
#      constraint instead of waiting for max_duration.
#   2. max_duration is only a fallback to prevent a hung request from blocking
#      the whole sweep.
#   3. The number of requests per stream is chosen dynamically: longer outputs
#      use fewer requests per stream.
#   4. Metric extraction prefers successful requests. If successful=0, it falls
#      back to incomplete requests to avoid an entire row becoming N/A.
#   5. The CSV includes an incomplete column so data quality is easier to judge.
#
# Derived metrics:
#   MEAN_OUT_TPS_PER_REQ = 1000 / mean_tpot_ms
#   P99_OUT_TPS_PER_REQ  = 1000 / p99_tpot_ms
#
# Results are archived under results/<date>/<model>/<time>/ (override: RESULTS_DIR):
#   <CSV>.csv, <CSV>.log, raw/bench_in128_out1024_c1.json
#
# Logging / robustness improvements in this revision:
#   - Log lines are prefixed with wall-clock timestamps by a FIFO-backed reader,
#     so both terminal and LOG_FILE share the same timestamped view.
#   - tee/reader is waited on EXIT, so the last lines are not lost.
#   - Required commands are preflighted; environment/version snapshot is dumped
#     into the log before the sweep starts.
#   - run_cmd records non-zero exit codes; JSON validity is checked before
#     metrics extraction; short-fall (completed+incomplete < total_requests) is
#     reported as a WARN.
#   - SIGINT/SIGTERM are trapped, and a summary is printed on normal exit.
#   - CSV schema is unchanged (21 columns) so old/new results remain compatible.

set -uo pipefail

# ----------------------------- Globals ------------------------------------

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"

LOG_FIFO=""
LOG_PID=""
RESULT_DIR=""
RESULT_CSV=""
LOG_FILE=""
OUT_DIR=""

SWEEP_START_TS=0
TOTAL_CONFIGS=0
SUCCESS_CONFIGS=0
FAILED_CONFIGS=0
INTERRUPTED=0
CHILD_PID=""

# ----------------------------- Configuration ------------------------------

# ---- Offline configuration ----
export HF_ENDPOINT=https://hf-mirror.com
export HF_HUB_OFFLINE=1
export TRANSFORMERS_OFFLINE=1

LOCAL_MODEL_PATH="${VLLM_MODEL_PATH:-}"
MODEL_NAME="${VLLM_MODEL:-}"
TARGET_URL="${VLLM_BASE_URL:-http://localhost:8000}"

# max_duration is only a fallback. Normally the run exits after max_requests is
# satisfied. This value only prevents an abnormal hang.
MAX_DURATION_S=3600
SLEEP_BETWEEN=3

CONCURRENCIES=(1 2 4 8 16)

# "prompt_tokens:output_tokens" profiles  (== input-len : output-len)
PROFILES=(
  "128:1024"
  "1024:1024"
  "8192:1024"
  "8192:4096"
  "8192:8192"
  "8192:16384"
  "16384:1024"
  "32768:1024"
)

# CSV includes an incomplete column to make data quality easier to inspect.
CSV_HEADER="input_len,output_len,concurrency,completed,incomplete,failed,duration_s,qps_req_s,input_throughput_tps,output_throughput_tps,mean_output_tps_per_req,p99_output_tps_per_req,e2e_throughput_tps,mean_ttft_ms,p99_ttft_ms,mean_tpot_ms,p99_tpot_ms,mean_itl_ms,p99_itl_ms,mean_e2el_ms,p99_e2el_ms"

# ----------------------------- Logging ------------------------------------

# Thin level-prefixed helpers. The actual timestamp is prepended by the FIFO
# reader in start_logging() so it is applied uniformly to every line, including
# subprocess output.
log_info()  { echo "[INFO ] $*"; }
log_warn()  { echo "[WARN ] $*"; }
log_error() { echo "[ERROR] $*"; }

# Start timestamped logging: a FIFO feeds a reader that prepends the wall clock
# and tees to both the terminal and the log file. The FIFO's write side is the
# shell's stdout/stderr, so every subsequent echo/command output is captured.
start_logging() {
  local log_file="$1"

  LOG_FIFO="${RESULT_DIR}/.logfifo"
  rm -f "$LOG_FIFO"
  if ! mkfifo "$LOG_FIFO"; then
    echo "ERROR: mkfifo failed: $LOG_FIFO" >&2
    return 1
  fi

  # Reader: read lines from FIFO, prepend wall-clock, tee to file.
  # printf '%(...)T' uses bash builtin strftime so we do not fork date per line.
  (
    # Keep draining even if the user hits Ctrl+C; cleanup() closes the write end.
    trap '' INT TERM
    while IFS= read -r line || [ -n "$line" ]; do
      printf '%(%Y-%m-%d %H:%M:%S)T %s\n' -1 "$line"
    done < "$LOG_FIFO" | tee "$log_file"
  ) &
  LOG_PID=$!

  # Redirect this shell's stdout/stderr into the FIFO. Opening the write end
  # blocks until the reader opens the read end; that is expected and brief.
  exec > "$LOG_FIFO" 2>&1
  return 0
}

# Close the write end of the FIFO, wait for the reader/tee to drain, then
# remove the FIFO. Safe to call even if logging was never started.
stop_logging() {
  exec 1>&- 2>&-
  if [ -n "$LOG_PID" ]; then
    wait "$LOG_PID" 2>/dev/null || true
    LOG_PID=""
  fi
  if [ -n "$LOG_FIFO" ] && [ -p "$LOG_FIFO" ]; then
    rm -f "$LOG_FIFO"
  fi
  LOG_FIFO=""
}

# EXIT trap: finalize logging and, if interrupted, note it in the log.
cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  if [ "$INTERRUPTED" -eq 1 ]; then
    log_warn "Sweep interrupted; partial results preserved${RESULT_DIR:+ in $RESULT_DIR}"
  fi
  stop_logging
  exit "$rc"
}

# SIGINT/SIGTERM handler: stop the running child, then exit via EXIT trap.
handle_signal() {
  INTERRUPTED=1
  if [ -n "$CHILD_PID" ]; then
    kill -TERM "$CHILD_PID" 2>/dev/null || true
    wait "$CHILD_PID" 2>/dev/null || true
    CHILD_PID=""
  fi
  exit 130
}

trap cleanup EXIT
trap handle_signal INT TERM

# ----------------------------- Preflight ----------------------------------

has_cmd() { command -v "$1" >/dev/null 2>&1; }

# Check logging prerequisites before any output redirection touches a FIFO.
preflight_logging() {
  local cmd
  for cmd in mkdir mkfifo tee mktemp date; do
    if ! has_cmd "$cmd"; then
      echo "ERROR: required command not found: $cmd" >&2
      exit 1
    fi
  done
  if [ -z "$MODEL_NAME" ] && ! has_cmd curl; then
    echo "ERROR: curl is required for model auto-detection (set VLLM_MODEL to skip)" >&2
    exit 1
  fi
}

# Fail fast if a hard dependency is missing.
preflight_check() {
  local missing=0 cmd
  for cmd in guidellm jq awk tee; do
    if ! has_cmd "$cmd"; then
      log_error "required command not found: $cmd"
      missing=1
    fi
  done
  if [ "$missing" -ne 0 ]; then
    exit 1
  fi
}

# ----------------------------- Environment --------------------------------

# Dump a reproducible snapshot: host, kernel, script hash, tool versions and
# benchmark configuration. Written into the log before any run starts.
dump_environment() {
  echo "===== Environment snapshot ====="
  echo "Timestamp      : $(date '+%Y-%m-%d %H:%M:%S %Z')"
  echo "Hostname       : $(hostname 2>/dev/null || echo unknown)"
  echo "Kernel         : $(uname -a 2>/dev/null || echo unknown)"
  echo "Script         : ${BASH_SOURCE[0]:-$0}"
  if has_cmd sha256sum && [ -f "${BASH_SOURCE[0]:-$0}" ]; then
    echo "Script SHA256  : $(sha256sum "${BASH_SOURCE[0]:-$0}" 2>/dev/null | awk '{print $1}')"
  fi
  echo "Bash           : $BASH_VERSION"

  echo "--- Tool versions ---"
  for cmd in guidellm curl jq awk tee column; do
    if has_cmd "$cmd"; then
      case "$cmd" in
        guidellm)
          local v
          if has_cmd timeout; then
            v=$(timeout 10 guidellm --version 2>&1 | head -1)
          else
            v=$(guidellm --version 2>&1 | head -1)
          fi
          echo "$cmd: ${v:-unknown}"
          ;;
        *)
          echo "$cmd: $(command -v "$cmd")"
          ;;
      esac
    else
      echo "$cmd: MISSING"
    fi
  done

  echo "--- Benchmark config ---"
  echo "TARGET_URL      = $TARGET_URL"
  echo "MODEL_NAME      = $MODEL_NAME"
  echo "LOCAL_MODEL_PATH= $LOCAL_MODEL_PATH"
  echo "OUT_DIR         = $OUT_DIR"
  echo "MAX_DURATION_S  = $MAX_DURATION_S"
  echo "SLEEP_BETWEEN   = $SLEEP_BETWEEN"
  echo "CONCURRENCIES   = ${CONCURRENCIES[*]}"
  echo "PROFILES        = ${PROFILES[*]}"
  echo "===== End environment snapshot ====="
}

# ----------------------------- Archive ------------------------------------

# Create results/<date>/<model>/<time>/ and set RESULT_DIR/RESULT_CSV/LOG_FILE.
# Logging is started separately by start_logging() so directory creation cannot
# accidentally be captured into its own log.
setup_archive() {
  local model="$1" prefix="$2"
  local results_root safe
  results_root="${RESULTS_DIR:-${SCRIPT_DIR}/results}"
  safe="${model:-_unknown}"
  safe="${safe//\//_}"
  safe="${safe// /_}"
  RESULT_DIR="${results_root}/$(date +%Y%m%d)/${safe}/$(date +%H%M%S)"
  [ -e "$RESULT_DIR" ] && RESULT_DIR="${RESULT_DIR}-$$"
  OUT_DIR="${RESULT_DIR}/raw"
  mkdir -p "$OUT_DIR" || return 1
  RESULT_CSV="${RESULT_DIR}/${prefix}-${safe}.csv"
  LOG_FILE="${RESULT_DIR}/${prefix}-${safe}.log"
  return 0
}

init_csv() {
  echo "$CSV_HEADER" > "$RESULT_CSV"
}

# ----------------------------- Model --------------------------------------

# Auto-detect model from /v1/models if not specified.
detect_model() {
  local resp_file
  resp_file=$(mktemp /tmp/detect_model.XXXXXX.json)

  local http_code
  http_code=$(curl -s -o "$resp_file" -w "%{http_code}" \
    --max-time 30 "${TARGET_URL}/v1/models" 2>/dev/null)

  if [ "$http_code" = "200" ] && [ -s "$resp_file" ]; then
    local model_id
    if has_cmd jq; then
      model_id=$(jq -r '.data[0].id // empty' "$resp_file" 2>/dev/null)
    else
      model_id=$(grep -o '"id"[[:space:]]*:[[:space:]]*"[^"]*"' "$resp_file" 2>/dev/null \
        | head -1 | sed 's/.*:[[:space:]]*"//;s/"$//')
    fi
    rm -f "$resp_file"
    echo "$model_id"
    return
  fi

  rm -f "$resp_file"
  echo ""
}

# ----------------------------- Run helpers --------------------------------

# Log the exact command line before running it; stdout/stderr are already tee'd.
# Run in the background and wait so SIGINT/SIGTERM traps fire immediately.
run_cmd() {
  printf '+'
  printf ' %q' "$@"
  printf '\n'
  "$@" &
  CHILD_PID=$!
  wait "$CHILD_PID"
  local rc=$?
  CHILD_PID=""
  if [ "$rc" -ne 0 ]; then
    log_warn "command exited with rc=$rc"
  fi
  return "$rc"
}

# Decide how many requests each concurrent stream should send.
# Longer outputs take more time, so fewer requests per stream are used.
requests_per_stream() {
  local out_len=$1
  if [ "$out_len" -ge 8192 ]; then
    echo 2
  elif [ "$out_len" -ge 4096 ]; then
    echo 3
  else
    echo 5
  fi
}

# Append a placeholder row (all metrics N/A) when a run fails.
# The CSV has 21 columns: 3 metadata fields + 18 N/A fields.
# The failure reason is recorded in the log only, so the CSV schema stays stable.
append_failure_row() {
  local in_len=$1 out_len=$2 conc=$3 reason=${4:-unknown}
  echo "$in_len,$out_len,$conc,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A" >> "$RESULT_CSV"
  log_warn "failure row appended (reason=$reason) for in=$in_len out=$out_len conc=$conc"
}

# Extract metrics from the GuideLLM JSON, compute derived values, append one CSV row.
# Returns 0 on success, 1 if the JSON is invalid or extraction fails.
collect_and_append_metrics() {
  local in_len=$1 out_len=$2 conc=$3 json=$4 total_requests=$5

  if ! jq empty "$json" 2>/dev/null; then
    log_error "invalid JSON: $json"
    append_failure_row "$in_len" "$out_len" "$conc" "invalid_json"
    return 1
  fi

  local COMPLETED INCOMPLETE FAILED DURATION TOTAL_IN_TOK TOTAL_OUT_TOK
  local QPS INPUT_TPS OUTPUT_TPS E2E_TPS
  local MEAN_TTFT P99_TTFT MEAN_TPOT P99_TPOT MEAN_ITL P99_ITL
  local MEAN_OUT_TPS_PER_REQ P99_OUT_TPS_PER_REQ MEAN_E2EL P99_E2EL
  local SCOPE OBSERVED

  COMPLETED=$(jq -r '.benchmarks[0].metrics.request_totals.successful // 0' "$json")
  INCOMPLETE=$(jq -r '.benchmarks[0].metrics.request_totals.incomplete // 0' "$json")
  FAILED=$(jq -r '.benchmarks[0].metrics.request_totals.errored    // 0' "$json")
  DURATION=$(jq -r '.benchmarks[0].duration // 0' "$json")

  TOTAL_IN_TOK=$(jq -r '.benchmarks[0].metrics.text.tokens.input.total.total_sum  // 0' "$json")
  TOTAL_OUT_TOK=$(jq -r '.benchmarks[0].metrics.text.tokens.output.total.total_sum // 0' "$json")

  # Short-fall check: if observed requests are less than requested, the run was
  # likely cut short by max_duration or an error. Surface it as a WARN.
  OBSERVED=$(awk -v a="$COMPLETED" -v b="$INCOMPLETE" 'BEGIN { printf "%d", a+b }')
  if [ "$OBSERVED" -lt "$total_requests" ]; then
    log_warn "request count short: expected=$total_requests observed=$OBSERVED (completed=$COMPLETED incomplete=$INCOMPLETE failed=$FAILED)"
  fi

  # Prefer successful metrics. If there are no successful requests, fall back to
  # incomplete. Finally fall back to total. This avoids an all-N/A row when the
  # benchmark was stopped before any request completed successfully.
  if [ "$COMPLETED" -gt 0 ]; then
    SCOPE="successful"
  elif [ "$INCOMPLETE" -gt 0 ]; then
    SCOPE="incomplete"
  else
    SCOPE="total"
  fi

  # Throughputs
  if [ "$DURATION" != "0" ] && [ "$DURATION" != "null" ]; then
    QPS=$(awk -v c="$COMPLETED" -v d="$DURATION" \
      'BEGIN { if (d>0) printf "%.4f", c/d; else print "N/A" }')
    INPUT_TPS=$(awk -v i="$TOTAL_IN_TOK" -v d="$DURATION" \
      'BEGIN { if (d>0) printf "%.2f", i/d; else print "N/A" }')
    OUTPUT_TPS=$(awk -v o="$TOTAL_OUT_TOK" -v d="$DURATION" \
      'BEGIN { if (d>0) printf "%.2f", o/d; else print "N/A" }')
    E2E_TPS=$(awk -v i="$TOTAL_IN_TOK" -v o="$TOTAL_OUT_TOK" -v d="$DURATION" \
      'BEGIN { if (d>0) printf "%.2f", (i+o)/d; else print "N/A" }')
  else
    QPS="N/A"; INPUT_TPS="N/A"; OUTPUT_TPS="N/A"; E2E_TPS="N/A"
  fi

  # Latency metrics (GuideLLM already stores ms for these)
  MEAN_TTFT=$(jq -r ".benchmarks[0].metrics.time_to_first_token_ms.${SCOPE}.mean // \"N/A\"" "$json")
  P99_TTFT=$(jq -r ".benchmarks[0].metrics.time_to_first_token_ms.${SCOPE}.percentiles.p99 // \"N/A\"" "$json")
  MEAN_TPOT=$(jq -r ".benchmarks[0].metrics.time_per_output_token_ms.${SCOPE}.mean // \"N/A\"" "$json")
  P99_TPOT=$(jq -r ".benchmarks[0].metrics.time_per_output_token_ms.${SCOPE}.percentiles.p99 // \"N/A\"" "$json")
  MEAN_ITL=$(jq -r ".benchmarks[0].metrics.inter_token_latency_ms.${SCOPE}.mean // \"N/A\"" "$json")
  P99_ITL=$(jq -r ".benchmarks[0].metrics.inter_token_latency_ms.${SCOPE}.percentiles.p99 // \"N/A\"" "$json")

  # Per-request generation speed derived from TPOT
  MEAN_OUT_TPS_PER_REQ=$(awk -v p="$MEAN_TPOT" \
    'BEGIN { if (p>0) printf "%.2f", 1000/p; else print "N/A" }')
  P99_OUT_TPS_PER_REQ=$(awk -v p="$P99_TPOT" \
    'BEGIN { if (p>0) printf "%.2f", 1000/p; else print "N/A" }')

  # E2E latency: GuideLLM stores seconds -> convert to ms
  MEAN_E2EL=$(jq -r "(.benchmarks[0].metrics.request_latency.${SCOPE}.mean * 1000) // \"N/A\"" "$json")
  P99_E2EL=$(jq -r "(.benchmarks[0].metrics.request_latency.${SCOPE}.percentiles.p99 * 1000) // \"N/A\"" "$json")

  echo "$in_len,$out_len,$conc,$COMPLETED,$INCOMPLETE,$FAILED,$DURATION,$QPS,$INPUT_TPS,$OUTPUT_TPS,$MEAN_OUT_TPS_PER_REQ,$P99_OUT_TPS_PER_REQ,$E2E_TPS,$MEAN_TTFT,$P99_TTFT,$MEAN_TPOT,$P99_TPOT,$MEAN_ITL,$P99_ITL,$MEAN_E2EL,$P99_E2EL" >> "$RESULT_CSV"

  log_info "Done: QPS=$QPS req/s | InTPS=$INPUT_TPS tok/s | OutTPS=$OUTPUT_TPS tok/s | MeanReqTPS=$MEAN_OUT_TPS_PER_REQ tok/s | P99ReqTPS=$P99_OUT_TPS_PER_REQ tok/s | E2ETPS=$E2E_TPS tok/s"
  log_info "      TTFT=${MEAN_TTFT}/${P99_TTFT} ms, TPOT=${MEAN_TPOT}/${P99_TPOT} ms, E2EL=${MEAN_E2EL}/${P99_E2EL} ms"
  log_info "      scope=$SCOPE, completed=$COMPLETED, incomplete=$INCOMPLETE, failed=$FAILED"
  return 0
}

# Run one GuideLLM invocation and record results.
run_one_bench() {
  local in_len=$1 out_len=$2 conc=$3
  local json_out="${OUT_DIR}/bench_in${in_len}_out${out_len}_c${conc}.json"
  local rps total_requests rc start_ts end_ts wall_s

  TOTAL_CONFIGS=$((TOTAL_CONFIGS + 1))

  # Decide requests per stream, then multiply by concurrency to get the total.
  rps=$(requests_per_stream "$out_len")
  total_requests=$((conc * rps))

  log_info "=== prompt_tokens=$in_len output_tokens=$out_len concurrency=$conc total_requests=$total_requests ==="

  # Remove any old JSON so a failed run cannot accidentally reuse a previous file.
  rm -f "$json_out"

  start_ts=$(date +%s)
  run_cmd guidellm run \
    --backend "kind=openai_http,target=${TARGET_URL},model=${MODEL_NAME}" \
    --tokenizer "kind=huggingface_auto,model=${LOCAL_MODEL_PATH}" \
    --profile "kind=concurrent" \
    --override "profile.streams" "$conc" \
    --data "kind=synthetic_text,prompt_tokens=${in_len},output_tokens=${out_len}" \
    --constraint "kind=max_requests,count=${total_requests}" \
    --constraint "kind=max_duration,seconds=${MAX_DURATION_S}" \
    --output "kind=json,path=${json_out}" \
    --disable-console-interactive
  rc=$?
  end_ts=$(date +%s)
  wall_s=$((end_ts - start_ts))

  log_info "guidellm finished in ${wall_s}s (rc=$rc)"

  if [ ! -f "$json_out" ]; then
    log_error "JSON not generated for in=$in_len out=$out_len conc=$conc"
    append_failure_row "$in_len" "$out_len" "$conc" "json_missing"
    FAILED_CONFIGS=$((FAILED_CONFIGS + 1))
    return 1
  fi

  if collect_and_append_metrics "$in_len" "$out_len" "$conc" "$json_out" "$total_requests" && [ "$rc" -eq 0 ]; then
    SUCCESS_CONFIGS=$((SUCCESS_CONFIGS + 1))
    return 0
  else
    FAILED_CONFIGS=$((FAILED_CONFIGS + 1))
    return 1
  fi
}

# Sweep all concurrency levels for one (prompt_tokens, output_tokens) profile.
run_profile() {
  local in_len=$1 out_len=$2
  local conc

  echo
  log_info "############################################################"
  log_info "# Profile: prompt_tokens=$in_len  output_tokens=$out_len"
  log_info "############################################################"

  for conc in "${CONCURRENCIES[@]}"; do
    run_one_bench "$in_len" "$out_len" "$conc"
    sleep "$SLEEP_BETWEEN"
  done
}

# Sweep all profiles.
run_all_profiles() {
  local profile in_len out_len

  for profile in "${PROFILES[@]}"; do
    in_len="${profile%%:*}"
    out_len="${profile##*:}"
    run_profile "$in_len" "$out_len"
  done
}

# ----------------------------- Summary ------------------------------------

# Print a concise overview plus the CSV table.
print_summary() {
  local total_s=$1

  echo
  echo "===================== Sweep Summary ====================="
  echo "Total wall time : ${total_s}s"
  echo "Configs total   : $TOTAL_CONFIGS"
  echo "Configs success : $SUCCESS_CONFIGS"
  echo "Configs failed  : $FAILED_CONFIGS"
  echo "Results dir     : $RESULT_DIR"
  echo "CSV             : $RESULT_CSV"
  echo "Log             : $LOG_FILE"
  echo "Raw JSON dir    : $OUT_DIR"
  echo "========================================================="

  if has_cmd column; then
    column -t -s, "$RESULT_CSV" 2>/dev/null || cat "$RESULT_CSV"
  else
    cat "$RESULT_CSV"
  fi
}

# ----------------------------- Main ---------------------------------------

main() {
  preflight_logging
  SWEEP_START_TS=$(date +%s)

  # Auto-detect model if not specified.
  local auto_detected=0
  if [ -z "$MODEL_NAME" ]; then
    MODEL_NAME=$(detect_model)
    if [ -z "$MODEL_NAME" ]; then
      echo "ERROR: No model specified and auto-detection failed" >&2
      echo "Set VLLM_MODEL environment variable or use -m option" >&2
      exit 1
    fi
    auto_detected=1
  fi
  LOCAL_MODEL_PATH="${LOCAL_MODEL_PATH:-/models/${MODEL_NAME}}"

  setup_archive "$MODEL_NAME" "GuideLLM_text_bench" || {
    echo "ERROR: cannot create results directory" >&2
    exit 1
  }

  start_logging "$LOG_FILE" || {
    echo "ERROR: cannot start logging" >&2
    exit 1
  }

  if [ "$auto_detected" -eq 1 ]; then
    log_info "Auto-detected model: $MODEL_NAME"
  fi
  log_info "Results dir: $RESULT_DIR"

  preflight_check
  dump_environment
  init_csv
  run_all_profiles

  local end_ts total_s
  end_ts=$(date +%s)
  total_s=$((end_ts - SWEEP_START_TS))
  print_summary "$total_s"
  if [ "$FAILED_CONFIGS" -gt 0 ]; then
    return 1
  fi
  return 0
}

main "$@"