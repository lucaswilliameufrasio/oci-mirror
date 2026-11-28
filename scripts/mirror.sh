#!/usr/bin/env bash
# Copy images from one registry to another. SPDX-License-Identifier: MIT
set -euo pipefail

usage() {
  cat <<'EOF'
uso: mirror.sh [--dry-run] [arquivo]

Cada linha do arquivo tem a origem e o destino, separados por espaço.
Linhas vazias e comentários (#) são ignoradas. Não use o prefixo docker://.

Variáveis:
  SOURCE_USERNAME SOURCE_PASSWORD   credencial da origem; vazias fazem pull anônimo
  DEST_USERNAME DEST_PASSWORD       credencial do destino
  MIRROR_DRY_RUN=1                  igual a --dry-run
  PRESERVE_DIGESTS=0                aceita um digest diferente no destino
  MIRROR_TLS_VERIFY=false           aceita registry sem TLS válido
EOF
}

DRY=0
FILE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY=1
      shift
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

if [[ "${MIRROR_DRY_RUN:-0}" == "1" ]]; then
  DRY=1
fi

if [[ -z "$FILE" ]]; then
  FILE="images.txt"
fi

if [[ ! -f "$FILE" ]]; then
  echo "arquivo ausente: ${FILE}" >&2
  exit 1
fi

valid_ref() {
  local ref="$1"
  if [[ "$ref" == *"/./"* || "$ref" == *"/../"* || "$ref" == */. || "$ref" == */.. ]]; then
    return 1
  fi
  [[ "$ref" =~ ^[a-z0-9][a-z0-9._-]*([:][0-9]+)?(/[a-z0-9._-]+)+(@sha256:[a-f0-9]{64}|:[A-Za-z0-9_][A-Za-z0-9_.-]{0,127})$ ]]
}

forbidden_dest() {
  local dest="$1"
  local host="${dest%%/*}"
  if [[ "$dest" == *YOUR_ORG* || "$dest" == *CHANGEME* ]]; then
    return 0
  fi
  if [[ "$host" == "example.com" || "$host" == "example.org" || "$host" == *.example.com || "$host" == *.example.org ]]; then
    return 0
  fi
  return 1
}

registry_host() {
  printf '%s\n' "${1%%/*}"
}

trim() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

scrub() {
  local content="$1"
  local secret
  for secret in "${SOURCE_PASSWORD:-}" "${DEST_PASSWORD:-}"; do
    if [[ ${#secret} -ge 8 ]]; then
      content="${content//${secret}/***}"
    fi
  done
  printf '%s\n' "$content"
}

declare -a SOURCES=()
declare -a DESTS=()
declare -A HOST_USER=()
declare -A HOST_PASS=()

note_cred() {
  local host="$1"
  local user="$2"
  local pass="$3"
  if [[ -z "$user" ]]; then
    return 0
  fi
  if [[ -n "${HOST_USER[$host]:-}" ]]; then
    if [[ "${HOST_USER[$host]}" != "$user" || "${HOST_PASS[$host]}" != "$pass" ]]; then
      echo "credenciais diferentes para ${host}" >&2
      exit 1
    fi
    return 0
  fi
  HOST_USER["$host"]="$user"
  HOST_PASS["$host"]="$pass"
}

line_no=0
errors=0
while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
  line_no=$((line_no + 1))
  raw_line="${raw_line%$'\r'}"
  raw_line="${raw_line%%#*}"
  raw_line="$(trim "$raw_line")"
  if [[ -z "$raw_line" ]]; then
    continue
  fi

  read -r source dest extra <<<"$raw_line"
  if [[ -z "${source:-}" || -z "${dest:-}" ]]; then
    echo "linha ${line_no} inválida: faltou origem ou destino" >&2
    errors=$((errors + 1))
    continue
  fi
  if [[ -n "${extra:-}" ]]; then
    echo "linha ${line_no} inválida: campos a mais" >&2
    errors=$((errors + 1))
    continue
  fi
  if forbidden_dest "$dest"; then
    echo "recusando destino: ${dest} (troque o placeholder)" >&2
    errors=$((errors + 1))
    continue
  fi
  if ! valid_ref "$source" || ! valid_ref "$dest"; then
    echo "linha ${line_no} inválida: ${raw_line}" >&2
    errors=$((errors + 1))
    continue
  fi
  if [[ "$source" == "$dest" ]]; then
    echo "linha ${line_no} inválida: origem e destino iguais" >&2
    errors=$((errors + 1))
    continue
  fi

  note_cred "$(registry_host "$source")" "${SOURCE_USERNAME:-}" "${SOURCE_PASSWORD:-}"
  note_cred "$(registry_host "$dest")" "${DEST_USERNAME:-}" "${DEST_PASSWORD:-}"
  SOURCES+=("$source")
  DESTS+=("$dest")
done <"$FILE"

if [[ "$errors" -gt 0 ]]; then
  exit 1
fi

if [[ ${#SOURCES[@]} -eq 0 ]]; then
  echo "nada a espelhar: nenhuma imagem na lista"
  exit 0
fi

if [[ "$DRY" -eq 1 ]]; then
  index=0
  while [[ "$index" -lt ${#SOURCES[@]} ]]; do
    echo "plano: ${SOURCES[$index]} -> ${DESTS[$index]}"
    index=$((index + 1))
  done
  exit 0
fi

if ! command -v skopeo >/dev/null 2>&1; then
  echo "skopeo não está no PATH" >&2
  exit 1
fi

copy_help="$(skopeo copy --help 2>&1 || true)"
login_help="$(skopeo login --help 2>&1 || true)"
inspect_help="$(skopeo inspect --help 2>&1 || true)"

if [[ "$copy_help" != *"--all"* ]]; then
  echo "skopeo sem --all; instale um skopeo mais novo" >&2
  exit 1
fi
if [[ "$login_help" != *"--password-stdin"* ]]; then
  echo "skopeo sem login --password-stdin; instale um skopeo mais novo" >&2
  exit 1
fi

USE_PRESERVE=0
if [[ "${PRESERVE_DIGESTS:-1}" != "0" && "$copy_help" == *"--preserve-digests"* ]]; then
  USE_PRESERVE=1
fi
USE_RETRY=0
if [[ "$copy_help" == *"--retry-times"* ]]; then
  USE_RETRY=1
fi
USE_NO_TAGS=0
if [[ "$inspect_help" == *"--no-tags"* ]]; then
  USE_NO_TAGS=1
fi

TLS_VERIFY=1
case "${MIRROR_TLS_VERIFY:-true}" in
  false|0|no|FALSE|False)
    TLS_VERIFY=0
    ;;
esac

AUTH_FILE="$(mktemp)"
chmod 600 "$AUTH_FILE"
trap 'rm -f "$AUTH_FILE"' EXIT INT TERM

declare -A LOGGED=()

login_host() {
  local host="$1"
  local user="${HOST_USER[$host]}"
  local pass="${HOST_PASS[$host]}"
  local err_file
  local login_args

  if [[ -z "$pass" ]]; then
    echo "senha vazia para ${host}" >&2
    exit 1
  fi

  err_file="$(mktemp)"
  login_args=(login --authfile "$AUTH_FILE" --username "$user" --password-stdin)
  if [[ "$TLS_VERIFY" -eq 0 ]]; then
    login_args+=(--tls-verify=false)
  fi

  if ! printf '%s\n' "$pass" | skopeo "${login_args[@]}" "$host" >/dev/null 2>"$err_file"; then
    scrub "$(cat "$err_file")" >&2
    rm -f "$err_file"
    echo "falha ao autenticar em ${host}" >&2
    exit 1
  fi
  rm -f "$err_file"
  LOGGED["$host"]=1
}

declare -A SEEN_DEST_HOST=()
index=0
while [[ "$index" -lt ${#DESTS[@]} ]]; do
  host="$(registry_host "${DESTS[$index]}")"
  if [[ -z "${SEEN_DEST_HOST[$host]:-}" ]]; then
    SEEN_DEST_HOST["$host"]=1
    if [[ -n "${HOST_USER[$host]:-}" ]]; then
      login_host "$host"
    fi
  fi
  index=$((index + 1))
done

ensure_source_login() {
  local host
  host="$(registry_host "$1")"
  if [[ -n "${LOGGED[$host]:-}" ]]; then
    return 0
  fi
  if [[ -z "${HOST_USER[$host]:-}" ]]; then
    LOGGED["$host"]=anonymous
    return 0
  fi
  login_host "$host"
}

inspect_digest() {
  local ref="$1"
  local err_file digest
  local inspect_args

  err_file="$(mktemp)"
  inspect_args=(inspect --authfile "$AUTH_FILE" --format '{{.Digest}}')
  if [[ "$USE_NO_TAGS" -eq 1 ]]; then
    inspect_args+=(--no-tags)
  fi
  if [[ "$TLS_VERIFY" -eq 0 ]]; then
    inspect_args+=(--tls-verify=false)
  fi

  if ! digest="$(skopeo "${inspect_args[@]}" "docker://${ref}" 2>"$err_file")"; then
    if grep -Eiq 'manifest unknown|MANIFEST_UNKNOWN|name unknown|NAME_UNKNOWN' "$err_file"; then
      rm -f "$err_file"
      return 2
    fi
    scrub "$(cat "$err_file")" >&2
    rm -f "$err_file"
    return 1
  fi
  rm -f "$err_file"
  digest="$(printf '%s' "$digest" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
  printf '%s\n' "$digest"
}

copy_image() {
  local source="$1"
  local dest="$2"
  local err_file
  local copy_args

  err_file="$(mktemp)"
  copy_args=(copy --all --authfile "$AUTH_FILE")
  if [[ "$USE_PRESERVE" -eq 1 ]]; then
    copy_args+=(--preserve-digests)
  fi
  if [[ "$USE_RETRY" -eq 1 ]]; then
    copy_args+=(--retry-times 3)
  fi
  if [[ "$TLS_VERIFY" -eq 0 ]]; then
    copy_args+=(--src-tls-verify=false --dest-tls-verify=false)
  fi

  if ! skopeo "${copy_args[@]}" "docker://${source}" "docker://${dest}" >/dev/null 2>"$err_file"; then
    scrub "$(cat "$err_file")" >&2
    rm -f "$err_file"
    return 1
  fi
  rm -f "$err_file"
}

# COPY_STATUS: 0 copiou, 1 falhou, 2 pulou.
# A função retorna 0 sempre. Com set -e, um return 2 encerraria o processo.
copy_one() {
  local source="$1"
  local dest="$2"
  local pinned="" dest_digest="" source_digest="" status
  COPY_STATUS=1

  if [[ "$source" =~ @sha256:([a-f0-9]{64})$ ]]; then
    pinned="sha256:${BASH_REMATCH[1]}"
  fi

  set +e
  dest_digest="$(inspect_digest "$dest")"
  status=$?
  set -e

  if [[ "$status" -eq 1 ]]; then
    echo "falhou: ${source} -> ${dest}" >&2
    COPY_STATUS=1
    return 0
  fi

  # A tag fixada por digest que já está no destino não gera pull na origem.
  if [[ "$status" -eq 0 && -n "$pinned" && "$dest_digest" == "$pinned" ]]; then
    echo "pulado: ${source} -> ${dest} (destino já tem ${pinned}, sem consultar a origem)"
    COPY_STATUS=2
    return 0
  fi

  if [[ "$status" -eq 0 && -z "$pinned" ]]; then
    ensure_source_login "$source"
    set +e
    source_digest="$(inspect_digest "$source")"
    status=$?
    set -e
    if [[ "$status" -ne 0 ]]; then
      echo "falhou: ${source} -> ${dest}" >&2
      COPY_STATUS=1
      return 0
    fi
    if [[ "$source_digest" == "$dest_digest" ]]; then
      echo "pulado: ${source} -> ${dest} (mesmo digest ${dest_digest}; a origem foi consultada)"
      COPY_STATUS=2
      return 0
    fi
  fi

  ensure_source_login "$source"
  if copy_image "$source" "$dest"; then
    echo "copiado: ${source} -> ${dest}"
    COPY_STATUS=0
    return 0
  fi
  echo "falhou: ${source} -> ${dest}" >&2
  COPY_STATUS=1
  return 0
}

copied=0
skipped=0
failed=0
index=0
while [[ "$index" -lt ${#SOURCES[@]} ]]; do
  COPY_STATUS=1
  copy_one "${SOURCES[$index]}" "${DESTS[$index]}"
  case "$COPY_STATUS" in
    0) copied=$((copied + 1)) ;;
    2) skipped=$((skipped + 1)) ;;
    *) failed=$((failed + 1)) ;;
  esac
  index=$((index + 1))
done

total=$((copied + skipped + failed))
if [[ "$failed" -gt 0 ]]; then
  echo "falhou: ${failed} de ${total}" >&2
  exit 1
fi

echo "pronto: ${copied} copiadas, ${skipped} puladas"
