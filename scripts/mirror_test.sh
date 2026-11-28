#!/usr/bin/env bash
# Exercises mirror.sh with a fake skopeo. No network. SPDX-License-Identifier: MIT
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MIRROR="${ROOT}/scripts/mirror.sh"
DIGEST_A="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
DIGEST_B="sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
PINNED_A="docker.io/library/alpine@${DIGEST_A}"
DEST_A="ghcr.io/acme/mirror/alpine:3.21"
TAGGED="docker.io/library/alpine:3.21"
fails=0

assert_eq() {
  local got="$1"
  local want="$2"
  if [[ "$got" != "$want" ]]; then
    echo "obteve [${got}]" >&2
    echo "queria [${want}]" >&2
    return 1
  fi
}

assert_status() {
  local got="$1"
  local want="$2"
  if [[ "$got" -ne "$want" ]]; then
    echo "exit ${got}, queria ${want}" >&2
    return 1
  fi
}

run_mirror() {
  local work="$1"
  shift
  local bin="${work}/bin"
  local log="${work}/skopeo.log"
  local output status
  mkdir -p "$bin"
  : >"$log"
  cat >"${bin}/skopeo" <<'EOF'
#!/usr/bin/env bash
set -eu
log="${FAKE_SKOPEO_LOG:?}"
printf '%s\n' "$*" >>"$log"
if [[ "$*" == *"--help"* ]]; then
  case "$1" in
    copy)
      echo "--all --preserve-digests --retry-times --authfile --src-tls-verify --dest-tls-verify"
      ;;
    login)
      echo "--password-stdin --username --authfile --tls-verify"
      ;;
    inspect)
      echo "--no-tags --format --authfile --tls-verify"
      ;;
  esac
  exit 0
fi
if [[ "$1" == "login" ]]; then
  secret="$(cat)"
  if [[ "${FAKE_LOGIN_LEAK:-}" == "1" ]]; then
    printf '%s\n' "$secret" >&2
    exit 1
  fi
  exit 0
fi
ref="${!#}"
ref="${ref#docker://}"
if [[ "$1" == "inspect" ]]; then
  if [[ "$ref" == denied.example/* ]]; then
    echo "unauthorized: authentication required" >&2
    exit 1
  fi
  if [[ -f "${FAKE_DIGESTS_FILE:-}" ]]; then
    while read -r known digest; do
      if [[ "$known" == "$ref" ]]; then
        printf '%s\n' "$digest"
        exit 0
      fi
    done <"${FAKE_DIGESTS_FILE}"
  fi
  echo "manifest unknown" >&2
  exit 1
fi
if [[ "$1" == "copy" ]]; then
  if [[ "$ref" == *fail.example/* || "${FAKE_COPY_FAIL_REF:-}" == "$ref" ]]; then
    echo "toomanyrequests: retry later" >&2
    exit 1
  fi
  exit 0
fi
echo "comando inesperado: $*" >&2
exit 1
EOF
  chmod 700 "${bin}/skopeo"
  set +e
  output="$(FAKE_SKOPEO_LOG="$log" PATH="${bin}:${PATH}" "$@" 2>"${work}/err")"
  status=$?
  set -e
  RUN_OUTPUT="$output"
  RUN_ERR="$(cat "${work}/err")"
  RUN_STATUS="$status"
  RUN_LOG="$(cat "$log")"
}

check() {
  local name="$1"
  local status
  shift
  echo "== ${name}"
  set +e
  (set -e; "$@")
  status=$?
  set -e
  if [[ "$status" -eq 0 ]]; then
    echo "ok ${name}"
  else
    echo "FALHOU ${name}" >&2
    fails=$((fails + 1))
  fi
}

work_dir() {
  mktemp -d
}

case_dry_run() {
  local work
  work="$(work_dir)"
  printf '%s %s\n' "$PINNED_A" "$DEST_A" >"${work}/images.txt"
  run_mirror "$work" "$MIRROR" --dry-run "${work}/images.txt"
  assert_status "$RUN_STATUS" 0
  assert_eq "$RUN_OUTPUT" "plano: ${PINNED_A} -> ${DEST_A}"
  assert_eq "$RUN_LOG" ""
  rm -rf "$work"
}

case_placeholder() {
  local work
  work="$(work_dir)"
  printf '%s %s\n' "$TAGGED" "ghcr.io/YOUR_ORG/mirror/alpine:3.21" >"${work}/images.txt"
  run_mirror "$work" "$MIRROR" --dry-run "${work}/images.txt"
  assert_status "$RUN_STATUS" 1
  [[ "$RUN_ERR" == *"recusando destino: ghcr.io/YOUR_ORG/mirror/alpine:3.21"* ]]
  rm -rf "$work"
}

case_invalid_and_blank() {
  local work
  work="$(work_dir)"
  printf '\n# comentario\n\n' >"${work}/images.txt"
  run_mirror "$work" "$MIRROR" --dry-run "${work}/images.txt"
  assert_status "$RUN_STATUS" 0
  assert_eq "$RUN_OUTPUT" "nada a espelhar: nenhuma imagem na lista"

  printf '%s %s extra\n' "$TAGGED" "$DEST_A" >"${work}/images.txt"
  run_mirror "$work" "$MIRROR" --dry-run "${work}/images.txt"
  assert_status "$RUN_STATUS" 1
  [[ "$RUN_ERR" == *"campos a mais"* ]]
  rm -rf "$work"
}

case_skip_pinned() {
  local work
  work="$(work_dir)"
  printf '%s %s\n' "$DEST_A" "$DIGEST_A" >"${work}/digests"
  printf '%s %s\n' "$PINNED_A" "$DEST_A" >"${work}/images.txt"
  run_mirror "$work" \
    env FAKE_DIGESTS_FILE="${work}/digests" \
    SOURCE_USERNAME=hubuser \
    SOURCE_PASSWORD=super-secret-token \
    DEST_USERNAME=ghuser \
    DEST_PASSWORD=dest-secret-token \
    "$MIRROR" "${work}/images.txt"
  assert_status "$RUN_STATUS" 0
  [[ "$RUN_OUTPUT" == "pulado: ${PINNED_A} -> ${DEST_A} (destino já tem ${DIGEST_A}, sem consultar a origem)"*$'\n'"pronto: 0 copiadas, 1 puladas" ]]
  [[ "$RUN_LOG" != *"$PINNED_A"* ]]
  [[ "$RUN_LOG" != *"super-secret-token"* ]]
  [[ "$RUN_LOG" == *"login --authfile "*"--password-stdin ghcr.io"* ]]
  [[ "$RUN_LOG" != *"docker.io"* ]]
  rm -rf "$work"
}

case_copy_missing() {
  local work
  work="$(work_dir)"
  printf '%s %s\n' "$PINNED_A" "$DEST_A" >"${work}/images.txt"
  run_mirror "$work" \
    env SOURCE_USERNAME=hubuser SOURCE_PASSWORD=super-secret-token \
    DEST_USERNAME=ghuser DEST_PASSWORD=dest-secret-token \
    "$MIRROR" "${work}/images.txt"
  assert_status "$RUN_STATUS" 0
  [[ "$RUN_OUTPUT" == *"copiado: ${PINNED_A} -> ${DEST_A}"* ]]
  [[ "$RUN_OUTPUT" == *"pronto: 1 copiadas, 0 puladas"* ]]
  [[ "$RUN_LOG" == *"copy --all"* ]]
  [[ "$RUN_LOG" == *"--preserve-digests"* ]]
  [[ "$RUN_LOG" == *"--retry-times 3"* ]]
  [[ "$RUN_LOG" == *"docker://${PINNED_A}"* ]]
  [[ "$RUN_OUTPUT $RUN_ERR $RUN_LOG" != *"super-secret-token"* ]]
  [[ "$RUN_OUTPUT $RUN_ERR $RUN_LOG" != *"dest-secret-token"* ]]
  rm -rf "$work"
}

case_tag_same_digest() {
  local work
  work="$(work_dir)"
  printf '%s %s\n%s %s\n' "$TAGGED" "$DIGEST_A" "$DEST_A" "$DIGEST_A" >"${work}/digests"
  printf '%s %s\n' "$TAGGED" "$DEST_A" >"${work}/images.txt"
  run_mirror "$work" env FAKE_DIGESTS_FILE="${work}/digests" DEST_USERNAME=ghuser DEST_PASSWORD=dest-secret-token "$MIRROR" "${work}/images.txt"
  assert_status "$RUN_STATUS" 0
  [[ "$RUN_OUTPUT" == *"pulado: ${TAGGED} -> ${DEST_A} (mesmo digest ${DIGEST_A}; a origem foi consultada)"* ]]
  [[ "$RUN_LOG" == *"docker://${TAGGED}"* ]]
  [[ "$RUN_LOG" != *"copy --all"* ]]
  rm -rf "$work"
}

case_tag_changed() {
  local work
  work="$(work_dir)"
  printf '%s %s\n%s %s\n' "$TAGGED" "$DIGEST_B" "$DEST_A" "$DIGEST_A" >"${work}/digests"
  printf '%s %s\n' "$TAGGED" "$DEST_A" >"${work}/images.txt"
  run_mirror "$work" env FAKE_DIGESTS_FILE="${work}/digests" "$MIRROR" "${work}/images.txt"
  assert_status "$RUN_STATUS" 0
  [[ "$RUN_OUTPUT" == *"copiado: ${TAGGED} -> ${DEST_A}"* ]]
  [[ "$RUN_LOG" == *"copy --all"* ]]
  rm -rf "$work"
}

case_denied() {
  local work
  work="$(work_dir)"
  printf '%s %s\n' "$TAGGED" "denied.example/acme/alpine:3.21" >"${work}/images.txt"
  run_mirror "$work" env DEST_USERNAME=ghuser DEST_PASSWORD=dest-secret-token "$MIRROR" "${work}/images.txt"
  assert_status "$RUN_STATUS" 1
  [[ "$RUN_ERR" == *"falhou: ${TAGGED} -> denied.example/acme/alpine:3.21"* ]]
  [[ "$RUN_ERR" == *"falhou: 1 de 1"* ]]
  [[ "$RUN_LOG" != *"copy --all"* ]]
  rm -rf "$work"
}

case_continue_after_failure() {
  local work
  work="$(work_dir)"
  local second="ghcr.io/acme/mirror/busybox:1.36"
  printf '%s %s\n%s %s\n' "$TAGGED" "fail.example/acme/alpine:3.21" "docker.io/library/busybox:1.36" "$second" >"${work}/images.txt"
  run_mirror "$work" "$MIRROR" "${work}/images.txt"
  assert_status "$RUN_STATUS" 1
  [[ "$RUN_ERR" == *"falhou: ${TAGGED} -> fail.example/acme/alpine:3.21"* ]]
  [[ "$RUN_OUTPUT" == *"copiado: docker.io/library/busybox:1.36 -> ${second}"* ]]
  [[ "$RUN_ERR" == *"falhou: 1 de 2"* ]]
  rm -rf "$work"
}

case_no_preserve() {
  local work
  work="$(work_dir)"
  printf '%s %s\n' "$PINNED_A" "$DEST_A" >"${work}/images.txt"
  run_mirror "$work" env PRESERVE_DIGESTS=0 "$MIRROR" "${work}/images.txt"
  assert_status "$RUN_STATUS" 0
  [[ "$RUN_LOG" == *"copy --all"* ]]
  [[ "$RUN_LOG" != *"--preserve-digests"* ]]
  rm -rf "$work"
}

case_tls() {
  local work
  work="$(work_dir)"
  printf '%s %s\n' "$PINNED_A" "$DEST_A" >"${work}/images.txt"
  run_mirror "$work" env MIRROR_TLS_VERIFY=false DEST_USERNAME=ghuser DEST_PASSWORD=dest-secret-token "$MIRROR" "${work}/images.txt"
  assert_status "$RUN_STATUS" 0
  [[ "$RUN_LOG" == *"--tls-verify=false"* ]]
  [[ "$RUN_LOG" == *"--src-tls-verify=false"* ]]
  [[ "$RUN_LOG" == *"--dest-tls-verify=false"* ]]
  rm -rf "$work"
}

case_login_leak() {
  local work
  work="$(work_dir)"
  printf '%s %s\n' "$PINNED_A" "$DEST_A" >"${work}/images.txt"
  run_mirror "$work" env FAKE_LOGIN_LEAK=1 DEST_USERNAME=ghuser DEST_PASSWORD=dest-secret-token "$MIRROR" "${work}/images.txt"
  assert_status "$RUN_STATUS" 1
  [[ "$RUN_ERR" == *"falha ao autenticar em ghcr.io"* ]]
  [[ "$RUN_ERR" != *"dest-secret-token"* ]]
  [[ "$RUN_ERR" == *"***"* ]]
  rm -rf "$work"
}

case_missing_skopeo() {
  local work bin
  work="$(work_dir)"
  bin="${work}/bin"
  mkdir -p "$bin"
  # O runner do GitHub já traz skopeo em /usr/bin. O PATH deste caso
  # só enxerga o bash, para o script acusar a ausência de verdade.
  ln -s /usr/bin/bash "${bin}/bash"
  printf '%s %s\n' "$PINNED_A" "$DEST_A" >"${work}/images.txt"
  set +e
  output="$(PATH="${bin}" "$MIRROR" "${work}/images.txt" 2>&1)"
  status=$?
  set -e
  assert_status "$status" 1
  [[ "$output" == *"skopeo não está no PATH"* ]]
  rm -rf "$work"
}

case_missing_file() {
  set +e
  output="$("$MIRROR" "/tmp/oci-mirror-does-not-exist-$$" 2>&1)"
  status=$?
  set -e
  assert_status "$status" 1
  [[ "$output" == *"arquivo ausente:"* ]]
}

check "plano sem rede" case_dry_run
check "placeholder" case_placeholder
check "linhas vazias e campos a mais" case_invalid_and_blank
check "digest já no destino" case_skip_pinned
check "cópia quando falta no destino" case_copy_missing
check "tag igual" case_tag_same_digest
check "tag mudou" case_tag_changed
check "destino nega acesso" case_denied
check "segue depois de uma falha" case_continue_after_failure
check "sem preserve-digests" case_no_preserve
check "tls desligado" case_tls
check "senha não aparece no erro" case_login_leak
check "sem skopeo" case_missing_skopeo
check "arquivo ausente" case_missing_file

if [[ "$fails" -gt 0 ]]; then
  echo "falhou: ${fails} testes" >&2
  exit 1
fi

echo "pronto: testes"
