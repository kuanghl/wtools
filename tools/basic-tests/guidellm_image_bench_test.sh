#!/bin/bash
# GuideLLM image benchmark sweep: 4 image-resolution profiles x concurrency {1,2,4,8,16}
# Vision-Language Model (VLM) benchmarking with synthetic images.
#
# Resolution mapping (16:9 aspect ratio):
#   720P  -> 1280 x 720
#   1080P -> 1920 x 1080
#   2K    -> 2560 x 1440
#   4K    -> 3840 x 2160
#
# Optimization notes:
#   1. Each configuration runs a fixed number of requests using the max_requests
#      constraint instead of waiting for max_duration.
#   2. max_duration is only a fallback to prevent a hung request from blocking
#      the whole sweep.
#   3. The number of requests per stream is chosen dynamically: larger images
#      or longer outputs use fewer requests per stream.
#   4. Metric extraction prefers successful requests. If successful=0, it falls
#      back to incomplete requests to avoid an entire row becoming N/A.
#   5. The CSV includes an incomplete column so data quality is easier to judge.
#
# Derived metrics:
#   MEAN_OUT_TPS_PER_REQ = 1000 / mean_tpot_ms
#   P99_OUT_TPS_PER_REQ  = 1000 / p99_tpot_ms
#
# Results are archived under results/<date>/<model>/<time>/ (override: RESULTS_DIR):
#   <CSV>.csv, <CSV>.log, raw/bench_720p_c1.json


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

# Image resolution profiles: "label:width:height"
# All use 16:9 aspect ratio. 2K here means 2560x1440 (QHD).
IMAGE_PROFILES=(
  "720P:1280:720"
  "1080P:1920:1080"
  "2K:2560:1440"
  "4K:3840:2160"
)

# Text prompt tokens accompanying each image request
PROMPT_TOKENS=256
OUTPUT_TOKENS=1024

# CSV includes an incomplete column to make data quality easier to inspect.
CSV_HEADER="resolution,image_width,image_height,concurrency,completed,incomplete,failed,duration_s,qps_req_s,mean_image_tokens,mean_image_pixels,mean_image_bytes,output_throughput_tps,mean_output_tps_per_req,p99_output_tps_per_req,e2e_throughput_tps,mean_ttft_ms,p99_ttft_ms,mean_tpot_ms,p99_tpot_ms,mean_itl_ms,p99_itl_ms,mean_e2el_ms,p99_e2el_ms"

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
  echo "IMAGE_PROFILES  = ${IMAGE_PROFILES[*]}"
  echo "PROMPT_TOKENS   = $PROMPT_TOKENS"
  echo "OUTPUT_TOKENS   = $OUTPUT_TOKENS"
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

# Append a placeholder row (all metrics N/A) when a run fails.
# The CSV has 24 columns, so this row contains 4 metadata fields plus 20 N/A fields.
append_failure_row() {
  local res_label=$1 width=$2 height=$3 conc=$4 reason=${5:-unknown}
  echo "$res_label,$width,$height,$conc,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A" >> "$RESULT_CSV"
  log_warn "failure row appended (reason=$reason) for res=$res_label conc=$conc"
}

# Decide how many requests each concurrent stream should send.
# Larger images and longer outputs take more time, so fewer requests per stream are used.
requests_per_stream() {
  local width=$1 height=$2 out_len=$3
  local pixels=$((width * height))
  # 4K (>= 3840x2160) or very long outputs: 2 requests per stream
  # 2K (>= 2560x1440) or long outputs: 3 requests per stream
  # Others: 5 requests per stream
  if [ "$pixels" -ge 8294400 ] || [ "$out_len" -ge 4096 ]; then
    echo 2
  elif [ "$pixels" -ge 3686400 ] || [ "$out_len" -ge 2048 ]; then
    echo 3
  else
    echo 5
  fi
}

# Extract metrics from the GuideLLM JSON, compute derived values, append one CSV row.
collect_and_append_metrics() {
  local res_label=$1 width=$2 height=$3 conc=$4 json=$5 total_requests=$6

  if ! jq empty "$json" 2>/dev/null; then
    log_error "invalid JSON: $json"
    append_failure_row "$res_label" "$width" "$height" "$conc" "invalid_json"
    return 1
  fi

  local COMPLETED INCOMPLETE FAILED DURATION
  local TOTAL_IN_TOK TOTAL_OUT_TOK
  local QPS OUTPUT_TPS E2E_TPS
  local MEAN_IMAGE_TOKENS MEAN_IMAGE_PIXELS MEAN_IMAGE_BYTES
  local MEAN_TTFT P99_TTFT MEAN_TPOT P99_TPOT MEAN_ITL P99_ITL
  local MEAN_OUT_TPS_PER_REQ P99_OUT_TPS_PER_REQ MEAN_E2EL P99_E2EL
  local SCOPE OBSERVED

  COMPLETED=$(jq -r '.benchmarks[0].metrics.request_totals.successful // 0' "$json")
  INCOMPLETE=$(jq -r '.benchmarks[0].metrics.request_totals.incomplete // 0' "$json")
  FAILED=$(jq -r '.benchmarks[0].metrics.request_totals.errored    // 0' "$json")
  DURATION=$(jq -r '.benchmarks[0].duration // 0' "$json")

  TOTAL_IN_TOK=$(jq -r '.benchmarks[0].metrics.text.tokens.input.total.total_sum  // 0' "$json")
  TOTAL_OUT_TOK=$(jq -r '.benchmarks[0].metrics.text.tokens.output.total.total_sum // 0' "$json")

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

  # ---- Image / vision metrics ----
  # GuideLLM 0.8.1 stores image metrics in request-level usage objects.
  # The aggregated metrics may not contain image_tokens, image_pixels, or image_bytes.
  # Therefore, we extract them directly from all usage objects and compute the mean.
  # For image_tokens, the value is typically null in GuideLLM 0.8.1, so it will be N/A.
  MEAN_IMAGE_TOKENS=$(jq -r '
    [.. | objects | select(has("image_tokens")) | .image_tokens | select(. != null)] |
    if length > 0 then (add / length) else "N/A" end
  ' "$json")

  MEAN_IMAGE_PIXELS=$(jq -r '
    [.. | objects | select(has("image_pixels")) | .image_pixels | select(. != null)] |
    if length > 0 then (add / length) else "N/A" end
  ' "$json")

  MEAN_IMAGE_BYTES=$(jq -r '
    [.. | objects | select(has("image_bytes")) | .image_bytes | select(. != null)] |
    if length > 0 then (add / length) else "N/A" end
  ' "$json")

  # ---- Throughputs ----
  if [ "$DURATION" != "0" ] && [ "$DURATION" != "null" ]; then
    QPS=$(awk -v c="$COMPLETED" -v d="$DURATION" \
      'BEGIN { if (d>0) printf "%.4f", c/d; else print "N/A" }')
    OUTPUT_TPS=$(awk -v o="$TOTAL_OUT_TOK" -v d="$DURATION" \
      'BEGIN { if (d>0) printf "%.2f", o/d; else print "N/A" }')
    E2E_TPS=$(awk -v i="$TOTAL_IN_TOK" -v o="$TOTAL_OUT_TOK" -v d="$DURATION" \
      'BEGIN { if (d>0) printf "%.2f", (i+o)/d; else print "N/A" }')
  else
    QPS="N/A"; OUTPUT_TPS="N/A"; E2E_TPS="N/A"
  fi

  # ---- Latency metrics (GuideLLM already stores ms) ----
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

  echo "$res_label,$width,$height,$conc,$COMPLETED,$INCOMPLETE,$FAILED,$DURATION,$QPS,$MEAN_IMAGE_TOKENS,$MEAN_IMAGE_PIXELS,$MEAN_IMAGE_BYTES,$OUTPUT_TPS,$MEAN_OUT_TPS_PER_REQ,$P99_OUT_TPS_PER_REQ,$E2E_TPS,$MEAN_TTFT,$P99_TTFT,$MEAN_TPOT,$P99_TPOT,$MEAN_ITL,$P99_ITL,$MEAN_E2EL,$P99_E2EL" >> "$RESULT_CSV"

  log_info "Done: QPS=$QPS req/s | OutTPS=$OUTPUT_TPS tok/s | MeanReqTPS=$MEAN_OUT_TPS_PER_REQ tok/s | P99ReqTPS=$P99_OUT_TPS_PER_REQ tok/s | E2ETPS=$E2E_TPS tok/s"
  log_info "      TTFT=${MEAN_TTFT}/${P99_TTFT} ms, TPOT=${MEAN_TPOT}/${P99_TPOT} ms, E2EL=${MEAN_E2EL}/${P99_E2EL} ms"
  log_info "      Image: tokens=$MEAN_IMAGE_TOKENS, pixels=$MEAN_IMAGE_PIXELS, bytes=$MEAN_IMAGE_BYTES"
  log_info "      scope=$SCOPE, completed=$COMPLETED, incomplete=$INCOMPLETE, failed=$FAILED"
  return 0
}

# Run one GuideLLM invocation with a synthetic image and record results.
run_one_bench() {
  local res_label=$1 width=$2 height=$3 conc=$4
  local json_out="${OUT_DIR}/bench_${res_label}_c${conc}.json"
  local rps total_requests rc start_ts end_ts wall_s

  TOTAL_CONFIGS=$((TOTAL_CONFIGS + 1))

  # Decide requests per stream, then multiply by concurrency to get the total.
  rps=$(requests_per_stream "$width" "$height" "$OUTPUT_TOKENS")
  total_requests=$((conc * rps))

  log_info "=== resolution=$res_label (${width}x${height}) concurrency=$conc total_requests=$total_requests ==="

  # Remove any old JSON so a failed run cannot accidentally reuse a previous file.
  rm -f "$json_out"

  start_ts=$(date +%s)
  run_cmd guidellm run \
    --backend "kind=openai_http,target=${TARGET_URL},model=${MODEL_NAME}" \
    --tokenizer "kind=huggingface_auto,model=${LOCAL_MODEL_PATH}" \
    --profile "kind=concurrent" \
    --override "profile.streams" "$conc" \
    --data "kind=synthetic_text,prompt_tokens=${PROMPT_TOKENS}" \
    --data "kind=synthetic_image,width=${width},height=${height},format=jpeg,output_tokens=${OUTPUT_TOKENS}" \
    --constraint "kind=max_requests,count=${total_requests}" \
    --constraint "kind=max_duration,seconds=${MAX_DURATION_S}" \
    --output "kind=json,path=${json_out}" \
    --disable-console-interactive
  rc=$?
  end_ts=$(date +%s)
  wall_s=$((end_ts - start_ts))

  log_info "guidellm finished in ${wall_s}s (rc=$rc)"

  if [ ! -f "$json_out" ]; then
    log_error "JSON not generated for resolution=$res_label conc=$conc"
    append_failure_row "$res_label" "$width" "$height" "$conc" "json_missing"
    FAILED_CONFIGS=$((FAILED_CONFIGS + 1))
    return 1
  fi

  if collect_and_append_metrics "$res_label" "$width" "$height" "$conc" "$json_out" "$total_requests" && [ "$rc" -eq 0 ]; then
    SUCCESS_CONFIGS=$((SUCCESS_CONFIGS + 1))
    return 0
  else
    FAILED_CONFIGS=$((FAILED_CONFIGS + 1))
    return 1
  fi
}

# Sweep all concurrency levels for one resolution profile.
run_profile() {
  local res_label=$1 width=$2 height=$3
  local conc

  echo
  log_info "############################################################"
  log_info "# Image Resolution: $res_label (${width}x${height})"
  log_info "############################################################"

  for conc in "${CONCURRENCIES[@]}"; do
    run_one_bench "$res_label" "$width" "$height" "$conc"
    sleep "$SLEEP_BETWEEN"
  done
}

# Sweep all resolution profiles.
run_all_profiles() {
  local profile res_label width height

  for profile in "${IMAGE_PROFILES[@]}"; do
    res_label="${profile%%:*}"
    local rest="${profile#*:}"
    width="${rest%%:*}"
    height="${rest##*:}"
    run_profile "$res_label" "$width" "$height"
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
      echo "Set VLLM_MODEL environment variable or use -m option" >&2
      exit 1
    fi
    auto_detected=1
  fi
  LOCAL_MODEL_PATH="${LOCAL_MODEL_PATH:-/models/${MODEL_NAME}}"

  setup_archive "$MODEL_NAME" "GuideLLM_image_bench" || {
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