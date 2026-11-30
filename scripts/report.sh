#!/usr/bin/env bash
# Estimate destination storage and egress. Does not contact the source. SPDX-License-Identifier: MIT
set -euo pipefail

SCRIPT_DIR="${BASH_SOURCE[0]%/*}"
if [[ "$SCRIPT_DIR" == "${BASH_SOURCE[0]}" ]]; then
  SCRIPT_DIR="."
fi
# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"
SUM="${SCRIPT_DIR}/report_sum.py"

usage() {
  cat <<'EOF'
uso: report.sh [--dry-run] [--costs arquivo] [images.txt]

Mede as imagens de destino. Não consulta a origem, então não gasta pull do Docker Hub.
--dry-run só lista o que seria medido e não precisa de skopeo.

Sem --costs, a tarifa é zero: em 2026-11-30 o armazenamento e a transferência
de container no GHCR estão gratuitos. Para outro registry, copie costs.env.example
e passe --costs.

Variáveis:
  DEST_USERNAME DEST_PASSWORD   credencial do destino
  REPORT_DRY_RUN=1              igual a --dry-run
  MIRROR_TLS_VERIFY=false       aceita registry sem TLS válido
EOF
}

DRY=0
COSTS=""
FILE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY=1
      shift
      ;;
    --costs)
      if [[ $# -lt 2 ]]; then
        echo "opção sem valor: --costs" >&2
        exit 1
      fi
      COSTS="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      break
      ;;
    -*)
      echo "opção desconhecida: $1" >&2
      usage >&2
      exit 1
      ;;
    *)
      if [[ -n "$FILE" ]]; then
        echo "arquivo demais: $1" >&2
        exit 1
      fi
      FILE="$1"
      shift
      ;;
  esac
done

if [[ "${REPORT_DRY_RUN:-0}" == "1" ]]; then
  DRY=1
fi
if [[ -z "$FILE" ]]; then
  FILE="images.txt"
fi
if [[ ! -f "$FILE" ]]; then
  echo "arquivo ausente: ${FILE}" >&2
  exit 1
fi
if [[ -n "$COSTS" && ! -f "$COSTS" ]]; then
  echo "arquivo ausente: ${COSTS}" >&2
  exit 1
fi

parse_image_list "$FILE"
if [[ "$errors" -gt 0 ]]; then
  exit 1
fi
if [[ ${#DESTS[@]} -eq 0 ]]; then
  echo "nada a medir: nenhuma imagem na lista"
  exit 0
fi

if [[ "$DRY" -eq 1 ]]; then
  for dest in "${DESTS[@]}"; do
    echo "plano: medir ${dest}"
  done
  echo "pronto: ${#DESTS[@]} a medir"
  exit 0
fi

if ! command -v skopeo >/dev/null 2>&1; then
  echo "skopeo não está no PATH" >&2
  exit 1
fi
if ! command -v python3 >/dev/null 2>&1; then
  echo "python3 não está no PATH" >&2
  exit 1
fi

login_help="$(skopeo login --help 2>&1 || true)"
inspect_help="$(skopeo inspect --help 2>&1 || true)"
if [[ "$login_help" != *"--password-stdin"* ]]; then
  echo "skopeo sem login --password-stdin; instale um skopeo mais novo" >&2
  exit 1
fi
if [[ "$inspect_help" != *"--raw"* || "$inspect_help" != *"--authfile"* ]]; then
  echo "skopeo sem inspect --raw; instale um skopeo mais novo" >&2
  exit 1
fi

TLS_VERIFY=1
case "${MIRROR_TLS_VERIFY:-true}" in
  false|0|no|FALSE|False)
    TLS_VERIFY=0
    ;;
esac

prepare_auth_file
WORK="$(mktemp -d)"
cleanup() {
  rm -f "$AUTH_FILE"
  rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

login_dest_hosts

fetch_raw() {
  local ref="$1"
  local out="$2"
  local err_file
  local -a args
  err_file="$(mktemp)"
  args=(inspect --raw --authfile "$AUTH_FILE")
  if [[ "$TLS_VERIFY" -eq 0 ]]; then
    args+=(--tls-verify=false)
  fi
  if ! skopeo "${args[@]}" "docker://${ref}" >"$out" 2>"$err_file"; then
    if grep -Eiq 'manifest unknown|MANIFEST_UNKNOWN|name unknown|NAME_UNKNOWN' "$err_file"; then
      echo "falhou: ${ref} (manifesto ausente)" >&2
    else
      scrub "$(cat "$err_file")" >&2
      echo "falhou: ${ref}" >&2
    fi
    rm -f "$err_file"
    return 1
  fi
  rm -f "$err_file"
  if [[ ! -s "$out" ]]; then
    echo "falhou: ${ref}" >&2
    return 1
  fi
}

fetch_children() {
  local ref="$1"
  local manifest="$2"
  local depth="$3"
  local children digest hex repo child_ref child_path
  if [[ "$depth" -gt 4 ]]; then
    echo "falhou: ${ref} (índice fundo demais)" >&2
    return 1
  fi
  if ! children="$(python3 "$SUM" children "$manifest")"; then
    echo "falhou: ${ref} (manifesto sem tamanho)" >&2
    return 1
  fi
  if [[ -z "$children" ]]; then
    return 0
  fi
  repo="$(repo_of "$ref")"
  while IFS= read -r digest; do
    if [[ -z "$digest" ]]; then
      continue
    fi
    hex="${digest#sha256:}"
    if [[ "$digest" != sha256:* || ! "$hex" =~ ^[a-f0-9]{64}$ ]]; then
      echo "falhou: ${ref} (digest inválido)" >&2
      return 1
    fi
    child_path="${WORK}/${hex}"
    if [[ -f "$child_path" ]]; then
      continue
    fi
    child_ref="${repo}@${digest}"
    if ! fetch_raw "$child_ref" "$child_path"; then
      return 1
    fi
    if ! fetch_children "$child_ref" "$child_path" $((depth + 1)); then
      return 1
    fi
  done <<<"$children"
}

LIST="${WORK}/images.tsv"
: >"$LIST"
failed=0
index=0
for dest in "${DESTS[@]}"; do
  top="${WORK}/top-${index}"
  index=$((index + 1))
  if ! fetch_raw "$dest" "$top"; then
    failed=$((failed + 1))
    continue
  fi
  if ! fetch_children "$dest" "$top" 0; then
    failed=$((failed + 1))
    continue
  fi
  printf '%s\t%s\n' "$dest" "$top" >>"$LIST"
done

total="${#DESTS[@]}"
if [[ "$failed" -gt 0 ]]; then
  echo "falhou: ${failed} de ${total}" >&2
  exit 1
fi

sum_args=(sum --dir "$WORK" --images "$LIST")
if [[ -n "$COSTS" ]]; then
  sum_args+=(--costs "$COSTS")
fi
if ! python3 "$SUM" "${sum_args[@]}"; then
  echo "falhou: relatório" >&2
  exit 1
fi
