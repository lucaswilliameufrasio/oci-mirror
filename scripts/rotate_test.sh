#!/usr/bin/env bash
# Exercises rotate.sh with a fake skopeo. No network. SPDX-License-Identifier: MIT
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ROTATE="${ROOT}/scripts/rotate.sh"
NOW="2026-11-30T00:00:00Z"
REPO="ghcr.io/acme/mirror/alpine"
TAGGED="docker.io/library/alpine:3.21"
DEST="ghcr.io/acme/mirror/alpine:3.21"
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

work_dir() {
  mktemp -d
}

write_tags() {
  local dir="$1"
  local repo="$2"
  local json="$3"
  mkdir -p "${dir}/$(dirname "$repo")"
  printf '%s\n' "$json" >"${dir}/${repo}"
}

run_rotate() {
  local work="$1"
  shift
  local bin="${work}/bin"
  local log="${work}/skopeo.log"
  mkdir -p "$bin"
  : >"$log"
  cat >"${bin}/skopeo" <<'EOF'
#!/usr/bin/env bash
set -eu
log="${FAKE_SKOPEO_LOG:?}"
printf '%s\n' "$*" >>"$log"
if [[ "$*" == *"--help"* ]]; then
  case "$1" in
    login)
      echo "--password-stdin --username --authfile --tls-verify"
      ;;
    list-tags)
      echo "--authfile --tls-verify"
      ;;
    delete)
      echo "--authfile --tls-verify --retry-times"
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
if [[ "$1" == "list-tags" ]]; then
  if [[ "${FAKE_LIST_LEAK:-}" == "1" ]]; then
    printf '%s\n' "${DEST_PASSWORD:-}" >&2
    exit 1
  fi
  if [[ ! -f "${FAKE_TAGS_DIR:?}/${ref}" ]]; then
    echo "manifest unknown" >&2
    exit 1
  fi
  cat "${FAKE_TAGS_DIR}/${ref}"
  exit 0
fi
if [[ "$1" == "delete" ]]; then
  if [[ "$ref" == *:fail ]]; then
    echo "denied" >&2
    exit 1
  fi
  printf '%s\n' "$ref" >>"${FAKE_TAGS_DIR}/deleted"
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

case_plan() {
  local work
  work="$(work_dir)"
  write_tags "$work" "$REPO" '{"Tags":["3.21","1.0","2.0"]}'
  printf '%s %s\n' "$TAGGED" "$DEST" >"${work}/images.txt"
  printf 'keep_last 1\n' >"${work}/policy.txt"
  cat >"${work}/seen.txt" <<EOF
2026-01-01T00:00:00Z ${REPO}:1.0
2026-11-20T00:00:00Z ${REPO}:2.0
2026-06-01T00:00:00Z ${REPO}:3.21
EOF
  cp "${work}/seen.txt" "${work}/seen.before"
  run_rotate "$work" \
    env FAKE_TAGS_DIR="$work" ROTATE_NOW="$NOW" \
    "$ROTATE" --policy "${work}/policy.txt" --state "${work}/seen.txt" "${work}/images.txt"
  assert_status "$RUN_STATUS" 0
  assert_eq "$RUN_OUTPUT" "plano: apagar ${REPO}:1.0
plano: manter ${REPO}:2.0 (entre as 1 mais novas)
plano: manter ${REPO}:3.21 (está na lista)
aviso: apagar a tag não libera disco até o garbage collector do registry
pronto: 1 a apagar, 2 a manter"
  [[ "$RUN_LOG" != *"delete --authfile"* ]]
  [[ "$RUN_LOG" != *"docker.io"* ]]
  cmp "${work}/seen.before" "${work}/seen.txt"
  rm -rf "$work"
}

case_apply() {
  local work
  work="$(work_dir)"
  write_tags "$work" "$REPO" '{"Tags":["3.21","1.0","2.0"]}'
  printf '%s %s\n' "$TAGGED" "$DEST" >"${work}/images.txt"
  printf 'keep_last 1\n' >"${work}/policy.txt"
  cat >"${work}/seen.txt" <<EOF
2026-01-01T00:00:00Z ${REPO}:1.0
2026-11-20T00:00:00Z ${REPO}:2.0
2026-06-01T00:00:00Z ${REPO}:3.21
EOF
  run_rotate "$work" \
    env FAKE_TAGS_DIR="$work" ROTATE_NOW="$NOW" \
    DEST_USERNAME=ghuser DEST_PASSWORD=dest-secret-token \
    "$ROTATE" --apply --policy "${work}/policy.txt" --state "${work}/seen.txt" "${work}/images.txt"
  assert_status "$RUN_STATUS" 0
  [[ "$RUN_OUTPUT" == *"apagada: ${REPO}:1.0"* ]]
  [[ "$RUN_OUTPUT" == *"mantida: ${REPO}:2.0 (entre as 1 mais novas)"* ]]
  [[ "$RUN_OUTPUT" == *"mantida: ${REPO}:3.21 (está na lista)"* ]]
  [[ "$RUN_OUTPUT" == *"pronto: 1 apagadas, 2 mantidas"* ]]
  [[ "$RUN_LOG" == *"delete --authfile"* ]]
  [[ "$RUN_LOG" == *"--retry-times 3"* ]]
  [[ "$RUN_LOG" == *"docker://${REPO}:1.0"* ]]
  [[ "$RUN_LOG" != *"docker://${REPO}:3.21"* || "$RUN_LOG" != *"delete --authfile"* ]]
  [[ "$RUN_OUTPUT $RUN_ERR $RUN_LOG" != *"dest-secret-token"* ]]
  [[ "$(cat "${work}/deleted")" == "${REPO}:1.0" ]]
  [[ "$(cat "${work}/seen.txt")" != *":1.0"* ]]
  [[ "$(cat "${work}/seen.txt")" == *"${REPO}:3.21"* ]]
  [[ "$(cat "${work}/seen.txt")" == *"${REPO}:2.0"* ]]
  rm -rf "$work"
}

case_first_then_plan() {
  local work
  work="$(work_dir)"
  write_tags "$work" "$REPO" '{"Tags":["3.21","old"]}'
  printf '%s %s\n' "$TAGGED" "$DEST" >"${work}/images.txt"
  printf 'keep_last 0\n' >"${work}/policy.txt"
  run_rotate "$work" \
    env FAKE_TAGS_DIR="$work" ROTATE_NOW="$NOW" \
    "$ROTATE" --apply --policy "${work}/policy.txt" --state "${work}/seen.txt" "${work}/images.txt"
  assert_status "$RUN_STATUS" 0
  assert_eq "$RUN_OUTPUT" "mantida: ${REPO}:3.21 (está na lista)
registrada: ${REPO}:old (primeira vez)
pronto: 0 apagadas, 2 mantidas"
  [[ "$RUN_LOG" != *"delete --authfile"* ]]
  cp "${work}/seen.txt" "${work}/seen.before"
  run_rotate "$work" \
    env FAKE_TAGS_DIR="$work" ROTATE_NOW="$NOW" \
    "$ROTATE" --policy "${work}/policy.txt" --state "${work}/seen.txt" "${work}/images.txt"
  assert_status "$RUN_STATUS" 0
  [[ "$RUN_OUTPUT" == *"plano: apagar ${REPO}:old"* ]]
  [[ "$RUN_OUTPUT" == *"plano: manter ${REPO}:3.21 (está na lista)"* ]]
  [[ "$RUN_OUTPUT" == *"pronto: 1 a apagar, 1 a manter"* ]]
  cmp "${work}/seen.before" "${work}/seen.txt"
  rm -rf "$work"
}

case_both_rules() {
  local work
  work="$(work_dir)"
  write_tags "$work" "$REPO" '{"Tags":["3.21","2.0","mid","1.0"]}'
  printf '%s %s\n' "$TAGGED" "$DEST" >"${work}/images.txt"
  printf 'keep_last 1\nmax_age_days 30\n' >"${work}/policy.txt"
  cat >"${work}/seen.txt" <<EOF
2026-01-01T00:00:00Z ${REPO}:1.0
2026-11-01T00:00:00Z ${REPO}:mid
2026-11-20T00:00:00Z ${REPO}:2.0
2026-06-01T00:00:00Z ${REPO}:3.21
EOF
  run_rotate "$work" \
    env FAKE_TAGS_DIR="$work" ROTATE_NOW="$NOW" \
    "$ROTATE" --policy "${work}/policy.txt" --state "${work}/seen.txt" "${work}/images.txt"
  assert_status "$RUN_STATUS" 0
  [[ "$RUN_OUTPUT" == *"plano: apagar ${REPO}:1.0"* ]]
  [[ "$RUN_OUTPUT" == *"plano: manter ${REPO}:mid (dentro de 30 dias)"* ]]
  [[ "$RUN_OUTPUT" == *"plano: manter ${REPO}:2.0 (entre as 1 mais novas)"* ]]
  [[ "$RUN_OUTPUT" != *"plano: apagar ${REPO}:mid"* ]]
  [[ "$RUN_OUTPUT" != *"plano: apagar ${REPO}:2.0"* ]]
  rm -rf "$work"
}

case_age_edge() {
  local work
  work="$(work_dir)"
  write_tags "$work" "$REPO" '{"Tags":["3.21","edge","older"]}'
  printf '%s %s\n' "$TAGGED" "$DEST" >"${work}/images.txt"
  printf 'max_age_days 30\n' >"${work}/policy.txt"
  cat >"${work}/seen.txt" <<EOF
2026-10-31T00:00:00Z ${REPO}:edge
2026-10-30T00:00:00Z ${REPO}:older
EOF
  run_rotate "$work" \
    env FAKE_TAGS_DIR="$work" ROTATE_NOW="$NOW" \
    "$ROTATE" --policy "${work}/policy.txt" --state "${work}/seen.txt" "${work}/images.txt"
  assert_status "$RUN_STATUS" 0
  [[ "$RUN_OUTPUT" == *"plano: manter ${REPO}:edge (dentro de 30 dias)"* ]]
  [[ "$RUN_OUTPUT" == *"plano: apagar ${REPO}:older"* ]]
  rm -rf "$work"
}

case_protected_old() {
  local work
  work="$(work_dir)"
  write_tags "$work" "$REPO" '{"Tags":["3.21","old"]}'
  printf '%s %s\n' "$TAGGED" "$DEST" >"${work}/images.txt"
  printf 'keep_last 0\nmax_age_days 1\n' >"${work}/policy.txt"
  cat >"${work}/seen.txt" <<EOF
2020-01-01T00:00:00Z ${REPO}:3.21
2020-01-01T00:00:00Z ${REPO}:old
EOF
  run_rotate "$work" \
    env FAKE_TAGS_DIR="$work" ROTATE_NOW="$NOW" \
    "$ROTATE" --apply --policy "${work}/policy.txt" --state "${work}/seen.txt" "${work}/images.txt"
  assert_status "$RUN_STATUS" 0
  [[ "$RUN_OUTPUT" == *"apagada: ${REPO}:old"* ]]
  [[ "$RUN_OUTPUT" == *"mantida: ${REPO}:3.21 (está na lista)"* ]]
  [[ "$(cat "${work}/deleted")" == "${REPO}:old" ]]
  rm -rf "$work"
}

case_tag_missing() {
  local work
  work="$(work_dir)"
  write_tags "$work" "$REPO" '{"Tags":["other"]}'
  printf '%s %s\n' "$TAGGED" "$DEST" >"${work}/images.txt"
  printf 'keep_last 0\n' >"${work}/policy.txt"
  run_rotate "$work" \
    env FAKE_TAGS_DIR="$work" ROTATE_NOW="$NOW" \
    "$ROTATE" --apply --policy "${work}/policy.txt" --state "${work}/seen.txt" "${work}/images.txt"
  assert_status "$RUN_STATUS" 0
  assert_eq "$RUN_OUTPUT" "pulado: ${REPO} (nenhuma tag da lista está no destino)
pronto: 0 apagadas, 0 mantidas"
  [[ ! -f "${work}/deleted" ]]
  rm -rf "$work"
}

case_digest_only() {
  local work digest
  work="$(work_dir)"
  digest="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  write_tags "$work" "$REPO" '{"Tags":["3.21","old"]}'
  printf '%s %s\n' "docker.io/library/alpine@${digest}" "${REPO}@${digest}" >"${work}/images.txt"
  printf 'keep_last 0\n' >"${work}/policy.txt"
  run_rotate "$work" \
    env FAKE_TAGS_DIR="$work" ROTATE_NOW="$NOW" \
    "$ROTATE" --apply --policy "${work}/policy.txt" --state "${work}/seen.txt" "${work}/images.txt"
  assert_status "$RUN_STATUS" 0
  assert_eq "$RUN_OUTPUT" "pulado: ${REPO} (a lista não nomeia uma tag para proteger)
pronto: 0 apagadas, 0 mantidas"
  [[ "$RUN_LOG" != *"list-tags --authfile"* ]]
  [[ ! -f "${work}/deleted" ]]
  rm -rf "$work"
}

case_odd_name() {
  local work
  work="$(work_dir)"
  write_tags "$work" "$REPO" '{"Tags":["3.21",".hidden"]}'
  printf '%s %s\n' "$TAGGED" "$DEST" >"${work}/images.txt"
  printf 'keep_last 0\n' >"${work}/policy.txt"
  printf '2020-01-01T00:00:00Z %s\n' "${REPO}:3.21" >"${work}/seen.txt"
  run_rotate "$work" \
    env FAKE_TAGS_DIR="$work" ROTATE_NOW="$NOW" \
    "$ROTATE" --policy "${work}/policy.txt" --state "${work}/seen.txt" "${work}/images.txt"
  assert_status "$RUN_STATUS" 0
  [[ "$RUN_OUTPUT" == *"plano: manter ${REPO}:.hidden (nome fora do padrão)"* ]]
  [[ "$RUN_OUTPUT" != *"plano: apagar ${REPO}:.hidden"* ]]
  rm -rf "$work"
}

case_delete_continues() {
  local work
  work="$(work_dir)"
  write_tags "$work" "$REPO" '{"Tags":["3.21","fail","gone"]}'
  printf '%s %s\n' "$TAGGED" "$DEST" >"${work}/images.txt"
  printf 'keep_last 0\n' >"${work}/policy.txt"
  cat >"${work}/seen.txt" <<EOF
2020-01-01T00:00:00Z ${REPO}:fail
2020-01-01T00:00:00Z ${REPO}:gone
2020-01-01T00:00:00Z ${REPO}:3.21
EOF
  run_rotate "$work" \
    env FAKE_TAGS_DIR="$work" ROTATE_NOW="$NOW" \
    "$ROTATE" --apply --policy "${work}/policy.txt" --state "${work}/seen.txt" "${work}/images.txt"
  assert_status "$RUN_STATUS" 1
  [[ "$RUN_ERR" == *"falhou: apagar ${REPO}:fail"* ]]
  [[ "$RUN_OUTPUT" == *"apagada: ${REPO}:gone"* ]]
  [[ "$RUN_OUTPUT" == *"mantida: ${REPO}:3.21 (está na lista)"* ]]
  [[ "$RUN_ERR" == *"falhou: 1 de 3"* ]]
  [[ "$(cat "${work}/seen.txt")" == *"${REPO}:fail"* ]]
  [[ "$(cat "${work}/seen.txt")" != *"${REPO}:gone"* ]]
  rm -rf "$work"
}

case_placeholder() {
  local work
  work="$(work_dir)"
  printf '%s %s\n' "$TAGGED" "ghcr.io/YOUR_ORG/mirror/alpine:3.21" >"${work}/images.txt"
  run_rotate "$work" env FAKE_TAGS_DIR="$work" "$ROTATE" --apply "${work}/images.txt"
  assert_status "$RUN_STATUS" 1
  [[ "$RUN_ERR" == *"recusando destino: ghcr.io/YOUR_ORG/mirror/alpine:3.21"* ]]
  [[ "$RUN_LOG" == "" ]]
  rm -rf "$work"
}

case_bad_policy() {
  local work
  work="$(work_dir)"
  printf '%s %s\n' "$TAGGED" "$DEST" >"${work}/images.txt"
  printf '# vazio\n' >"${work}/policy.txt"
  run_rotate "$work" "$ROTATE" --policy "${work}/policy.txt" "${work}/images.txt"
  assert_status "$RUN_STATUS" 1
  [[ "$RUN_ERR" == *"política vazia: defina keep_last ou max_age_days"* ]]
  printf 'keep_last abc\n' >"${work}/policy.txt"
  run_rotate "$work" "$ROTATE" --policy "${work}/policy.txt" "${work}/images.txt"
  assert_status "$RUN_STATUS" 1
  [[ "$RUN_ERR" == *"política inválida: keep_last"* ]]
  rm -rf "$work"
}

case_leak() {
  local work
  work="$(work_dir)"
  write_tags "$work" "$REPO" '{"Tags":["3.21"]}'
  printf '%s %s\n' "$TAGGED" "$DEST" >"${work}/images.txt"
  printf 'keep_last 1\n' >"${work}/policy.txt"
  run_rotate "$work" \
    env FAKE_TAGS_DIR="$work" FAKE_LIST_LEAK=1 ROTATE_NOW="$NOW" \
    DEST_USERNAME=ghuser DEST_PASSWORD=dest-secret-token \
    "$ROTATE" --policy "${work}/policy.txt" --state "${work}/seen.txt" "${work}/images.txt"
  assert_status "$RUN_STATUS" 1
  [[ "$RUN_ERR" == *"falhou: listar ${REPO}"* ]]
  [[ "$RUN_ERR" == *"***"* ]]
  [[ "$RUN_ERR" != *"dest-secret-token"* ]]
  [[ "$RUN_LOG" != *"dest-secret-token"* ]]
  rm -rf "$work"
}

case_tls() {
  local work
  work="$(work_dir)"
  write_tags "$work" "$REPO" '{"Tags":["3.21"]}'
  printf '%s %s\n' "$TAGGED" "$DEST" >"${work}/images.txt"
  printf 'keep_last 1\n' >"${work}/policy.txt"
  run_rotate "$work" \
    env FAKE_TAGS_DIR="$work" ROTATE_NOW="$NOW" MIRROR_TLS_VERIFY=false \
    DEST_USERNAME=ghuser DEST_PASSWORD=dest-secret-token \
    "$ROTATE" --policy "${work}/policy.txt" --state "${work}/seen.txt" "${work}/images.txt"
  assert_status "$RUN_STATUS" 0
  [[ "$RUN_LOG" == *"--tls-verify=false"* ]]
  rm -rf "$work"
}

case_missing_skopeo() {
  local work bin
  work="$(work_dir)"
  bin="${work}/bin"
  mkdir -p "$bin"
  ln -s /usr/bin/bash "${bin}/bash"
  printf '%s %s\n' "$TAGGED" "$DEST" >"${work}/images.txt"
  printf 'keep_last 1\n' >"${work}/policy.txt"
  set +e
  output="$(PATH="${bin}" "$ROTATE" --policy "${work}/policy.txt" "${work}/images.txt" 2>&1)"
  status=$?
  set -e
  assert_status "$status" 1
  [[ "$output" == *"skopeo não está no PATH"* ]]
  rm -rf "$work"
}

case_missing_file() {
  local work output status
  work="$(work_dir)"
  set +e
  output="$("$ROTATE" "${work}/nope.txt" 2>&1)"
  status=$?
  set -e
  assert_status "$status" 1
  [[ "$output" == *"arquivo ausente:"* ]]
  rm -rf "$work"
}

check "plano não apaga" case_plan
check "apply apaga a tag velha" case_apply
check "primeira passagem só registra" case_first_then_plan
check "as duas regras juntas" case_both_rules
check "idade no limite" case_age_edge
check "tag da lista fica" case_protected_old
check "tag da lista ausente" case_tag_missing
check "destino por digest" case_digest_only
check "nome fora do padrão" case_odd_name
check "segue depois de uma falha" case_delete_continues
check "placeholder" case_placeholder
check "política inválida" case_bad_policy
check "senha não aparece no erro" case_leak
check "tls desligado" case_tls
check "sem skopeo" case_missing_skopeo
check "arquivo ausente" case_missing_file

if [[ "$fails" -gt 0 ]]; then
  echo "falhou: ${fails} testes" >&2
  exit 1
fi

echo "pronto: testes"
