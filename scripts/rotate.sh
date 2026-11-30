#!/usr/bin/env bash
# Drop old destination tags. The first --apply only records them. SPDX-License-Identifier: MIT
set -euo pipefail

SCRIPT_DIR="${BASH_SOURCE[0]%/*}"
if [[ "$SCRIPT_DIR" == "${BASH_SOURCE[0]}" ]]; then
  SCRIPT_DIR="."
fi
# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

usage() {
  cat <<'EOF'
uso: rotate.sh [--apply] [--policy arquivo] [--state arquivo] [images.txt]

Apaga tags antigas no destino. A tag que está na lista nunca é apagada.
Sem --apply, só mostra o plano: não apaga e não grava o estado.

A idade não é a data de build da imagem. É a primeira vez que este script
viu a tag, gravada no arquivo de estado. A primeira execução com --apply
só registra. Nada é apagado nessa passagem.

rotation.txt aceita:
  keep_last N        quantas tags extras, além da lista, ficam
  max_age_days N     dias desde o registro; só vale depois da primeira gravação
As duas juntas só apagam uma tag que falhe as duas regras.

Variáveis:
  DEST_USERNAME DEST_PASSWORD   credencial do destino
  ROTATE_APPLY=1                igual a --apply
  ROTATE_POLICY ROTATE_STATE    arquivos de política e de estado
  MIRROR_TLS_VERIFY=false       aceita registry sem TLS válido
EOF
}

APPLY=0
POLICY=""
STATE=""
FILE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply)
      APPLY=1
      shift
      ;;
    --policy)
      if [[ $# -lt 2 ]]; then
        echo "opção sem valor: --policy" >&2
        exit 1
      fi
      POLICY="$2"
      shift 2
      ;;
    --state)
      if [[ $# -lt 2 ]]; then
        echo "opção sem valor: --state" >&2
        exit 1
      fi
      STATE="$2"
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

if [[ "${ROTATE_APPLY:-0}" == "1" ]]; then
  APPLY=1
fi
if [[ -z "$POLICY" ]]; then
  POLICY="${ROTATE_POLICY:-rotation.txt}"
fi
if [[ -z "$STATE" ]]; then
  STATE="${ROTATE_STATE:-rotation-seen.txt}"
fi
if [[ -z "$FILE" ]]; then
  FILE="images.txt"
fi

if [[ ! -f "$FILE" ]]; then
  echo "arquivo ausente: ${FILE}" >&2
  exit 1
fi

parse_image_list "$FILE"
if [[ "$errors" -gt 0 ]]; then
  exit 1
fi
if [[ ${#SOURCES[@]} -eq 0 ]]; then
  echo "nada a rotacionar: nenhuma imagem na lista"
  exit 0
fi

KEEP_LAST=""
MAX_AGE=""
load_policy() {
  local file="$1"
  local line key value extra
  if [[ ! -f "$file" ]]; then
    echo "arquivo ausente: ${file}" >&2
    exit 1
  fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    line="${line%%#*}"
    line="$(trim "$line")"
    if [[ -z "$line" ]]; then
      continue
    fi
    read -r key value extra <<<"$line"
    if [[ -z "${value:-}" || -n "${extra:-}" ]]; then
      echo "política inválida: ${line}" >&2
      exit 1
    fi
    case "$key" in
      keep_last)
        if [[ -n "$KEEP_LAST" || ! "$value" =~ ^[0-9]+$ ]]; then
          echo "política inválida: keep_last" >&2
          exit 1
        fi
        KEEP_LAST="$value"
        ;;
      max_age_days)
        if [[ -n "$MAX_AGE" || ! "$value" =~ ^[0-9]+$ || "$value" -lt 1 ]]; then
          echo "política inválida: max_age_days" >&2
          exit 1
        fi
        MAX_AGE="$value"
        ;;
      *)
        echo "política inválida: ${key}" >&2
        exit 1
        ;;
    esac
  done <"$file"
  if [[ -z "$KEEP_LAST" && -z "$MAX_AGE" ]]; then
    echo "política vazia: defina keep_last ou max_age_days" >&2
    exit 1
  fi
}

load_policy "$POLICY"

if ! command -v skopeo >/dev/null 2>&1; then
  echo "skopeo não está no PATH" >&2
  exit 1
fi
if ! command -v python3 >/dev/null 2>&1; then
  echo "python3 não está no PATH" >&2
  exit 1
fi

login_help="$(skopeo login --help 2>&1 || true)"
list_help="$(skopeo list-tags --help 2>&1 || true)"
delete_help="$(skopeo delete --help 2>&1 || true)"
if [[ "$login_help" != *"--password-stdin"* ]]; then
  echo "skopeo sem login --password-stdin; instale um skopeo mais novo" >&2
  exit 1
fi
if [[ "$list_help" != *"--authfile"* || "$delete_help" != *"--authfile"* ]]; then
  echo "skopeo sem --authfile; instale um skopeo mais novo" >&2
  exit 1
fi

USE_RETRY=0
if [[ "$delete_help" == *"--retry-times"* ]]; then
  USE_RETRY=1
fi

TLS_VERIFY=1
case "${MIRROR_TLS_VERIFY:-true}" in
  false|0|no|FALSE|False)
    TLS_VERIFY=0
    ;;
esac

if [[ -n "${ROTATE_NOW:-}" ]]; then
  NOW="$ROTATE_NOW"
else
  NOW="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
fi
if ! date -u -d "$NOW" +%s >/dev/null 2>&1; then
  echo "data inválida: ${NOW}" >&2
  exit 1
fi

declare -A SEEN=()
load_state() {
  local line ts ref extra
  if [[ ! -f "$STATE" ]]; then
    return 0
  fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    line="${line%%#*}"
    line="$(trim "$line")"
    if [[ -z "$line" ]]; then
      continue
    fi
    read -r ts ref extra <<<"$line"
    if [[ -z "${ref:-}" || -n "${extra:-}" ]]; then
      echo "estado inválido: ${STATE}" >&2
      exit 1
    fi
    if [[ ! "$ts" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
      echo "estado inválido: ${STATE}" >&2
      exit 1
    fi
    if ! valid_ref "$ref"; then
      echo "estado inválido: ${STATE}" >&2
      exit 1
    fi
    if ! date -u -d "$ts" +%s >/dev/null 2>&1; then
      echo "estado inválido: ${STATE}" >&2
      exit 1
    fi
    SEEN["$ref"]="$ts"
  done <"$STATE"
}

load_state

declare -A PROTECTED=()
declare -A REPO_SEEN=()
declare -a REPOS=()
index=0
while [[ "$index" -lt ${#DESTS[@]} ]]; do
  dest="${DESTS[$index]}"
  repo="$(repo_of "$dest")"
  tag="$(tag_of "$dest")"
  if [[ -z "${REPO_SEEN[$repo]:-}" ]]; then
    REPO_SEEN["$repo"]=1
    REPOS+=("$repo")
  fi
  if [[ -n "$tag" ]]; then
    PROTECTED["${repo}:${tag}"]=1
  fi
  index=$((index + 1))
done

prepare_auth_file
STATE_TMP=""
cleanup() {
  rm -f "$AUTH_FILE"
  if [[ -n "$STATE_TMP" ]]; then
    rm -f "$STATE_TMP"
  fi
}
trap cleanup EXIT INT TERM

login_dest_hosts

declare -A NEXT=()
for key in "${!SEEN[@]}"; do
  NEXT["$key"]="${SEEN[$key]}"
done

TO_DELETE=0
TO_KEEP=0
FAILED=0
TOTAL=0
ATTEMPTED=0

age_days_of() {
  local seen_at="$1"
  local now_s seen_s
  now_s="$(date -u -d "$NOW" +%s)"
  seen_s="$(date -u -d "$seen_at" +%s)"
  if [[ "$seen_s" -gt "$now_s" ]]; then
    printf '0\n'
    return 0
  fi
  printf '%s\n' $(( (now_s - seen_s) / 86400 ))
}

list_tags() {
  local repo="$1"
  local err_file tags_json
  local -a args
  err_file="$(mktemp)"
  args=(list-tags --authfile "$AUTH_FILE")
  if [[ "$TLS_VERIFY" -eq 0 ]]; then
    args+=(--tls-verify=false)
  fi
  if ! tags_json="$(skopeo "${args[@]}" "docker://${repo}" 2>"$err_file")"; then
    scrub "$(cat "$err_file")" >&2
    rm -f "$err_file"
    return 1
  fi
  rm -f "$err_file"
  if ! TAGS_TEXT="$(python3 -c 'import json,sys
data=json.load(sys.stdin)
tags=data.get("Tags") or []
if not isinstance(tags, list):
    raise SystemExit(1)
for tag in tags:
    if not isinstance(tag, str):
        raise SystemExit(1)
    print(tag)
' <<<"$tags_json")"; then
    return 1
  fi
  printf '%s' "$TAGS_TEXT"
}

delete_tag() {
  local ref="$1"
  local err_file
  local -a args
  err_file="$(mktemp)"
  args=(delete --authfile "$AUTH_FILE")
  if [[ "$USE_RETRY" -eq 1 ]]; then
    args+=(--retry-times 3)
  fi
  if [[ "$TLS_VERIFY" -eq 0 ]]; then
    args+=(--tls-verify=false)
  fi
  if ! skopeo "${args[@]}" "docker://${ref}" >/dev/null 2>"$err_file"; then
    scrub "$(cat "$err_file")" >&2
    rm -f "$err_file"
    return 1
  fi
  rm -f "$err_file"
}

write_state() {
  local key state_dir
  state_dir="${STATE%/*}"
  if [[ "$state_dir" == "$STATE" ]]; then
    state_dir="."
  fi
  STATE_TMP="$(mktemp "${state_dir}/rotation-seen.XXXXXX")"
  for key in "${!NEXT[@]}"; do
    printf '%s %s\n' "${NEXT[$key]}" "$key"
  done | sort -k2 >"$STATE_TMP"
  mv "$STATE_TMP" "$STATE"
  STATE_TMP=""
}

process_repo() {
  local repo="$1"
  local tags_text tag ref ts rank age is_new reason status
  local found=0
  local named=0
  local key
  local -a remote_tags=()
  local -a ordered=()
  local -a ranked=()
  declare -A rank_of=()

  for key in "${!PROTECTED[@]}"; do
    if [[ "$(repo_of "$key")" == "$repo" ]]; then
      named=1
      break
    fi
  done
  if [[ "$named" -eq 0 ]]; then
    echo "pulado: ${repo} (a lista não nomeia uma tag para proteger)"
    return 0
  fi

  if ! tags_text="$(list_tags "$repo")"; then
    echo "falhou: listar ${repo}" >&2
    FAILED=$((FAILED + 1))
    TOTAL=$((TOTAL + 1))
    return 0
  fi
  if [[ -n "$tags_text" ]]; then
    mapfile -t remote_tags < <(printf '%s\n' "$tags_text" | sort -u)
  fi

  for tag in "${remote_tags[@]}"; do
    if [[ -n "${PROTECTED[${repo}:${tag}]:-}" ]]; then
      found=1
      break
    fi
  done
  if [[ "$found" -eq 0 ]]; then
    echo "pulado: ${repo} (nenhuma tag da lista está no destino)"
    return 0
  fi

  for key in "${!NEXT[@]}"; do
    if [[ "$(repo_of "$key")" == "$repo" ]]; then
      unset "NEXT[$key]"
    fi
  done

  local rank_file
  rank_file="$(mktemp)"
  for tag in "${remote_tags[@]}"; do
    if ! valid_tag "$tag"; then
      continue
    fi
    if [[ -n "${PROTECTED[${repo}:${tag}]:-}" ]]; then
      continue
    fi
    ref="${repo}:${tag}"
    if [[ -n "${SEEN[$ref]:-}" ]]; then
      ts="${SEEN[$ref]}"
    else
      ts="$NOW"
    fi
    printf '%s\t%s\n' "$ts" "$tag" >>"$rank_file"
  done
  if [[ -s "$rank_file" ]]; then
    mapfile -t ranked < <(sort -t $'\t' -k1,1r -k2,2r "$rank_file")
  fi
  rm -f "$rank_file"
  rank=0
  for line in "${ranked[@]+"${ranked[@]}"}"; do
    tag="${line#*$'\t'}"
    rank_of["$tag"]="$rank"
    rank=$((rank + 1))
  done

  if [[ ${#remote_tags[@]} -gt 0 ]]; then
    mapfile -t ordered < <(printf '%s\n' "${remote_tags[@]}" | sort)
  fi

  for tag in "${ordered[@]+"${ordered[@]}"}"; do
    ref="${repo}:${tag}"
    TOTAL=$((TOTAL + 1))
    if ! valid_tag "$tag"; then
      if [[ "$APPLY" -eq 1 ]]; then
        echo "mantida: ${ref} (nome fora do padrão)"
      else
        echo "plano: manter ${ref} (nome fora do padrão)"
      fi
      TO_KEEP=$((TO_KEEP + 1))
      continue
    fi

    is_new=0
    ts="$NOW"
    if [[ -n "${SEEN[$ref]:-}" ]]; then
      ts="${SEEN[$ref]}"
    else
      is_new=1
    fi
    rank=-1
    if [[ -n "${rank_of[$tag]:-}" ]]; then
      rank="${rank_of[$tag]}"
    fi
    age=0
    if [[ "$is_new" -eq 0 ]]; then
      age="$(age_days_of "$ts")"
    fi

    local outside_votes=0
    local votes=0
    if [[ -z "${PROTECTED[$ref]:-}" && "$is_new" -eq 0 ]]; then
      if [[ -n "$KEEP_LAST" ]]; then
        votes=$((votes + 1))
        if [[ "$rank" -ge "$KEEP_LAST" ]]; then
          outside_votes=$((outside_votes + 1))
        fi
      fi
      if [[ -n "$MAX_AGE" ]]; then
        votes=$((votes + 1))
        if [[ "$age" -gt "$MAX_AGE" ]]; then
          outside_votes=$((outside_votes + 1))
        fi
      fi
    fi

    if [[ "$votes" -gt 0 && "$outside_votes" -eq "$votes" ]]; then
      ATTEMPTED=$((ATTEMPTED + 1))
      if [[ "$APPLY" -eq 1 ]]; then
        set +e
        delete_tag "$ref"
        status=$?
        set -e
        if [[ "$status" -eq 0 ]]; then
          echo "apagada: ${ref}"
          TO_DELETE=$((TO_DELETE + 1))
        else
          echo "falhou: apagar ${ref}" >&2
          FAILED=$((FAILED + 1))
          NEXT["$ref"]="$ts"
        fi
      else
        echo "plano: apagar ${ref}"
        TO_DELETE=$((TO_DELETE + 1))
      fi
      continue
    fi

    if [[ -n "${PROTECTED[$ref]:-}" ]]; then
      reason="está na lista"
    elif [[ "$is_new" -eq 1 ]]; then
      reason="primeira vez"
    elif [[ -n "$KEEP_LAST" && "$rank" -ge 0 && "$rank" -lt "$KEEP_LAST" ]]; then
      reason="entre as ${KEEP_LAST} mais novas"
    elif [[ -n "$MAX_AGE" && "$age" -le "$MAX_AGE" ]]; then
      reason="dentro de ${MAX_AGE} dias"
    else
      reason="dentro da política"
    fi

    if [[ "$APPLY" -eq 1 && "$is_new" -eq 1 && -z "${PROTECTED[$ref]:-}" ]]; then
      echo "registrada: ${ref} (primeira vez)"
    elif [[ "$APPLY" -eq 1 ]]; then
      echo "mantida: ${ref} (${reason})"
    else
      echo "plano: manter ${ref} (${reason})"
    fi
    TO_KEEP=$((TO_KEEP + 1))
    NEXT["$ref"]="$ts"
  done
}

for repo in "${REPOS[@]}"; do
  process_repo "$repo"
done

if [[ "$ATTEMPTED" -gt 0 ]]; then
  echo "aviso: apagar a tag não libera disco até o garbage collector do registry"
fi

if [[ "$APPLY" -eq 1 ]]; then
  write_state
fi

if [[ "$FAILED" -gt 0 ]]; then
  echo "falhou: ${FAILED} de ${TOTAL}" >&2
  exit 1
fi

if [[ "$APPLY" -eq 1 ]]; then
  echo "pronto: ${TO_DELETE} apagadas, ${TO_KEEP} mantidas"
else
  echo "pronto: ${TO_DELETE} a apagar, ${TO_KEEP} a manter"
fi
