#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'USAGE'
Compile main.bicep into mainTemplate.json, the artefact the Deploy to Azure
button and the Marketplace offer actually consume.

The JSON is committed because neither of those consumers can compile Bicep, so
it has to be regenerated whenever main.bicep or nodes.bicep changes. --check
says whether it is in sync without writing anything.

  ./build.sh                 compile and write mainTemplate.json
  ./build.sh --check         fail if the committed JSON is not what the Bicep compiles to
  ./build.sh --validate      also run `az deployment group validate` against --resource-group
  ./build.sh --what-if       also run `az deployment group what-if` against --resource-group
  ./build.sh --ttk           also run ARM-TTK over the template and the UI definition

Options:
  --resource-group <name>  for --validate / --what-if (it is only read, nothing is deployed)
  --base-domain <domain>   the baseDomain a --validate / --what-if run passes (default example.com)
  --ttk-path <dir>         arm-ttk checkout; default $ARM_TTK_PATH
  --pwsh <path>            PowerShell for ARM-TTK; default the pwsh on PATH, or $PWSH

ARM-TTK is a PowerShell module and is not vendored here:
  git clone --depth 1 https://github.com/Azure/arm-ttk
  ./build.sh --ttk --ttk-path ./arm-ttk
USAGE
}

die() { echo "ERROR: $*" >&2; exit 1; }

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CHECK=0
VALIDATE=0
WHAT_IF=0
TTK=0
RESOURCE_GROUP=""
BASE_DOMAIN="example.com"
TTK_PATH="${ARM_TTK_PATH:-}"
PWSH="${PWSH:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) CHECK=1; shift ;;
    --validate) VALIDATE=1; shift ;;
    --what-if) WHAT_IF=1; shift ;;
    --ttk) TTK=1; shift ;;
    --resource-group) RESOURCE_GROUP="${2:-}"; shift 2 ;;
    --base-domain) BASE_DOMAIN="${2:-}"; shift 2 ;;
    --ttk-path) TTK_PATH="${2:-}"; shift 2 ;;
    --pwsh) PWSH="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage; die "unknown argument: $1" ;;
  esac
done

compile() {
  # One of two compilers: the standalone `bicep`, or the one `az bicep` manages.
  # Both emit the same JSON for the same version, and the version is recorded in
  # the output's _generator block — which is why --check compares bytes and not
  # semantics, and why a bicep upgrade shows up as a diff to commit.
  local out="$1"
  if command -v bicep >/dev/null 2>&1; then
    bicep build "${SCRIPT_DIR}/main.bicep" --outfile "$out"
  elif command -v az >/dev/null 2>&1; then
    az bicep build --file "${SCRIPT_DIR}/main.bicep" --outfile "$out"
  else
    die "neither bicep nor az is installed; one of them compiles main.bicep"
  fi
}

if [[ "$CHECK" -eq 1 ]]; then
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  compile "${tmp}/mainTemplate.json"
  if ! diff -u "${SCRIPT_DIR}/mainTemplate.json" "${tmp}/mainTemplate.json"; then
    die "mainTemplate.json is not what main.bicep compiles to — run ./build.sh and commit the result"
  fi
  echo "mainTemplate.json is in sync with main.bicep"
else
  compile "${SCRIPT_DIR}/mainTemplate.json"
  echo "wrote ${SCRIPT_DIR}/mainTemplate.json"
fi

python3 -c "import json,sys; json.load(open(sys.argv[1]))" "${SCRIPT_DIR}/createUiDefinition.json" \
  || die "createUiDefinition.json is not valid JSON"

if [[ "$VALIDATE" -eq 1 ]] || [[ "$WHAT_IF" -eq 1 ]]; then
  [[ -n "$RESOURCE_GROUP" ]] || die "--validate / --what-if need --resource-group"
  args=(
    --template-file "${SCRIPT_DIR}/mainTemplate.json"
    --parameters clusterIdentity=new "baseDomain=${BASE_DOMAIN}"
  )
  if [[ "$VALIDATE" -eq 1 ]]; then
    echo "==> az deployment group validate"
    az deployment group validate -g "$RESOURCE_GROUP" "${args[@]}" -o none
  fi
  if [[ "$WHAT_IF" -eq 1 ]]; then
    echo "==> az deployment group what-if"
    az deployment group what-if -g "$RESOURCE_GROUP" "${args[@]}"
  fi
fi

if [[ "$TTK" -eq 1 ]]; then
  [[ -n "$TTK_PATH" ]] || die "--ttk needs --ttk-path or \$ARM_TTK_PATH"
  module="${TTK_PATH}/arm-ttk/arm-ttk.psd1"
  [[ -f "$module" ]] || module="${TTK_PATH}/arm-ttk.psd1"
  [[ -f "$module" ]] || die "no arm-ttk.psd1 under ${TTK_PATH}"
  if [[ -z "$PWSH" ]]; then
    command -v pwsh >/dev/null 2>&1 || die "--ttk needs PowerShell; pass --pwsh or install pwsh"
    PWSH="pwsh"
  fi
  # ARM-TTK tests every .json beside the template, so it is given a directory
  # holding exactly the two files that ship: mainTemplate.json and
  # createUiDefinition.json.
  staging="$(mktemp -d)"
  cp "${SCRIPT_DIR}/mainTemplate.json" "${SCRIPT_DIR}/createUiDefinition.json" "$staging/"
  echo "==> ARM-TTK"
  "$PWSH" -NoProfile -NonInteractive -Command "
    \$ErrorActionPreference = 'Continue'
    Import-Module '${module}' -Force
    \$results = Test-AzTemplate -TemplatePath '${staging}'
    \$results | Format-Table -AutoSize -Property Group, Name, Passed
    \$failed = @(\$results | Where-Object { -not \$_.Passed })
    if (\$failed.Count -gt 0) {
      Write-Host ''
      foreach (\$f in \$failed) {
        Write-Host (\"FAILED [\" + \$f.Group + \"] \" + \$f.Name)
        foreach (\$e in \$f.Errors) { Write-Host (\"    \" + \$e) }
      }
      exit 1
    }
    Write-Host ('ARM-TTK: ' + \$results.Count + ' tests, all passed')
  " || { rm -rf "$staging"; die "ARM-TTK reported failures"; }
  rm -rf "$staging"
fi
