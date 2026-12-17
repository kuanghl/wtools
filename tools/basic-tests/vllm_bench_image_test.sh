#!/bin/bash
#
# Multimodal (image) benchmark sweep:
#   4 image-resolution profiles x concurrency {1,2,4,8,16}
#
# Uses vllm bench serve with --dataset-name random-mm to drive the
# OpenAI-compatible /v1/chat/completions endpoint.
#
# Derived metrics:
#   MEAN_OUT_TPS_PER_REQ = 1000 / mean_tpot_ms
#   P99_OUT_TPS_PER_REQ  = 1000 / p99_tpot_ms
#
# Results are archived under results/<date>/<model>/<time>/ (override: RESULTS_DIR):
#   <CSV>.csv, <CSV>.log, raw/bench_720P_c1.json


set -uo pipefail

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
BASE_URL="${VLLM_BASE_URL:-http://localhost:8000}"
LOCAL_MODEL_PATH="${VLLM_MODEL_PATH:-}"
MODEL_NAME="${VLLM_MODEL:-}"
BACKEND="openai-chat"
ENDPOINT="/v1/chat/completions"
MIN_ROUNDS=1
SLEEP_BETWEEN=2

CONCURRENCIES=(1 2 4 8 16)

# Image-resolution profiles: "NAME:HEIGHT:WIDTH"
# num_frames is fixed to 1 (still image), so only H and W vary.
PROFILES=(
  "720P:720:1280"
  "1080P:1080:1920"
  "2K:1440:2560"
  "4K:2160:3840"
)

# Text prompt / output length paired with each image.
# Kept short so the measurement focuses on image handling, not long text.
TEXT_INPUT_LEN=128
TEXT_OUTPUT_LEN=1024

# Number of images attached to each request.
MM_ITEMS_PER_REQUEST=1

# >>> WARMUP: warmup configuration
WARMUP_ENABLE=1                  # 1 = enable warmup, 0 = disable
WARMUP_SERVICE_ENABLE=1          # service-level text warmup (like the curl)
WARMUP_PROFILE_ENABLE=1          # per-resolution image-encoder warmup
WARMUP_INPUT_LEN=32
WARMUP_OUTPUT_LEN=8
WARMUP_PROMPTS=2                 # requests per warmup run
WARMUP_CONCURRENCY=1

CSV_HEADER="resolution,height,width,concurrency,completed,failed,duration_s,qps_req_s,input_throughput_tps,output_throughput_tps,mean_output_tps_per_req,p99_output_tps_per_req,e2e_throughput_tps,mean_ttft_ms,p99_ttft_ms,mean_tpot_ms,p99_tpot_ms,mean_itl_ms,p99_itl_ms,mean_e2el_ms_est,p99_e2el_ms_est"

# ----------------------------- Logging ------------------------------------

log_info()  { echo "[INFO ] $*"; }
log_warn()  { echo "[WARN ] $*"; }
log_error() { echo "[ERROR] $*"; }

start_logging() {
  local log_file="$1"

  LOG_FIFO="${RESULT_DIR}/.logfifo"
  rm -f "$LOG_FIFO"
  if ! mkfifo "$LOG_FIFO"; then
    echo "ERROR: mkfifo failed: $LOG_FIFO" >&2
    return 1
  fi

  (
    # Keep draining even if the user hits Ctrl+C; cleanup() closes the write end.
    trap '' INT TERM
    while IFS= read -r line || [ -n "$line" ]; do
      printf '%(%Y-%m-%d %H:%M:%S)T %s\n' -1 "$line"
    done < "$LOG_FIFO" | tee "$log_file"
  ) &
  LOG_PID=$!

  exec > "$LOG_FIFO" 2>&1
  return 0
}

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

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  if [ "$INTERRUPTED" -eq 1 ]; then
    log_warn "Sweep interrupted; partial results preserved${RESULT_DIR:+ in $RESULT_DIR}"
  fi
  stop_logging
  exit "$rc"
}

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

preflight_check() {
  local missing=0 cmd
  for cmd in vllm curl jq awk tee; do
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
  for cmd in vllm curl jq awk tee column; do
    if has_cmd "$cmd"; then
      case "$cmd" in
        vllm)
          local v
          if has_cmd timeout; then
            v=$(timeout 10 vllm --version 2>&1 | head -1)
          else
            v=$(vllm --version 2>&1 | head -1)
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
  echo "BASE_URL        = $BASE_URL"
  echo "MODEL_NAME      = $MODEL_NAME"
  echo "LOCAL_MODEL_PATH= $LOCAL_MODEL_PATH"
  echo "BACKEND         = $BACKEND"
  echo "ENDPOINT        = $ENDPOINT"
  echo "OUT_DIR         = $OUT_DIR"
  echo "MIN_ROUNDS      = $MIN_ROUNDS"
  echo "TEXT_INPUT_LEN  = $TEXT_INPUT_LEN"
  echo "TEXT_OUTPUT_LEN = $TEXT_OUTPUT_LEN"
  echo "SLEEP_BETWEEN   = $SLEEP_BETWEEN"
  echo "CONCURRENCIES   = ${CONCURRENCIES[*]}"
  echo "PROFILES        = ${PROFILES[*]}"
  echo "WARMUP_ENABLE   = $WARMUP_ENABLE"
  echo "===== End environment snapshot ====="
}

# ----------------------------- Archive ------------------------------------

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

# Auto-detect model from /v1/models if not specified
detect_model() {
  local resp_file
  resp_file=$(mktemp /tmp/detect_model.XXXXXX.json)

  local http_code
  http_code=$(curl -s -o "$resp_file" -w "%{http_code}" \
    --max-time 30 "${BASE_URL}/v1/models" 2>/dev/null)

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

# Append a placeholder row (all metrics N/A) when a run fails.
append_failure_row() {
  local res=$1 h=$2 w=$3 conc=$4 reason=${5:-unknown}
  echo "$res,$h,$w,$conc,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A" >> "$RESULT_CSV"
  log_warn "failure row appended (reason=$reason) for res=$res conc=$conc"
}

# >>> WARMUP: Service-level warmup (text only).
# Confirms the model is loaded and the text path is hot.
warmup_service() {
  if [ "$WARMUP_ENABLE" -ne 1 ] || [ "$WARMUP_SERVICE_ENABLE" -ne 1 ]; then
    return 0
  fi

  echo
  log_info "--- warmup: service-level (text only) ---"

  local http_code
  http_code=$(curl -s --max-time 30 -o "${OUT_DIR}/warmup_service.json" -w "%{http_code}" \
    "${BASE_URL}${ENDPOINT}" \
    -H "Content-Type: application/json" \
    -d "{
      \"model\": \"${MODEL_NAME}\",
      \"messages\": [{\"role\": \"user\", \"content\": \"97乘以23等于多少？\"}],
      \"max_tokens\": 8,
      \"temperature\": 0.0
    }")

  if [ "$http_code" = "200" ]; then
    log_info "warmup: service OK (HTTP 200)"
  else
    log_warn "warmup: service FAILED (HTTP $http_code) - check model name / server"
    cat "${OUT_DIR}/warmup_service.json" 2>/dev/null | head -c 500
    echo
  fi
}

# >>> WARMUP: Per-resolution warmup.
# Fires a couple of small random-mm requests at the exact (h, w) bucket so the
# image preprocessor / vision encoder kernels for this resolution are hot
# before we start measuring.
warmup_profile() {
  local res=$1 h=$2 w=$3

  if [ "$WARMUP_ENABLE" -ne 1 ] || [ "$WARMUP_PROFILE_ENABLE" -ne 1 ]; then
    return 0
  fi

  local bucket_config="{( ${h}, ${w}, 1): 1.0}"
  local warm_json="${OUT_DIR}/warmup_${res}.json"

  log_info "--- warmup: profile=$res (${w}x${h}) ---"

  run_cmd vllm bench serve \
    --backend "$BACKEND" \
    --base-url "$BASE_URL" \
    --model "$LOCAL_MODEL_PATH" \
    --served-model-name "$MODEL_NAME" \
    --endpoint "$ENDPOINT" \
    --dataset-name random-mm \
    --random-mm-bucket-config "$bucket_config" \
    --random-mm-base-items-per-request "$MM_ITEMS_PER_REQUEST" \
    --random-mm-num-mm-items-range-ratio 0 \
    --input-len "$WARMUP_INPUT_LEN" \
    --output-len "$WARMUP_OUTPUT_LEN" \
    --num-prompts "$WARMUP_PROMPTS" \
    --max-concurrency "$WARMUP_CONCURRENCY" \
    --save-result \
    --result-filename "$warm_json"

  if [ -f "$warm_json" ]; then
    log_info "warmup: profile=$res done"
  else
    log_warn "warmup: profile=$res produced no JSON (continuing anyway)"
  fi
}

# Extract metrics from the vllm JSON, compute derived values, append one CSV row.
collect_and_append_metrics() {
  local res=$1 h=$2 w=$3 conc=$4 json=$5 total_prompts=$6

  if ! jq empty "$json" 2>/dev/null; then
    log_error "invalid JSON: $json"
    append_failure_row "$res" "$h" "$w" "$conc" "invalid_json"
    return 1
  fi

  local COMPLETED FAILED DURATION QPS MEAN_TTFT P99_TTFT
  local MEAN_TPOT P99_TPOT MEAN_ITL P99_ITL TOTAL_IN_TOK TOTAL_OUT_TOK
  local OUTPUT_TPS OBSERVED

  COMPLETED=$(jq -r '.completed'               "$json")
  FAILED=$(jq -r '.failed'                     "$json")
  DURATION=$(jq -r '.duration'                 "$json")
  QPS=$(jq -r '.request_throughput'            "$json")
  MEAN_TTFT=$(jq -r '.mean_ttft_ms'            "$json")
  P99_TTFT=$(jq -r '.p99_ttft_ms'              "$json")
  MEAN_TPOT=$(jq -r '.mean_tpot_ms'            "$json")
  P99_TPOT=$(jq -r '.p99_tpot_ms'              "$json")
  MEAN_ITL=$(jq -r '.mean_itl_ms'              "$json")
  P99_ITL=$(jq -r '.p99_itl_ms'                "$json")
  TOTAL_IN_TOK=$(jq -r '.total_input_tokens'   "$json")
  TOTAL_OUT_TOK=$(jq -r '.total_output_tokens' "$json")
  OUTPUT_TPS=$(jq -r '.output_throughput'      "$json")

  OBSERVED=$(awk -v a="$COMPLETED" -v b="$FAILED" 'BEGIN { printf "%d", a+b }')
  if [ "$OBSERVED" -lt "$total_prompts" ]; then
    log_warn "request count short: expected=$total_prompts observed=$OBSERVED (completed=$COMPLETED failed=$FAILED)"
  fi

  # Input throughput = total_input_tokens / duration
  local INPUT_TPS
  INPUT_TPS=$(awk -v tot="$TOTAL_IN_TOK" -v d="$DURATION" \
    'BEGIN { if (d>0) printf "%.2f", tot/d; else print "N/A" }')

  # Per-request generation speed derived from TPOT
  local MEAN_OUT_TPS_PER_REQ P99_OUT_TPS_PER_REQ
  MEAN_OUT_TPS_PER_REQ=$(awk -v p="$MEAN_TPOT" \
    'BEGIN { if (p>0) printf "%.2f", 1000/p; else print "N/A" }')
  P99_OUT_TPS_PER_REQ=$(awk -v p="$P99_TPOT" \
    'BEGIN { if (p>0) printf "%.2f", 1000/p; else print "N/A" }')

  # E2E throughput = (input + output tokens) / duration
  local E2E_TPS
  E2E_TPS=$(awk -v i="$TOTAL_IN_TOK" -v o="$TOTAL_OUT_TOK" -v d="$DURATION" \
    'BEGIN { if (d>0) printf "%.2f", (i+o)/d; else print "N/A" }')

  # Estimated mean / P99 E2E latency: TTFT + TPOT * (avg_output_tokens - 1)
  local MEAN_E2EL P99_E2EL
  MEAN_E2EL=$(awk -v t="$MEAN_TTFT" -v p="$MEAN_TPOT" -v tot="$TOTAL_OUT_TOK" -v c="$COMPLETED" \
    'BEGIN { if (c>0) printf "%.2f", t + p * (tot/c - 1); else print "N/A" }')
  P99_E2EL=$(awk -v t="$P99_TTFT" -v p="$P99_TPOT" -v tot="$TOTAL_OUT_TOK" -v c="$COMPLETED" \
    'BEGIN { if (c>0) printf "%.2f", t + p * (tot/c - 1); else print "N/A" }')

  echo "$res,$h,$w,$conc,$COMPLETED,$FAILED,$DURATION,$QPS,$INPUT_TPS,$OUTPUT_TPS,$MEAN_OUT_TPS_PER_REQ,$P99_OUT_TPS_PER_REQ,$E2E_TPS,$MEAN_TTFT,$P99_TTFT,$MEAN_TPOT,$P99_TPOT,$MEAN_ITL,$P99_ITL,$MEAN_E2EL,$P99_E2EL" >> "$RESULT_CSV"

  log_info "Done: QPS=$QPS req/s | InTPS=$INPUT_TPS tok/s | OutTPS=$OUTPUT_TPS tok/s | MeanReqTPS=$MEAN_OUT_TPS_PER_REQ tok/s | P99ReqTPS=$P99_OUT_TPS_PER_REQ tok/s | E2ETPS=$E2E_TPS tok/s"
  log_info "      TTFT=${MEAN_TTFT}/${P99_TTFT} ms, TPOT=${MEAN_TPOT}/${P99_TPOT} ms, E2EL(est)=${MEAN_E2EL}/${P99_E2EL} ms"
  log_info "      completed=$COMPLETED, failed=$FAILED"
  return 0
}

# Run one vllm bench serve invocation (multimodal image) and record results.
run_one_bench() {
  local res=$1 h=$2 w=$3 conc=$4

  local total_prompts=$((conc * MIN_ROUNDS))
  local json_out="${OUT_DIR}/bench_${res}_c${conc}.json"
  local rc start_ts end_ts wall_s

  TOTAL_CONFIGS=$((TOTAL_CONFIGS + 1))

  # Lock the random-mm sampler to a single bucket: one still image at (h, w).
  local bucket_config="{( ${h}, ${w}, 1): 1.0}"

  log_info "=== resolution=$res (${w}x${h}) concurrency=$conc (total prompts: $total_prompts) ==="

  start_ts=$(date +%s)
  run_cmd vllm bench serve \
    --backend "$BACKEND" \
    --base-url "$BASE_URL" \
    --model "$LOCAL_MODEL_PATH" \
    --served-model-name "$MODEL_NAME" \
    --endpoint "$ENDPOINT" \
    --dataset-name random-mm \
    --random-mm-bucket-config "$bucket_config" \
    --random-mm-base-items-per-request "$MM_ITEMS_PER_REQUEST" \
    --random-mm-num-mm-items-range-ratio 0 \
    --input-len "$TEXT_INPUT_LEN" \
    --output-len "$TEXT_OUTPUT_LEN" \
    --num-prompts "$total_prompts" \
    --max-concurrency "$conc" \
    --save-result \
    --result-filename "$json_out"
  rc=$?
  end_ts=$(date +%s)
  wall_s=$((end_ts - start_ts))

  log_info "vllm bench serve finished in ${wall_s}s (rc=$rc)"

  if [ ! -f "$json_out" ]; then
    log_error "JSON not generated for res=$res conc=$conc"
    append_failure_row "$res" "$h" "$w" "$conc" "json_missing"
    FAILED_CONFIGS=$((FAILED_CONFIGS + 1))
    return 1
  fi

  if collect_and_append_metrics "$res" "$h" "$w" "$conc" "$json_out" "$total_prompts" && [ "$rc" -eq 0 ]; then
    SUCCESS_CONFIGS=$((SUCCESS_CONFIGS + 1))
    return 0
  else
    FAILED_CONFIGS=$((FAILED_CONFIGS + 1))
    return 1
  fi
}

# Sweep all concurrency levels for one image-resolution profile.
run_profile() {
  local res=$1 h=$2 w=$3
  local conc

  echo
  log_info "############################################################"
  log_info "# Profile: resolution=$res (${w}x${h})"
  log_info "############################################################"

  # >>> WARMUP: heat the image path for this exact resolution
  warmup_profile "$res" "$h" "$w"

  for conc in "${CONCURRENCIES[@]}"; do
    run_one_bench "$res" "$h" "$w" "$conc"
    sleep "$SLEEP_BETWEEN"
  done
}

# Sweep all profiles.
run_all_profiles() {
  local profile res h w rest

  for profile in "${PROFILES[@]}"; do
    res="${profile%%:*}"
    rest="${profile#*:}"
    h="${rest%%:*}"
    w="${rest##*:}"
    run_profile "$res" "$h" "$w"
  done
}

# ----------------------------- Summary ------------------------------------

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

# ---------------------------------- Main ----------------------------------

main() {
  preflight_logging
  SWEEP_START_TS=$(date +%s)

  local auto_detected=0
  # Auto-detect model if not specified
  if [ -z "$MODEL_NAME" ]; then
    MODEL_NAME=$(detect_model)
    if [ -z "$MODEL_NAME" ]; then
      echo "ERROR: No model specified and auto-detection failed" >&2
      echo "Set VLLM_MODEL environment variable" >&2
      exit 1
    fi
    auto_detected=1
  fi
  LOCAL_MODEL_PATH="${LOCAL_MODEL_PATH:-/models/${MODEL_NAME}}"

  setup_archive "$MODEL_NAME" "vLLM_image_bench" || {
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

  # >>> WARMUP: one-time service-level warmup before the sweep
  warmup_service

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