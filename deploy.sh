#!/usr/bin/env bash
set -Eeuo pipefail

readonly command_name="${1:-plan}"
raw_plan_file="${TF_PLAN_FILE:-terraform.tfplan}"
if [[ "$raw_plan_file" == -* ]]; then
  readonly plan_file="./$raw_plan_file"
else
  readonly plan_file="$raw_plan_file"
fi

usage() {
  cat <<'EOF'
Usage: ./deploy.sh [check|plan|apply]

  check  Initialize without a backend, format-check, and validate.
  plan   Create a saved execution plan (default). Never applies changes.
  apply  Create a fresh plan, require explicit approval, and apply that plan.

Authentication is read only from CLOUDFLARE_API_TOKEN. Configuration belongs in
terraform.tfvars or TF_VAR_* environment variables.
EOF
}

if [[ "$#" -gt 1 || ("$command_name" != "check" && "$command_name" != "plan" && "$command_name" != "apply") ]]; then
  usage >&2
  exit 2
fi

if ! command -v terraform >/dev/null 2>&1; then
  echo "terraform is required; install the version in .terraform-version" >&2
  exit 1
fi

terraform fmt -check -recursive

if [[ "$command_name" == "check" ]]; then
  terraform init -backend=false -lockfile=readonly
  terraform validate
  terraform test
  exit 0
fi

if [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]]; then
  echo "CLOUDFLARE_API_TOKEN must be set for planning and applying" >&2
  exit 1
fi

terraform init -lockfile=readonly
terraform validate

# Saved plans can contain sensitive values: keep the file private to this user.
umask 077
# Remove any pre-existing file/symlink so umask 077 applies to a fresh file.
rm -f -- "$plan_file"
if [[ "$command_name" == "apply" ]]; then
  # Ensure the saved plan is never left on disk after apply, cancellation, EOF, signals, or errors.
  trap 'rm -f -- "$plan_file"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
fi
terraform plan -input=false -lock-timeout=5m -out="$plan_file"

if [[ "$command_name" == "plan" ]]; then
  echo "Saved plan to $plan_file; no infrastructure was changed."
  exit 0
fi

echo "Review the plan above. Type 'apply' to apply the saved plan."
confirmation=""
if ! read -r confirmation || [[ "$confirmation" != "apply" ]]; then
  echo "Apply cancelled; no infrastructure was changed."
  exit 0
fi

terraform apply -input=false -lock-timeout=5m "$plan_file"
