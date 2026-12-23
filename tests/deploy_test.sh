#!/usr/bin/env bash
set -Eeuo pipefail

ROOT=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/deploy-test.XXXXXX")
trap 'rm -rf -- "$TMP_DIR"' EXIT

STUB_BIN="$TMP_DIR/bin"
mkdir -p "$STUB_BIN"

cat >"$STUB_BIN/terraform" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

printf '%s\n' "$*" >>"$STUB_LOG"

case "${1:-}" in
  fmt | init | validate | test)
    exit 0
    ;;
  plan)
    out_file=""
    for arg in "$@"; do
      case "$arg" in
        -out=*) out_file="${arg#-out=}" ;;
      esac
    done
    if [[ -n "$out_file" ]]; then
      # Overwrite in place (like Go's os.Create / O_TRUNC), preserving existing mode.
      printf 'fake-sensitive-plan\n' >"$out_file"
    fi
    exit 0
    ;;
  apply)
    exit "${STUB_APPLY_EXIT:-0}"
    ;;
  *)
    echo "unexpected terraform subcommand: ${1:-}" >&2
    exit 99
    ;;
esac
EOF
chmod 0755 "$STUB_BIN/terraform"

failures=0
pass() { echo "ok   $*"; }
fail() {
  echo "FAIL $*" >&2
  failures=$((failures + 1))
}

file_mode() {
  if stat -f '%Lp' "$1" >/dev/null 2>&1; then
    stat -f '%Lp' "$1"
  else
    stat -c '%a' "$1"
  fi
}

run_deploy() {
  local workdir="$1"
  local plan="$2"
  local apply_exit="$3"
  shift 3
  (
    cd "$workdir"
    exec env PATH="$STUB_BIN:$PATH" \
      CLOUDFLARE_API_TOKEN="test-token" \
      TF_PLAN_FILE="$plan" \
      STUB_LOG="$workdir/terraform.log" \
      STUB_APPLY_EXIT="$apply_exit" \
      "$ROOT/deploy.sh" "$@"
  )
}

# 1. Pre-existing world-readable plan file must be replaced with owner-only (600) permissions.
w="$TMP_DIR/case-perms"
mkdir -p "$w"
: >"$w/terraform.tfplan"
chmod 0644 "$w/terraform.tfplan"
if run_deploy "$w" "$w/terraform.tfplan" 0 plan >"$w/out" 2>&1; then
  mode=$(file_mode "$w/terraform.tfplan")
  if [[ "$mode" == "600" ]]; then
    pass "plan replaces pre-existing 0644 plan file with mode 600"
  else
    fail "plan kept loose permissions on pre-existing plan file (mode $mode, want 600)"
  fi
else
  fail "plan failed unexpectedly"
fi

# 2. apply with EOF on stdin must cancel cleanly (exit 0) and remove the saved plan.
w="$TMP_DIR/case-eof"
mkdir -p "$w"
rc=0
run_deploy "$w" "$w/terraform.tfplan" 0 apply </dev/null >"$w/out" 2>&1 || rc=$?
if [[ "$rc" -eq 0 && ! -e "$w/terraform.tfplan" ]] && grep -qF "Apply cancelled" "$w/out" && ! grep -q '^apply ' "$w/terraform.log"; then
  pass "apply on EOF cancels cleanly and deletes saved plan"
else
  fail "apply on EOF failed (rc=$rc, plan_exists=$(test -e "$w/terraform.tfplan" && echo yes || echo no))"
fi

# 3. apply when `terraform apply` fails must still delete the saved plan.
w="$TMP_DIR/case-apply-fail"
mkdir -p "$w"
rc=0
printf 'apply\n' | run_deploy "$w" "$w/terraform.tfplan" 1 apply >"$w/out" 2>&1 || rc=$?
if [[ "$rc" -ne 0 && ! -e "$w/terraform.tfplan" ]] && grep -q '^apply ' "$w/terraform.log"; then
  pass "failed apply exits non-zero and still deletes saved plan"
else
  fail "failed apply leaked plan or wrong status (rc=$rc, plan_exists=$(test -e "$w/terraform.tfplan" && echo yes || echo no))"
fi

# 4. apply interrupted by SIGTERM at the confirmation prompt must delete the saved plan.
w="$TMP_DIR/case-sigterm"
mkdir -p "$w"
mkfifo "$w/stdin.fifo"
exec 3<>"$w/stdin.fifo"
(
  cd "$w"
  exec env PATH="$STUB_BIN:$PATH" \
    CLOUDFLARE_API_TOKEN="test-token" \
    TF_PLAN_FILE="$w/terraform.tfplan" \
    STUB_LOG="$w/terraform.log" \
    STUB_APPLY_EXIT=0 \
    "$ROOT/deploy.sh" apply
) <"$w/stdin.fifo" >"$w/out" 2>&1 &
pid=$!
for _ in $(seq 1 50); do
  [[ -f "$w/terraform.tfplan" ]] && break
  sleep 0.05
done
kill -TERM "$pid" 2>/dev/null || true
rc=0
wait "$pid" || rc=$?
exec 3>&-
if [[ "$rc" -ne 0 && ! -e "$w/terraform.tfplan" ]]; then
  pass "SIGTERM during apply prompt deletes saved plan"
else
  fail "SIGTERM during apply prompt leaked plan (rc=$rc, plan_exists=$(test -e "$w/terraform.tfplan" && echo yes || echo no))"
fi

# 5. Happy path: confirmed apply runs terraform apply and deletes the saved plan.
w="$TMP_DIR/case-apply-ok"
mkdir -p "$w"
if printf 'apply\n' | run_deploy "$w" "$w/terraform.tfplan" 0 apply >"$w/out" 2>&1 \
  && [[ ! -e "$w/terraform.tfplan" ]] \
  && grep -q '^apply ' "$w/terraform.log"; then
  pass "confirmed apply runs terraform apply and deletes saved plan"
else
  fail "confirmed apply failed"
fi

# 6. Explicit rejection at confirmation prompt cancels and deletes saved plan.
w="$TMP_DIR/case-cancel"
mkdir -p "$w"
if printf 'no\n' | run_deploy "$w" "$w/terraform.tfplan" 0 apply >"$w/out" 2>&1 \
  && [[ ! -e "$w/terraform.tfplan" ]] \
  && grep -qF "Apply cancelled" "$w/out" \
  && ! grep -q '^apply ' "$w/terraform.log"; then
  pass "rejected apply cancels cleanly and deletes saved plan"
else
  fail "rejected apply failed"
fi

# 7. Unexpected extra arguments must fail with usage (exit 2) before running terraform.
w="$TMP_DIR/case-extra-args"
mkdir -p "$w"
rc=0
run_deploy "$w" "$w/terraform.tfplan" 0 apply -target=cloudflare_record.dmarc </dev/null >"$w/out" 2>&1 || rc=$?
if [[ "$rc" -eq 2 && ! -e "$w/terraform.log" ]] && grep -qF "Usage: ./deploy.sh" "$w/out"; then
  pass "extra arguments are rejected with exit 2 before running terraform"
else
  fail "extra arguments were not rejected (rc=$rc, log_exists=$(test -e "$w/terraform.log" && echo yes || echo no))"
fi

# 8. Leading-dash TF_PLAN_FILE must be passed to terraform apply as a path (./-...), not a flag.
w="$TMP_DIR/case-dash-plan"
mkdir -p "$w"
if printf 'apply\n' | run_deploy "$w" "-auto-approve" 0 apply >"$w/out" 2>&1 \
  && [[ ! -e "$w/-auto-approve" ]] \
  && grep -qxF "apply -input=false -lock-timeout=5m ./-auto-approve" "$w/terraform.log"; then
  pass "leading-dash TF_PLAN_FILE is prefixed with ./ for terraform apply"
else
  fail "leading-dash TF_PLAN_FILE was passed as an unguarded flag to terraform apply"
fi

if [[ "$failures" -gt 0 ]]; then
  echo "deploy_test.sh: $failures failure(s)" >&2
  exit 1
fi
echo "deploy_test.sh: all passed"
