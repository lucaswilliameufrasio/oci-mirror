#!/usr/bin/env bash
# Exercises report.sh with a fake skopeo. No network. SPDX-License-Identifier: MIT
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPORT="${ROOT}/scripts/report.sh"
TAGGED="docker.io/library/alpine:3.21"
ALPINE="ghcr.io/acme/mirror/alpine:3.21"
BUSYBOX="ghcr.io/acme/mirror/busybox:1.36"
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

repeat_hex() {
  local char="$1"
  printf '%s' "$char" | awk '{ for (i = 0; i < 64; i++) printf "%s", $0 }'
}

write_manifest() {
  local dir="$1"
  local ref="$2"
  local body="$3"
  mkdir -p "$(dirname "${dir}/${ref}")"
  printf '%s\n' "$body" >"${dir}/${ref}"
}

run_report() {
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
    inspect)
      echo "--raw --no-tags --format --authfile --tls-verify"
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
if [[ "$1" == "inspect" && "$*" == *"--raw"* ]]; then
  if [[ "${FAKE_INSPECT_LEAK:-}" == "1" ]]; then
    printf '%s\n' "${DEST_PASSWORD:-}" >&2
    exit 1
  fi
  if [[ ! -f "${FAKE_MANIFESTS_DIR:?}/${ref}" ]]; then
    echo "manifest unknown" >&2
    exit 1
  fi
  cat "${FAKE_MANIFESTS_DIR}/${ref}"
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

image_manifest() {
  local config_hex="$1"
  local config_size="$2"
  local layer_lines="$3"
  printf '%s\n' "{
  \"schemaVersion\": 2,
  \"mediaType\": \"application/vnd.oci.image.manifest.v1+json\",
  \"config\": {\"mediaType\": \"application/vnd.oci.image.config.v1+json\", \"digest\": \"sha256:${config_hex}\", \"size\": ${config_size}},
  \"layers\": [${layer_lines}]
}"
}

layer_json() {
  local hex="$1"
  local size="$2"
  printf '{"mediaType": "application/vnd.oci.image.layer.v1.tar+gzip", "digest": "sha256:%s", "size": %s}' "$hex" "$size"
}

case_dedup() {
  local work l1 l2 l3 ca cb cc amd arm attest
  work="$(work_dir)"
  l1="$(repeat_hex 1)"
  l2="$(repeat_hex 2)"
  l3="$(repeat_hex 3)"
  ca="$(repeat_hex a)"
  cb="$(repeat_hex b)"
  cc="$(repeat_hex c)"
  amd="$(repeat_hex d)"
  arm="$(repeat_hex e)"
  attest="$(repeat_hex f)"
  write_manifest "$work" "$ALPINE" "{
  \"schemaVersion\": 2,
  \"mediaType\": \"application/vnd.oci.image.index.v1+json\",
  \"manifests\": [
    {\"mediaType\": \"application/vnd.oci.image.manifest.v1+json\", \"digest\": \"sha256:${amd}\", \"size\": 500, \"platform\": {\"os\": \"linux\", \"architecture\": \"amd64\"}},
    {\"mediaType\": \"application/vnd.oci.image.manifest.v1+json\", \"digest\": \"sha256:${arm}\", \"size\": 500, \"platform\": {\"os\": \"linux\", \"architecture\": \"arm64\"}},
    {\"mediaType\": \"application/vnd.in-toto+json\", \"digest\": \"sha256:${attest}\", \"size\": 10, \"platform\": {\"os\": \"unknown\", \"architecture\": \"unknown\"}}
  ]
}"
  write_manifest "$work" "ghcr.io/acme/mirror/alpine@sha256:${amd}" \
    "$(image_manifest "$ca" 100 "$(layer_json "$l1" 1000), $(layer_json "$l2" 500)")"
  write_manifest "$work" "ghcr.io/acme/mirror/alpine@sha256:${arm}" \
    "$(image_manifest "$cb" 80 "$(layer_json "$l1" 1000), $(layer_json "$l3" 700)")"
  write_manifest "$work" "ghcr.io/acme/mirror/alpine@sha256:${attest}" '{"payload":"not-an-image"}'
  write_manifest "$work" "$BUSYBOX" \
    "$(image_manifest "$cc" 50 "$(layer_json "$l1" 1000)")"
  printf '%s %s\n%s %s\n' \
    "$TAGGED" "$ALPINE" \
    "docker.io/library/busybox:1.36" "$BUSYBOX" >"${work}/images.txt"
  run_report "$work" \
    env FAKE_MANIFESTS_DIR="$work" DEST_USERNAME=ghuser DEST_PASSWORD=dest-secret-token \
    "$REPORT" "${work}/images.txt"
  assert_status "$RUN_STATUS" 0
  [[ "$RUN_OUTPUT" == *"imagem: ${ALPINE} bytes=2380 plataformas=linux/amd64,linux/arm64"* ]]
  [[ "$RUN_OUTPUT" == *"imagem: ${BUSYBOX} bytes=1050 plataformas=desconhecida"* ]]
  [[ "$RUN_OUTPUT" == *"blobs únicos: 6, 2430 bytes"* ]]
  [[ "$RUN_OUTPUT" == *"custo armazenamento/mês: US$ 0.00"* ]]
  [[ "$RUN_OUTPUT" == *"egresso/mês: 0 bytes, US$ 0.00 (0 pulls por imagem)"* ]]
  [[ "$RUN_OUTPUT" == *"preços consultados em 2026-11-30"* ]]
  [[ "$RUN_OUTPUT" == *"ghcr: armazenamento e transferência de container gratuitos; muda com aviso de 1 mês"* ]]
  [[ "$RUN_OUTPUT" == *"comparação: Docker Team anual US$ 15 por usuário/mês (assento, não é o armazenamento)"* ]]
  [[ "$RUN_OUTPUT" == *"aviso: apagar uma tag não reduz este número até o garbage collector do registry"* ]]
  [[ "$RUN_OUTPUT" == *"pronto: relatório"* ]]
  [[ "$RUN_LOG" != *"docker.io"* ]]
  [[ "$RUN_LOG" == *"inspect --raw"* ]]
  [[ "$RUN_LOG" == *"docker://${ALPINE}"* ]]
  [[ "$RUN_OUTPUT $RUN_ERR $RUN_LOG" != *"dest-secret-token"* ]]
  rm -rf "$work"
}

case_costs() {
  local work layer config
  work="$(work_dir)"
  layer="$(repeat_hex 1)"
  config="$(repeat_hex a)"
  write_manifest "$work" "$ALPINE" \
    "$(image_manifest "$config" 0 "$(layer_json "$layer" 1000000000)")"
  printf '%s %s\n' "$TAGGED" "$ALPINE" >"${work}/images.txt"
  cat >"${work}/costs.env" <<'EOF'
STORAGE_USD_PER_GB_MONTH=0.10
EGRESS_USD_PER_GB=0.25
PULLS_PER_MONTH=4
DOCKER_TEAM_ANNUAL_USD_PER_USER_MONTH=15
EOF
  run_report "$work" \
    env FAKE_MANIFESTS_DIR="$work" \
    "$REPORT" --costs "${work}/costs.env" "${work}/images.txt"
  assert_status "$RUN_STATUS" 0
  [[ "$RUN_OUTPUT" == *"imagem: ${ALPINE} bytes=1000000000 plataformas=desconhecida"* ]]
  [[ "$RUN_OUTPUT" == *"custo armazenamento/mês: US$ 0.10"* ]]
  [[ "$RUN_OUTPUT" == *"egresso/mês: 4000000000 bytes, US$ 1.00 (4 pulls por imagem)"* ]]
  [[ "$RUN_OUTPUT" == *"tarifas: STORAGE_USD_PER_GB_MONTH=0.10 EGRESS_USD_PER_GB=0.25"* ]]
  [[ "$RUN_OUTPUT" == *"a tarifa acima é a do arquivo"* ]]
  rm -rf "$work"
}

case_dry_run() {
  local work
  work="$(work_dir)"
  printf '%s %s\n' "$TAGGED" "$ALPINE" >"${work}/images.txt"
  run_report "$work" "$REPORT" --dry-run "${work}/images.txt"
  assert_status "$RUN_STATUS" 0
  assert_eq "$RUN_OUTPUT" "plano: medir ${ALPINE}
pronto: 1 a medir"
  assert_eq "$RUN_LOG" ""
  rm -rf "$work"
}

case_missing_manifest() {
  local work
  work="$(work_dir)"
  printf '%s %s\n' "$TAGGED" "$ALPINE" >"${work}/images.txt"
  run_report "$work" env FAKE_MANIFESTS_DIR="$work" "$REPORT" "${work}/images.txt"
  assert_status "$RUN_STATUS" 1
  [[ "$RUN_ERR" == *"falhou: ${ALPINE} (manifesto ausente)"* ]]
  [[ "$RUN_ERR" == *"falhou: 1 de 1"* ]]
  [[ "$RUN_OUTPUT" != *"pronto: relatório"* ]]
  rm -rf "$work"
}

case_placeholder() {
  local work
  work="$(work_dir)"
  printf '%s %s\n' "$TAGGED" "ghcr.io/YOUR_ORG/mirror/alpine:3.21" >"${work}/images.txt"
  run_report "$work" "$REPORT" --dry-run "${work}/images.txt"
  assert_status "$RUN_STATUS" 1
  [[ "$RUN_ERR" == *"recusando destino: ghcr.io/YOUR_ORG/mirror/alpine:3.21"* ]]
  rm -rf "$work"
}

case_bad_costs() {
  local work config layer
  work="$(work_dir)"
  layer="$(repeat_hex 1)"
  config="$(repeat_hex a)"
  write_manifest "$work" "$ALPINE" \
    "$(image_manifest "$config" 1 "$(layer_json "$layer" 1)")"
  printf '%s %s\n' "$TAGGED" "$ALPINE" >"${work}/images.txt"
  printf 'DEST_PASSWORD=dest-secret-token\n' >"${work}/costs.env"
  run_report "$work" \
    env FAKE_MANIFESTS_DIR="$work" \
    "$REPORT" --costs "${work}/costs.env" "${work}/images.txt"
  assert_status "$RUN_STATUS" 1
  [[ "$RUN_ERR" == *"tarifas inválidas: DEST_PASSWORD"* ]]
  [[ "$RUN_ERR" != *"dest-secret-token"* ]]
  [[ "$RUN_OUTPUT" != *"pronto: relatório"* ]]
  rm -rf "$work"
}

case_leak() {
  local work
  work="$(work_dir)"
  printf '%s %s\n' "$TAGGED" "$ALPINE" >"${work}/images.txt"
  run_report "$work" \
    env FAKE_MANIFESTS_DIR="$work" FAKE_INSPECT_LEAK=1 \
    DEST_USERNAME=ghuser DEST_PASSWORD=dest-secret-token \
    "$REPORT" "${work}/images.txt"
  assert_status "$RUN_STATUS" 1
  [[ "$RUN_ERR" == *"***"* ]]
  [[ "$RUN_ERR" != *"dest-secret-token"* ]]
  [[ "$RUN_ERR" == *"falhou: ${ALPINE}"* ]]
  rm -rf "$work"
}

case_missing_skopeo() {
  local work bin output status
  work="$(work_dir)"
  bin="${work}/bin"
  mkdir -p "$bin"
  ln -s /usr/bin/bash "${bin}/bash"
  printf '%s %s\n' "$TAGGED" "$ALPINE" >"${work}/images.txt"
  set +e
  output="$(PATH="${bin}" "$REPORT" "${work}/images.txt" 2>&1)"
  status=$?
  set -e
  assert_status "$status" 1
  [[ "$output" == *"skopeo não está no PATH"* ]]
  rm -rf "$work"
}

check "blobs únicos" case_dedup
check "tarifa do arquivo" case_costs
check "plano sem rede" case_dry_run
check "manifesto ausente" case_missing_manifest
check "placeholder" case_placeholder
check "tarifa rejeita segredo" case_bad_costs
check "senha não aparece no erro" case_leak
check "sem skopeo" case_missing_skopeo

if [[ "$fails" -gt 0 ]]; then
  echo "falhou: ${fails} testes" >&2
  exit 1
fi

echo "pronto: testes"
