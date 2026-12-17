#!/bin/bash
#
# Benchmark sweep: 6 input/output-length profiles x concurrency {1,2,4,8,16}
#
# Derived metrics:
#   MEAN_OUT_TPS_PER_REQ = 1000 / mean_tpot_ms
#   P99_OUT_TPS_PER_REQ  = 1000 / p99_tpot_ms
#
# Results are archived under results/<date>/<model>/<time>/ (override: RESULTS_DIR):
#   <CSV>.csv, <CSV>.log, raw/bench_in128_out1024_c1.json


set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"

# ----------------------------- Configuration ------------------------------
BASE_URL="${VLLM_BASE_URL:-http://localhost:8000}"
LOCAL_MODEL_PATH="${VLLM_MODEL_PATH:-}"
MODEL_NAME="${VLLM_MODEL:-}"
ENDPOINT="/v1/completions"
MIN_ROUNDS=1
SLEEP_BETWEEN=2

CONCURRENCIES=(1 2 4 8 16)

# "input_len:output_len" profiles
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

CSV_HEADER="input_len,output_len,concurrency,completed,failed,duration_s,qps_req_s,input_throughput_tps,output_throughput_tps,mean_output_tps_per_req,p99_output_tps_per_req,e2e_throughput_tps,mean_ttft_ms,p99_ttft_ms,mean_tpot_ms,p99_tpot_ms,mean_itl_ms,p99_itl_ms,mean_e2el_ms_est,p99_e2el_ms_est"

# ------------------------------- Functions --------------------------------

init_csv() {
  echo "$CSV_HEADER" > "$RESULT_CSV"
}

# Create results/<date>/<model>/<time>/ and capture stdout/stderr to a log.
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
  if command -v tee >/dev/null 2>&1; then
    exec > >(tee "$LOG_FILE") 2>&1
  fi
  return 0
}

# Log the exact command line before running it; stdout/stderr are already tee'd.
run_cmd() {
  printf '+'
  printf ' %q' "$@"
  printf '\n'
  "$@"
}

has_cmd() { command -v "$1" >/dev/null 2>&1; }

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
  local in_len=$1 out_len=$2 conc=$3
  echo "$in_len,$out_len,$conc,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A,N/A" >> "$RESULT_CSV"
}

# Extract metrics from the vllm JSON, compute derived values, append one CSV row.
collect_and_append_metrics() {
  local in_len=$1 out_len=$2 conc=$3 json=$4

  local COMPLETED FAILED DURATION QPS MEAN_TTFT P99_TTFT
  local MEAN_TPOT P99_TPOT MEAN_ITL P99_ITL TOTAL_IN_TOK TOTAL_OUT_TOK
  local OUTPUT_TPS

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

  echo "$in_len,$out_len,$conc,$COMPLETED,$FAILED,$DURATION,$QPS,$INPUT_TPS,$OUTPUT_TPS,$MEAN_OUT_TPS_PER_REQ,$P99_OUT_TPS_PER_REQ,$E2E_TPS,$MEAN_TTFT,$P99_TTFT,$MEAN_TPOT,$P99_TPOT,$MEAN_ITL,$P99_ITL,$MEAN_E2EL,$P99_E2EL" >> "$RESULT_CSV"

  echo "Done: QPS=$QPS req/s | InTPS=$INPUT_TPS tok/s | OutTPS=$OUTPUT_TPS tok/s | MeanReqTPS=$MEAN_OUT_TPS_PER_REQ tok/s | P99ReqTPS=$P99_OUT_TPS_PER_REQ tok/s | E2ETPS=$E2E_TPS tok/s"
  echo "      TTFT=${MEAN_TTFT}/${P99_TTFT} ms, TPOT=${MEAN_TPOT}/${P99_TPOT} ms, E2EL(est)=${MEAN_E2EL}/${P99_E2EL} ms"
}

# Run one vllm bench serve invocation and record results.
run_one_bench() {
  local in_len=$1 out_len=$2 conc=$3

  local total_prompts=$((conc * MIN_ROUNDS))
  local json_out="${OUT_DIR}/bench_in${in_len}_out${out_len}_c${conc}.json"

  echo "=== input_len=$in_len output_len=$out_len concurrency=$conc (total prompts: $total_prompts) ==="

  run_cmd vllm bench serve \
    --backend vllm \
    --base-url "$BASE_URL" \
    --model "$LOCAL_MODEL_PATH" \
    --served-model-name "$MODEL_NAME" \
    --endpoint "$ENDPOINT" \
    --dataset-name random \
    --input-len "$in_len" \
    --output-len "$out_len" \
    --num-prompts "$total_prompts" \
    --max-concurrency "$conc" \
    --save-result \
    --result-filename "$json_out"

  if [ ! -f "$json_out" ]; then
    echo "ERROR: JSON not generated for in=$in_len out=$out_len conc=$conc"
    append_failure_row "$in_len" "$out_len" "$conc"
    return 1
  fi

  collect_and_append_metrics "$in_len" "$out_len" "$conc" "$json_out"
}

# Sweep all concurrency levels for one (input_len, output_len) profile.
run_profile() {
  local in_len=$1 out_len=$2
  local conc

  echo
  echo "############################################################"
  echo "# Profile: input_len=$in_len  output_len=$out_len"
  echo "############################################################"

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

# ---------------------------------- Main ----------------------------------

main() {
  local auto_detected=0
  # Auto-detect model if not specified
  if [ -z "$MODEL_NAME" ]; then
    MODEL_NAME=$(detect_model)
    if [ -z "$MODEL_NAME" ]; then
      echo "ERROR: No model specified and auto-detection failed"
      echo "Set VLLM_MODEL environment variable"
      exit 1
    fi
    auto_detected=1
  fi
  LOCAL_MODEL_PATH="${LOCAL_MODEL_PATH:-/models/${MODEL_NAME}}"

  setup_archive "$MODEL_NAME" "vLLM_text_bench" || {
    echo "ERROR: cannot create results directory" >&2
    exit 1
  }

  if [ "$auto_detected" -eq 1 ]; then
    echo "Auto-detected model: $MODEL_NAME"
  fi
  echo "Results dir: $RESULT_DIR"
  init_csv
  run_all_profiles

  echo
  echo "Results saved to: $RESULT_DIR"
  echo "  CSV: $RESULT_CSV"
  echo "  Log: $LOG_FILE"
  column -t -s, "$RESULT_CSV" 2>/dev/null || cat "$RESULT_CSV"
}

main "$@"