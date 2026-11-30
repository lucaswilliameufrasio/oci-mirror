#!/usr/bin/env bash
# Funções compartilhadas pelos scripts deste repositório. SPDX-License-Identifier: MIT
# Não copie imagem daqui. Os outros scripts fazem source deste arquivo.

declare -a SOURCES=()
declare -a DESTS=()
declare -A HOST_USER=()
declare -A HOST_PASS=()
declare -A LOGGED=()

trim() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

valid_ref() {
  local ref="$1"
  if [[ "$ref" == *"/./"* || "$ref" == *"/../"* || "$ref" == */. || "$ref" == */.. ]]; then
    return 1
  fi
  [[ "$ref" =~ ^[a-z0-9][a-z0-9._-]*([:][0-9]+)?(/[a-z0-9._-]+)+(@sha256:[a-f0-9]{64}|:[A-Za-z0-9_][A-Za-z0-9_.-]{0,127})$ ]]
}

valid_tag() {
  [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]]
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

repo_of() {
  local ref="$1"
  if [[ "$ref" == *@sha256:* ]]; then
    printf '%s\n' "${ref%@sha256:*}"
    return 0
  fi
  printf '%s\n' "${ref%:*}"
}

tag_of() {
  local ref="$1"
  if [[ "$ref" == *@sha256:* ]]; then
    printf '\n'
    return 0
  fi
  printf '%s\n' "${ref##*:}"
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

parse_image_list() {
  local file="$1"
  local raw_line source dest extra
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
  done <"$file"
}

prepare_auth_file() {
  AUTH_FILE="$(mktemp)"
  chmod 600 "$AUTH_FILE"
}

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
  # mirror.sh lê LOGGED para não autenticar de novo na origem.
  # shellcheck disable=SC2034
  LOGGED["$host"]=1
}

login_dest_hosts() {
  local dest host
  declare -A visited=()
  for dest in "${DESTS[@]}"; do
    host="$(registry_host "$dest")"
    if [[ -n "${visited[$host]:-}" ]]; then
      continue
    fi
    visited["$host"]=1
    if [[ -n "${HOST_USER[$host]:-}" ]]; then
      login_host "$host"
    fi
  done
}
