#!/bin/bash
# ==============================================================================
# docker_image_archive.sh  —  Docker image export / import / verify helper (v1)
# Supports: any host with docker CLI (Linux/macOS), md5sum, and optional gzip
#
# Key design goals (v1):
#   1. One script, three orthogonal subcommands — export / import / verify —
#      so image shipping and integrity checking live in the same tool and the
#      md5 file format stays consistent between producer and consumer.
#   2. Export ALWAYS emits a sidecar <archive>.md5 next to the archive, written
#      from inside the archive's directory so the recorded filename is a bare
#      basename — verifiable from any cwd, no absolute paths baked in.
#   3. Import can OPTIONALLY verify before loading (--verify / --md5), so a
#      corrupted transfer is rejected BEFORE it touches the local image store.
#      --md5 implies --verify; default md5 path is <archive>.md5.
#   4. Output path is derived from the image name when -o is omitted, with
#      ":" and "/" sanitized to "_" (e.g. registry:5000/app:1.0 -> .tar), so
#      a bare `export -i foo:bar` always produces a predictable filename.
#   5. Compression is a single flag (-c/--compress); docker load reads both
#      .tar and .tar.gz directly, so consumers need no extra unzip step.
#   6. Strict shell mode (set -euo pipefail) plus per-command dependency
#      checks: export needs docker+md5sum (+gzip if -c), import needs docker,
#      verify needs md5sum only — no over-requiring tools that aren't used.
#   7. Fail-fast validation: empty archives, missing md5 files, malformed md5
#      contents, and unknown images are all rejected with a clear message.
#
# It is NON-DESTRUCTIVE: export only reads the local image store, import only
# adds images via `docker load`, verify only reads files. Nothing is deleted or
# overwritten unless the output archive path is explicitly reused.
#
# Usage:
#   chmod +x docker_image_archive.sh
#   ./docker-image-tool.sh export --image nginx:latest
#   ./docker-image-tool.sh export -i myapp:1.0 -c -o /tmp/myapp_1.0.tar.gz
#   ./docker-image-tool.sh verify --archive /tmp/nginx_latest.tar
#   ./docker-image-tool.sh import --archive /tmp/nginx_latest.tar --verify
#   ./docker-image-tool.sh import -a /tmp/myapp_1.0.tar.gz \
#                                   --md5 /tmp/myapp_1.0.tar.gz.md5
#   ./docker-image-tool.sh --help
#
# Typical transfer flow:
#   # on source host
#   ./docker-image-tool.sh export -i myapp:1.0 -c
#   # copy myapp_1.0.tar.gz and myapp_1.0.tar.gz.md5 to target host
#   # on target host
#   ./docker-image-tool.sh import -a myapp_1.0.tar.gz --verify
# ==============================================================================

set -euo pipefail

SCRIPT_NAME="$(basename "$0")"

IMAGE=""
OUTPUT=""
COMPRESS=false
ARCHIVE=""
MD5_FILE=""
DO_VERIFY=false

die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "$1 command not found."
}

usage() {
  cat <<EOF
Usage: ${SCRIPT_NAME} <command> [OPTIONS]

Commands:
  export    Export a Docker image to an archive and generate an MD5 file
  import    Import a Docker image archive on the target host
  verify    Verify an archive against its MD5 checksum file
  help      Show this help message

Export options:
  -i, --image IMAGE[:TAG]   Docker image to export (required)
  -o, --output FILE         Output archive path
                            Default: <sanitized-image-name>.tar or .tar.gz
  -c, --compress            Compress the archive with gzip (.tar.gz)

Import options:
  -a, --archive FILE        Archive file to import (required)
      --verify              Verify MD5 before importing
      --md5 FILE            MD5 file to use; implies --verify
                            Default: <archive>.md5

Verify options:
  -a, --archive FILE        Archive file to verify (required)
      --md5 FILE            MD5 file to use
                            Default: <archive>.md5

Examples:
  ${SCRIPT_NAME} export --image nginx:latest
  ${SCRIPT_NAME} export --image myapp:1.0 --compress --output /tmp/myapp_1.0.tar.gz
  ${SCRIPT_NAME} verify --archive /tmp/nginx_latest.tar
  ${SCRIPT_NAME} import --archive /tmp/nginx_latest.tar --verify
  ${SCRIPT_NAME} import --archive /tmp/myapp_1.0.tar.gz --md5 /tmp/myapp_1.0.tar.gz.md5
  ${SCRIPT_NAME} --help

Notes:
  - Export requires Docker, md5sum, and gzip when --compress is used.
  - Import requires Docker.
  - Verify requires md5sum only.
  - The default MD5 file is written next to the archive as <archive>.md5.
  - docker load can import both .tar and .tar.gz archives directly.
EOF
}

parse_export_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -i|--image)
        [[ $# -ge 2 ]] || die "Option $1 requires an argument."
        IMAGE="$2"
        shift 2
        ;;
      --image=*)
        IMAGE="${1#*=}"
        shift
        ;;
      -o|--output)
        [[ $# -ge 2 ]] || die "Option $1 requires an argument."
        OUTPUT="$2"
        shift 2
        ;;
      --output=*)
        OUTPUT="${1#*=}"
        shift
        ;;
      -c|--compress)
        COMPRESS=true
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "Unknown export option: $1"
        ;;
    esac
  done

  [[ -n "$IMAGE" ]] || die "Missing required option: --image"
}

parse_import_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -a|--archive)
        [[ $# -ge 2 ]] || die "Option $1 requires an argument."
        ARCHIVE="$2"
        shift 2
        ;;
      --archive=*)
        ARCHIVE="${1#*=}"
        shift
        ;;
      --verify)
        DO_VERIFY=true
        shift
        ;;
      --md5)
        [[ $# -ge 2 ]] || die "Option $1 requires an argument."
        MD5_FILE="$2"
        DO_VERIFY=true
        shift 2
        ;;
      --md5=*)
        MD5_FILE="${1#*=}"
        DO_VERIFY=true
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "Unknown import option: $1"
        ;;
    esac
  done

  [[ -n "$ARCHIVE" ]] || die "Missing required option: --archive"
}

parse_verify_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -a|--archive)
        [[ $# -ge 2 ]] || die "Option $1 requires an argument."
        ARCHIVE="$2"
        shift 2
        ;;
      --archive=*)
        ARCHIVE="${1#*=}"
        shift
        ;;
      --md5)
        [[ $# -ge 2 ]] || die "Option $1 requires an argument."
        MD5_FILE="$2"
        shift 2
        ;;
      --md5=*)
        MD5_FILE="${1#*=}"
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "Unknown verify option: $1"
        ;;
    esac
  done

  [[ -n "$ARCHIVE" ]] || die "Missing required option: --archive"
}

validate_export_env() {
  require_cmd docker
  require_cmd md5sum

  if [[ "$COMPRESS" == true ]]; then
    require_cmd gzip
  fi

  docker image inspect "$IMAGE" >/dev/null 2>&1 \
    || die "Docker image not found locally: $IMAGE"
}

validate_import_env() {
  require_cmd docker
  [[ -f "$ARCHIVE" ]] || die "Archive not found: $ARCHIVE"
  [[ -s "$ARCHIVE" ]] || die "Archive is empty: $ARCHIVE"
}

validate_verify_env() {
  require_cmd md5sum
  [[ -f "$ARCHIVE" ]] || die "Archive not found: $ARCHIVE"
  [[ -s "$ARCHIVE" ]] || die "Archive is empty: $ARCHIVE"
}

resolve_output_path() {
  if [[ -z "$OUTPUT" ]]; then
    local safe_name
    safe_name="${IMAGE//:/_}"
    safe_name="${safe_name//\//_}"

    if [[ "$COMPRESS" == true ]]; then
      OUTPUT="${safe_name}.tar.gz"
    else
      OUTPUT="${safe_name}.tar"
    fi
  fi

  mkdir -p "$(dirname "$OUTPUT")"
}

export_image() {
  printf 'Exporting image: %s\n' "$IMAGE"
  printf 'Output archive: %s\n' "$OUTPUT"

  if [[ "$COMPRESS" == true ]]; then
    docker save "$IMAGE" | gzip > "$OUTPUT"
  else
    docker save -o "$OUTPUT" "$IMAGE"
  fi

  [[ -s "$OUTPUT" ]] || die "Export failed: output archive is empty."
  printf 'Image exported successfully.\n'
}

generate_md5() {
  local out_dir
  local out_base

  out_dir="$(dirname "$OUTPUT")"
  out_base="$(basename "$OUTPUT")"

  (
    cd "$out_dir"
    md5sum "$out_base" > "${out_base}.md5"
  )

  printf 'MD5 checksum file: %s\n' "${OUTPUT}.md5"
}

verify_archive() {
  local archive="$1"
  local md5_file="${2:-}"
  local expected
  local actual

  [[ -f "$archive" ]] || die "Archive not found: $archive"
  [[ -s "$archive" ]] || die "Archive is empty: $archive"

  if [[ -z "$md5_file" ]]; then
    md5_file="${archive}.md5"
  fi

  [[ -f "$md5_file" ]] || die "MD5 file not found: $md5_file"

  expected="$(awk 'NF {print $1; exit}' "$md5_file")"
  [[ -n "$expected" ]] || die "Invalid MD5 file: $md5_file"

  actual="$(md5sum "$archive" | awk '{print $1}')"

  if [[ "$expected" != "$actual" ]]; then
    die "MD5 verification failed for $archive (expected $expected, got $actual)"
  fi

  printf 'MD5 verification passed: %s\n' "$archive"
}

import_image() {
  printf 'Importing archive: %s\n' "$ARCHIVE"
  docker load -i "$ARCHIVE"
  printf 'Image imported successfully.\n'
}

main() {
  local action="${1:-}"

  [[ -n "$action" ]] || {
    usage >&2
    exit 1
  }

  shift || true

  case "$action" in
    export)
      parse_export_args "$@"
      validate_export_env
      resolve_output_path
      export_image
      generate_md5
      ;;
    import)
      parse_import_args "$@"
      validate_import_env

      if [[ "$DO_VERIFY" == true ]]; then
        verify_archive "$ARCHIVE" "$MD5_FILE"
      fi

      import_image
      ;;
    verify)
      parse_verify_args "$@"
      validate_verify_env
      verify_archive "$ARCHIVE" "$MD5_FILE"
      ;;
    help|-h|--help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      die "Unknown command: $action"
      ;;
  esac

  printf 'Done.\n'
}

main "$@"