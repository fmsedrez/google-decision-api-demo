#!/usr/bin/env bash
set -euo pipefail
umask 077

# ==============================================================================
# Antigravity CLI (agy) — Google AI Studio / Gemini API Key + GCP Billing Setup
# ==============================================================================
# Configures the Antigravity CLI (`agy`) to authenticate using a Gemini API key
# (`modelProvider: "gemini"` + `GEMINI_API_KEY`) backed by and billed to a Google
# Cloud project with active Cloud Billing:
#   1. Resolves and validates the target GCP project and active gcloud account.
#   2. Verifies Cloud Billing is enabled on the project (or links a billing
#      account after confirmation).
#   3. Enables generativelanguage.googleapis.com and apikeys.googleapis.com.
#   4. Provisions (or verifies) a GCP-managed Gemini API key restricted strictly
#      to generativelanguage.googleapis.com.
#   5. Ensures Antigravity CLI (`agy`) is installed.
#   6. Configures `modelProvider: "gemini"` in ~/.gemini/antigravity-cli/settings.json
#      without disturbing any other settings.
#   7. Persists `GEMINI_API_KEY` in a 0600 env file outside any git repository
#      and optionally wires a marker-managed source hook into the user's shell
#      profile.
#   8. Verifies the key against the Gemini Developer API and prints a summary.
#
# Modes:
#   Default (verbose/interactive):
#     Explains every planned modification and asks for confirmation before
#     applying each change.
#   --quiet / -q:
#     Applies all modifications automatically without confirmation prompts
#     while logging every modification performed.
#   --revert:
#     Reverts Antigravity CLI back to default Google Account sign-in.
# ==============================================================================

QUIET_MODE="false"
REVERT_MODE="false"
NO_SHELL_PROFILE="false"
SKIP_INSTALL="false"
SKIP_VERIFY="false"
CLI_PROJECT_ID=""
CLI_BILLING_ACCOUNT_ID=""
CLI_SHELL_PROFILE=""
TOTAL_STEPS=8
MODIFICATIONS_LOG=()

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_FILE="${PROJECT_FILE:-${HOME}/project_id.txt}"
AGY_API_KEY_DISPLAY_NAME="${AGY_API_KEY_DISPLAY_NAME:-agy-cli-aistudio-key}"
API_KEY_ID="${API_KEY_ID:-}"
AGY_SETTINGS_FILE="${AGY_SETTINGS_FILE:-${HOME}/.gemini/antigravity-cli/settings.json}"
AGY_ENV_FILE="${AGY_ENV_FILE:-${HOME}/.config/agy/gemini-api-key.env}"
DEFAULT_AGY_ENV_FILE="${HOME}/.config/agy/gemini-api-key.env"

MARKER_BEGIN="# >>> agy-cli-aistudio-billing >>>"
MARKER_END="# <<< agy-cli-aistudio-billing <<<"
GEMINI_INSTALL_URL="https://antigravity.google/cli/install.sh"
GEMINI_MODELS_TEST_URL="https://generativelanguage.googleapis.com/v1beta/models?pageSize=1"

ACTIVE_ACCOUNT=""
BILLING_ACCOUNT_NAME=""
KEY_RESOURCE_NAME=""
EFFECTIVE_API_KEY=""
AGY_BIN=""

# ------------------------------------------------------------------------------
# CLI Usage & Argument Parsing
# ------------------------------------------------------------------------------
usage() {
  cat <<'EOF'
Usage: ./agy.sh [OPTIONS]

Configure Antigravity CLI (`agy`) to use a Gemini API key (`modelProvider: "gemini"`)
backed by and billed to a Google Cloud project.

Modes:
  (default)                     Verbose interactive mode: explains each planned
                                modification and asks for confirmation before applying.
  -q, --quiet                   Non-interactive mode: applies all modifications without
                                prompting, while logging every modification made.
      --revert                  Revert Antigravity CLI back to default Google Account
                                sign-in (removes `modelProvider`, env file, and profile hook).
  -h, --help                    Show this help message and exit.

Options:
  -p, --project <PROJECT_ID>    Target GCP project ID (overrides PROJECT_ID, gcloud config,
                                and ~/project_id.txt).
  -b, --billing-account <ID>    GCP Cloud Billing account ID (XXXXXX-XXXXXX-XXXXXX) to
                                link if billing is not yet enabled on the project.
      --shell-profile <PATH>    Explicit shell profile file to update (default: auto-detected
                                from $SHELL: ~/.zshrc, ~/.bashrc, or ~/.profile).
      --no-shell-profile        Do not modify any shell profile file (still writes the
                                0600 env file for manual sourcing).
      --skip-install            Do not install `agy` CLI if it is not currently in PATH.
      --skip-verify             Skip the live Gemini Developer API key verification request.

Configurable environment variables:
  PROJECT_ID                    Target GCP project ID
  PROJECT_FILE                  Path to saved project ID file (default: ~/project_id.txt)
  BILLING_ACCOUNT_ID            Cloud Billing account ID for linking if needed
  AGY_API_KEY_DISPLAY_NAME      GCP API key display name (default: agy-cli-aistudio-key)
  API_KEY_ID                    Optional existing GCP API key UUID in PROJECT_ID
  GEMINI_API_KEY                Optional existing API key (verified to belong to PROJECT_ID)
  AGY_SETTINGS_FILE             Antigravity CLI settings path
                                (default: ~/.gemini/antigravity-cli/settings.json)
  AGY_ENV_FILE                  0600 env file path for GEMINI_API_KEY
                                (default: ~/.config/agy/gemini-api-key.env)
  SHELL_PROFILE                 Shell profile file path (overridden by --shell-profile)
EOF
}

parse_args() {
  while [[ "$#" -gt 0 ]]; do
    case "$1" in
      -q|--quiet)
        QUIET_MODE="true"
        ;;
      --revert)
        REVERT_MODE="true"
        ;;
      --no-shell-profile)
        NO_SHELL_PROFILE="true"
        ;;
      --skip-install)
        SKIP_INSTALL="true"
        ;;
      --skip-verify)
        SKIP_VERIFY="true"
        ;;
      -p|--project)
        shift
        if [[ "$#" -eq 0 || -z "$1" ]]; then
          log_error "Option --project requires a non-empty GCP project ID."
          exit 1
        fi
        CLI_PROJECT_ID="$1"
        ;;
      --project=*)
        CLI_PROJECT_ID="${1#*=}"
        if [[ -z "${CLI_PROJECT_ID}" ]]; then
          log_error "Option --project requires a non-empty GCP project ID."
          exit 1
        fi
        ;;
      -b|--billing-account)
        shift
        if [[ "$#" -eq 0 || -z "$1" ]]; then
          log_error "Option --billing-account requires a billing account ID."
          exit 1
        fi
        CLI_BILLING_ACCOUNT_ID="$1"
        ;;
      --billing-account=*)
        CLI_BILLING_ACCOUNT_ID="${1#*=}"
        if [[ -z "${CLI_BILLING_ACCOUNT_ID}" ]]; then
          log_error "Option --billing-account requires a billing account ID."
          exit 1
        fi
        ;;
      --shell-profile)
        shift
        if [[ "$#" -eq 0 || -z "$1" ]]; then
          log_error "Option --shell-profile requires a file path."
          exit 1
        fi
        CLI_SHELL_PROFILE="$1"
        ;;
      --shell-profile=*)
        CLI_SHELL_PROFILE="${1#*=}"
        if [[ -z "${CLI_SHELL_PROFILE}" ]]; then
          log_error "Option --shell-profile requires a file path."
          exit 1
        fi
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        log_error "Unknown argument '$1'. Run '$(basename "$0") --help' for usage."
        exit 1
        ;;
    esac
    shift
  done
}

# ------------------------------------------------------------------------------
# Logging & Interactive Confirmation Helpers
# ------------------------------------------------------------------------------
log_step() {
  local step_num="$1"
  local title="$2"
  printf '\n==============================================================================\n'
  printf '[Step %s/%s] %s\n' "${step_num}" "${TOTAL_STEPS}" "${title}"
  printf '==============================================================================\n'
}

log_info() {
  printf '[INFO] %s\n' "$1"
}

log_unchanged() {
  printf '[UNCHANGED] %s\n' "$1"
}

log_verified() {
  printf '[VERIFIED] %s\n' "$1"
}

log_modified() {
  local msg="$1"
  MODIFICATIONS_LOG+=("${msg}")
  printf '[MODIFIED] %s\n' "${msg}"
}

log_error() {
  printf 'ERROR: %s\n' "$1" >&2
}

confirm_modification() {
  local title="$1"
  shift
  local detail
  local reply=""

  if [[ "${QUIET_MODE}" == "true" ]]; then
    printf '[APPLYING] %s\n' "${title}"
    for detail in "$@"; do
      printf '  - %s\n' "${detail}"
    done
    return 0
  fi

  printf '\nPlanned modification: %s\n' "${title}"
  for detail in "$@"; do
    printf '  - %s\n' "${detail}"
  done

  if ! read -r -p "Confirm and apply this modification? [y/N]: " reply; then
    printf '\n' >&2
    log_error "No confirmation input received. Aborting."
    printf 'Hint: pass --quiet (-q) for non-interactive execution.\n' >&2
    exit 1
  fi

  case "${reply}" in
    [yY]|[yY][eE][sS])
      return 0
      ;;
    *)
      printf '[ABORTED] Modification declined by user: %s\n' "${title}" >&2
      exit 1
      ;;
  esac
}

print_modifications_summary() {
  printf '\n==============================================================================\n'
  printf 'Modifications summary\n'
  printf '==============================================================================\n'
  if [[ "${#MODIFICATIONS_LOG[@]}" -eq 0 ]]; then
    log_info "No modifications were made."
    return 0
  fi
  local item
  for item in "${MODIFICATIONS_LOG[@]}"; do
    printf '  [MODIFIED] %s\n' "${item}"
  done
}

# ------------------------------------------------------------------------------
# Path & Input Validation Helpers
# ------------------------------------------------------------------------------
validate_regex() {
  local var_name="$1"
  local value="$2"
  local pattern="$3"
  local hint="$4"
  if [[ ! "${value}" =~ ${pattern} ]]; then
    log_error "Invalid ${var_name} ('${value}'). Expected ${hint}."
    exit 1
  fi
}

# Resolve a possibly non-existent path canonically in Bash 3.2+ without readlink -f.
canonicalize_path() {
  local target="$1"
  local dir
  local base
  local tail=""

  case "${target}" in
    /*)
      ;;
    *)
      target="${PWD}/${target}"
      ;;
  esac

  dir="${target}"
  while [[ ! -d "${dir}" ]]; do
    base="$(basename "${dir}")"
    if [[ -n "${tail}" ]]; then
      tail="${base}/${tail}"
    else
      tail="${base}"
    fi
    dir="$(dirname "${dir}")"
    if [[ "${dir}" == "/" ]]; then
      break
    fi
  done

  local resolved_dir
  resolved_dir="$(cd "${dir}" && pwd -P)"
  if [[ -n "${tail}" ]]; then
    if [[ "${resolved_dir}" == "/" ]]; then
      printf '/%s\n' "${tail}"
    else
      printf '%s/%s\n' "${resolved_dir}" "${tail}"
    fi
  else
    printf '%s\n' "${resolved_dir}"
  fi
}

guard_env_file_outside_repo() {
  local resolved_env
  resolved_env="$(canonicalize_path "${AGY_ENV_FILE}")"
  if [[ "${resolved_env}" == "${SCRIPT_DIR}" || "${resolved_env}" == "${SCRIPT_DIR}/"* ]]; then
    log_error "Refusing to write API key env file inside repository directory ('${resolved_env}')."
    log_error "Set AGY_ENV_FILE to a secure location outside the repo (default: ${DEFAULT_AGY_ENV_FILE})."
    exit 1
  fi
}

resolve_shell_profile() {
  if [[ -n "${CLI_SHELL_PROFILE}" ]]; then
    SHELL_PROFILE="${CLI_SHELL_PROFILE}"
    return 0
  fi
  if [[ -n "${SHELL_PROFILE:-}" ]]; then
    return 0
  fi

  local shell_name
  shell_name="$(basename "${SHELL:-}")"
  case "${shell_name}" in
    zsh)
      SHELL_PROFILE="${HOME}/.zshrc"
      ;;
    bash)
      SHELL_PROFILE="${HOME}/.bashrc"
      ;;
    *)
      SHELL_PROFILE="${HOME}/.profile"
      ;;
  esac
}

shell_quote() {
  printf '%s' "$1" | jq -Rr @sh
}

# ------------------------------------------------------------------------------
# Step 1: Preflight checks & project resolution
# ------------------------------------------------------------------------------
step_preflight_and_project() {
  log_step 1 "Preflight checks and GCP project resolution"

  local required_bin
  for required_bin in gcloud jq curl awk; do
    if ! command -v "${required_bin}" >/dev/null 2>&1; then
      log_error "Required CLI '${required_bin}' is not installed or not in PATH."
      exit 1
    fi
  done
  log_verified "Required CLIs found (gcloud, jq, curl, awk)"

  ACTIVE_ACCOUNT="$(gcloud auth list --filter=status:ACTIVE --format='value(account)' 2>/dev/null | head -n 1 || true)"
  if [[ -z "${ACTIVE_ACCOUNT}" ]]; then
    log_error "No active gcloud account."
    printf "Run 'gcloud auth login' and re-run this script.\n" >&2
    exit 1
  fi
  log_verified "Active gcloud account: ${ACTIVE_ACCOUNT}"

  if [[ -n "${CLI_PROJECT_ID}" ]]; then
    PROJECT_ID="${CLI_PROJECT_ID}"
  elif [[ -z "${PROJECT_ID:-}" ]]; then
    local gcloud_project
    gcloud_project="$(gcloud config get-value project 2>/dev/null || true)"
    if [[ -n "${gcloud_project}" && "${gcloud_project}" != "(unset)" ]]; then
      PROJECT_ID="${gcloud_project}"
    elif [[ -f "${PROJECT_FILE}" ]]; then
      PROJECT_ID="$(tr -d '[:space:]' < "${PROJECT_FILE}" || true)"
    else
      PROJECT_ID=""
    fi
  fi

  if [[ -n "${CLI_BILLING_ACCOUNT_ID}" ]]; then
    BILLING_ACCOUNT_ID="${CLI_BILLING_ACCOUNT_ID}"
  else
    BILLING_ACCOUNT_ID="${BILLING_ACCOUNT_ID:-}"
  fi

  if [[ -z "${PROJECT_ID}" || "${PROJECT_ID}" == "(unset)" ]]; then
    log_error "Could not determine target GCP project ID."
    printf "Pass --project <PROJECT_ID>, export PROJECT_ID, run 'gcloud config set project <PROJECT_ID>', or run ./project.sh first.\n" >&2
    exit 1
  fi

  validate_regex "PROJECT_ID" "${PROJECT_ID}" '^[a-z][a-z0-9-]{4,28}[a-z0-9]$' "a valid GCP project ID"
  if [[ -n "${BILLING_ACCOUNT_ID}" ]]; then
    validate_regex "BILLING_ACCOUNT_ID" "${BILLING_ACCOUNT_ID}" '^[A-Za-z0-9]{6}-[A-Za-z0-9]{6}-[A-Za-z0-9]{6}$' "a GCP billing account ID (XXXXXX-XXXXXX-XXXXXX)"
  fi
  if [[ -n "${API_KEY_ID}" ]]; then
    validate_regex "API_KEY_ID" "${API_KEY_ID}" '^[A-Za-z0-9-]+$' "an alphanumeric/hyphen API key ID"
  fi

  guard_env_file_outside_repo

  local described_project
  described_project="$(gcloud projects describe "${PROJECT_ID}" --format='value(projectId)' 2>/dev/null || true)"
  if [[ "${described_project}" != "${PROJECT_ID}" ]]; then
    log_error "GCP project '${PROJECT_ID}' does not exist or is not accessible to '${ACTIVE_ACCOUNT}'."
    exit 1
  fi
  log_verified "GCP project accessible: ${PROJECT_ID}"
}

# ------------------------------------------------------------------------------
# Step 2: Verify or enable Cloud Billing on the project
# ------------------------------------------------------------------------------
step_ensure_billing() {
  log_step 2 "Verify or enable GCP Cloud Billing on project"

  local billing_json
  billing_json="$(gcloud billing projects describe "${PROJECT_ID}" --format=json 2>/dev/null || printf '{}')"
  local billing_enabled
  billing_enabled="$(printf '%s' "${billing_json}" | jq -r '.billingEnabled // false')"
  BILLING_ACCOUNT_NAME="$(printf '%s' "${billing_json}" | jq -r '.billingAccountName // ""')"

  if [[ "${billing_enabled}" == "true" ]]; then
    log_verified "Cloud Billing is enabled on '${PROJECT_ID}' (${BILLING_ACCOUNT_NAME})."
    return 0
  fi

  local target_billing="${BILLING_ACCOUNT_ID}"
  if [[ -z "${target_billing}" ]]; then
    local accounts_json
    accounts_json="$(gcloud billing accounts list --filter=open=true --format=json)"
    local account_count
    account_count="$(printf '%s' "${accounts_json}" | jq 'length')"

    if [[ "${account_count}" -eq 0 ]]; then
      log_error "No open Cloud Billing accounts found for '${ACTIVE_ACCOUNT}'."
      printf 'Create or request access to a billing account at https://console.cloud.google.com/billing and re-run.\n' >&2
      exit 1
    elif [[ "${account_count}" -eq 1 ]]; then
      target_billing="$(printf '%s' "${accounts_json}" | jq -r '.[0].name | sub("^billingAccounts/"; "")')"
      local acct_display
      acct_display="$(printf '%s' "${accounts_json}" | jq -r '.[0].displayName // ""')"
      log_info "Found single open billing account: ${acct_display} (${target_billing})"
    else
      if [[ "${QUIET_MODE}" == "true" ]]; then
        log_error "Multiple open Cloud Billing accounts found and --quiet mode is active."
        printf 'Re-run with --billing-account <XXXXXX-XXXXXX-XXXXXX> or set BILLING_ACCOUNT_ID.\n' >&2
        exit 1
      fi

      printf '\nMultiple open Cloud Billing accounts found:\n'
      local idx=0
      while [[ "${idx}" -lt "${account_count}" ]]; do
        local acct_id
        local acct_name
        acct_id="$(printf '%s' "${accounts_json}" | jq -r ".[${idx}].name | sub(\"^billingAccounts/\"; \"\")")"
        acct_name="$(printf '%s' "${accounts_json}" | jq -r ".[${idx}].displayName // \"(unnamed)\"")"
        printf '  %d) %s (%s)\n' "$((idx + 1))" "${acct_name}" "${acct_id}"
        idx=$((idx + 1))
      done

      local choice=""
      if ! read -r -p "Select billing account number [1-${account_count}]: " choice; then
        printf '\n' >&2
        log_error "No billing account selection received."
        exit 1
      fi
      if [[ ! "${choice}" =~ ^[0-9]+$ ]] || [[ "${choice}" -lt 1 ]] || [[ "${choice}" -gt "${account_count}" ]]; then
        log_error "Invalid billing account selection: '${choice}'."
        exit 1
      fi
      target_billing="$(printf '%s' "${accounts_json}" | jq -r ".[$((choice - 1))].name | sub(\"^billingAccounts/\"; \"\")")"
    fi
  fi

  validate_regex "target_billing" "${target_billing}" '^[A-Za-z0-9]{6}-[A-Za-z0-9]{6}-[A-Za-z0-9]{6}$' "a GCP billing account ID (XXXXXX-XXXXXX-XXXXXX)"

  confirm_modification \
    "Link Cloud Billing account '${target_billing}' to project '${PROJECT_ID}'" \
    "Project:         ${PROJECT_ID}" \
    "Billing account: ${target_billing}" \
    "Command:         gcloud billing projects link ${PROJECT_ID} --billing-account=${target_billing}"

  gcloud billing projects link "${PROJECT_ID}" --billing-account="${target_billing}" --quiet >/dev/null

  billing_json="$(gcloud billing projects describe "${PROJECT_ID}" --format=json)"
  billing_enabled="$(printf '%s' "${billing_json}" | jq -r '.billingEnabled // false')"
  BILLING_ACCOUNT_NAME="$(printf '%s' "${billing_json}" | jq -r '.billingAccountName // ""')"
  if [[ "${billing_enabled}" != "true" ]]; then
    log_error "Cloud Billing verification failed after linking '${target_billing}' to '${PROJECT_ID}'."
    exit 1
  fi

  log_modified "Linked Cloud Billing account '${BILLING_ACCOUNT_NAME}' to project '${PROJECT_ID}'"
}

# ------------------------------------------------------------------------------
# Step 3: Enable required GCP APIs
# ------------------------------------------------------------------------------
step_enable_apis() {
  log_step 3 "Enable required GCP APIs"

  local required_apis=(
    generativelanguage.googleapis.com
    apikeys.googleapis.com
  )
  local enabled_apis
  enabled_apis="$(gcloud services list --enabled --project="${PROJECT_ID}" --format='value(config.name)')"

  local missing_apis=()
  local api
  for api in "${required_apis[@]}"; do
    if ! printf '%s\n' "${enabled_apis}" | grep -Fxq -- "${api}"; then
      missing_apis+=("${api}")
    fi
  done

  if [[ "${#missing_apis[@]}" -eq 0 ]]; then
    log_unchanged "Required APIs already enabled (${required_apis[*]})."
    return 0
  fi

  local api_details=("Project: ${PROJECT_ID}")
  for api in "${missing_apis[@]}"; do
    api_details+=("Enable API: ${api}")
  done

  confirm_modification \
    "Enable ${#missing_apis[@]} required GCP API(s) on '${PROJECT_ID}'" \
    "${api_details[@]}"

  gcloud services enable "${missing_apis[@]}" --project="${PROJECT_ID}" --quiet
  log_modified "Enabled GCP APIs on '${PROJECT_ID}': ${missing_apis[*]}"
}

# ------------------------------------------------------------------------------
# Step 4: Provision or verify & restrict GCP-managed Gemini API key
# ------------------------------------------------------------------------------
api_key_is_restricted_to_gemini() {
  local key_resource="$1"
  local key_desc_json
  key_desc_json="$(gcloud services api-keys describe "${key_resource}" --format=json)"
  printf '%s' "${key_desc_json}" | jq -e \
    '(.restrictions.apiTargets | length == 1 and .[0].service == "generativelanguage.googleapis.com")' >/dev/null
}

step_configure_api_key() {
  log_step 4 "Provision or verify restricted Gemini API key"
  set +x

  KEY_RESOURCE_NAME=""
  EFFECTIVE_API_KEY=""

  if [[ -z "${GEMINI_API_KEY:-}" ]]; then
    log_info "Mode: Managed GCP API key in project '${PROJECT_ID}' (display name: ${AGY_API_KEY_DISPLAY_NAME})."

    if [[ -n "${API_KEY_ID}" ]]; then
      KEY_RESOURCE_NAME="projects/${PROJECT_ID}/locations/global/keys/${API_KEY_ID}"
      if ! gcloud services api-keys describe "${KEY_RESOURCE_NAME}" --format='value(name)' >/dev/null 2>&1; then
        log_error "API key resource '${KEY_RESOURCE_NAME}' was not found."
        exit 1
      fi
    else
      KEY_RESOURCE_NAME="$(gcloud services api-keys list \
        --project="${PROJECT_ID}" \
        --filter="displayName=\"${AGY_API_KEY_DISPLAY_NAME}\"" \
        --format='value(name)' | head -n 1 || true)"
    fi

    if [[ -z "${KEY_RESOURCE_NAME}" ]]; then
      confirm_modification \
        "Create restricted Gemini API key '${AGY_API_KEY_DISPLAY_NAME}'" \
        "Project:                ${PROJECT_ID}" \
        "Display name:           ${AGY_API_KEY_DISPLAY_NAME}" \
        "API target restriction: generativelanguage.googleapis.com only"

      gcloud services api-keys create \
        --project="${PROJECT_ID}" \
        --display-name="${AGY_API_KEY_DISPLAY_NAME}" \
        --api-target="service=generativelanguage.googleapis.com" \
        --quiet >/dev/null

      KEY_RESOURCE_NAME="$(gcloud services api-keys list \
        --project="${PROJECT_ID}" \
        --filter="displayName=\"${AGY_API_KEY_DISPLAY_NAME}\"" \
        --format='value(name)' | head -n 1 || true)"
      if [[ -z "${KEY_RESOURCE_NAME}" ]]; then
        log_error "Failed to resolve newly created API key resource '${AGY_API_KEY_DISPLAY_NAME}'."
        exit 1
      fi
      log_modified "Created restricted Gemini API key '${KEY_RESOURCE_NAME}'"
    else
      if api_key_is_restricted_to_gemini "${KEY_RESOURCE_NAME}"; then
        log_unchanged "API key '${KEY_RESOURCE_NAME}' already exists and is restricted to generativelanguage.googleapis.com."
      else
        confirm_modification \
          "Restrict existing API key '${KEY_RESOURCE_NAME}' to generativelanguage.googleapis.com" \
          "Resource: ${KEY_RESOURCE_NAME}" \
          "Action 1: Clear existing API restrictions" \
          "Action 2: Set --api-target=service=generativelanguage.googleapis.com"

        gcloud services api-keys update "${KEY_RESOURCE_NAME}" \
          --clear-restrictions \
          --quiet >/dev/null
        gcloud services api-keys update "${KEY_RESOURCE_NAME}" \
          --api-target="service=generativelanguage.googleapis.com" \
          --quiet >/dev/null
        log_modified "Updated API target restriction on '${KEY_RESOURCE_NAME}' to generativelanguage.googleapis.com"
      fi
    fi

    EFFECTIVE_API_KEY="$(gcloud services api-keys get-key-string "${KEY_RESOURCE_NAME}" --format='value(keyString)')"
  else
    log_info "Mode: Caller-provided GEMINI_API_KEY (verifying ownership in project '${PROJECT_ID}')."

    if [[ -n "${API_KEY_ID}" ]]; then
      local candidate_name="projects/${PROJECT_ID}/locations/global/keys/${API_KEY_ID}"
      local candidate_str
      candidate_str="$(gcloud services api-keys get-key-string "${candidate_name}" --format='value(keyString)' 2>/dev/null || true)"
      if [[ "${candidate_str}" == "${GEMINI_API_KEY}" ]]; then
        KEY_RESOURCE_NAME="${candidate_name}"
      fi
      unset candidate_str
    else
      local candidate_name
      local candidate_str
      while IFS= read -r candidate_name; do
        [[ -z "${candidate_name}" ]] && continue
        candidate_str="$(gcloud services api-keys get-key-string "${candidate_name}" --format='value(keyString)' 2>/dev/null || true)"
        if [[ "${candidate_str}" == "${GEMINI_API_KEY}" ]]; then
          KEY_RESOURCE_NAME="${candidate_name}"
          unset candidate_str
          break
        fi
        unset candidate_str
      done < <(gcloud services api-keys list --project="${PROJECT_ID}" --format='value(name)')
    fi

    if [[ -z "${KEY_RESOURCE_NAME}" ]]; then
      log_error "Provided GEMINI_API_KEY was not found among API keys in project '${PROJECT_ID}'."
      log_error "Cannot guarantee billing to '${PROJECT_ID}'. Unset GEMINI_API_KEY to provision a managed key in '${PROJECT_ID}'."
      exit 1
    fi

    if api_key_is_restricted_to_gemini "${KEY_RESOURCE_NAME}"; then
      log_verified "Caller-provided API key '${KEY_RESOURCE_NAME}' belongs to '${PROJECT_ID}' and is restricted to generativelanguage.googleapis.com."
    else
      confirm_modification \
        "Restrict caller-provided API key '${KEY_RESOURCE_NAME}' to generativelanguage.googleapis.com" \
        "Resource: ${KEY_RESOURCE_NAME}" \
        "Action 1: Clear existing API restrictions" \
        "Action 2: Set --api-target=service=generativelanguage.googleapis.com"

      gcloud services api-keys update "${KEY_RESOURCE_NAME}" \
        --clear-restrictions \
        --quiet >/dev/null
      gcloud services api-keys update "${KEY_RESOURCE_NAME}" \
        --api-target="service=generativelanguage.googleapis.com" \
        --quiet >/dev/null
      log_modified "Updated API target restriction on '${KEY_RESOURCE_NAME}' to generativelanguage.googleapis.com"
    fi

    EFFECTIVE_API_KEY="${GEMINI_API_KEY}"
  fi

  if ! api_key_is_restricted_to_gemini "${KEY_RESOURCE_NAME}"; then
    log_error "API key '${KEY_RESOURCE_NAME}' failed post-update restriction verification."
    exit 1
  fi

  if [[ -z "${EFFECTIVE_API_KEY}" || "${EFFECTIVE_API_KEY}" =~ [[:space:]] ]]; then
    log_error "Retrieved API key string is empty or contains invalid whitespace."
    exit 1
  fi

  log_verified "API key '${KEY_RESOURCE_NAME}' verified and strictly restricted to generativelanguage.googleapis.com"
}

# ------------------------------------------------------------------------------
# Step 5: Ensure Antigravity CLI (agy) is installed
# ------------------------------------------------------------------------------
step_ensure_agy_installed() {
  log_step 5 "Verify Antigravity CLI (agy) installation"

  AGY_BIN="$(command -v agy || true)"
  if [[ -z "${AGY_BIN}" && -x "${HOME}/.local/bin/agy" ]]; then
    AGY_BIN="${HOME}/.local/bin/agy"
  fi

  if [[ -n "${AGY_BIN}" ]]; then
    local agy_ver
    agy_ver="$("${AGY_BIN}" --version 2>/dev/null | head -n 1 || true)"
    if [[ -n "${agy_ver}" ]]; then
      log_verified "Antigravity CLI found at '${AGY_BIN}' (${agy_ver})"
    else
      log_verified "Antigravity CLI found at '${AGY_BIN}'"
    fi
    return 0
  fi

  if [[ "${SKIP_INSTALL}" == "true" ]]; then
    log_info "Antigravity CLI ('agy') not found in PATH (--skip-install set)."
    log_info "Install manually when ready: curl -fsSL ${GEMINI_INSTALL_URL} | bash"
    return 0
  fi

  confirm_modification \
    "Install Antigravity CLI (agy)" \
    "Installer URL: ${GEMINI_INSTALL_URL}" \
    "Target binary: ${HOME}/.local/bin/agy" \
    "Command:       curl -fsSL ${GEMINI_INSTALL_URL} | bash"

  curl -fsSL "${GEMINI_INSTALL_URL}" | bash

  AGY_BIN="$(command -v agy || true)"
  if [[ -z "${AGY_BIN}" && -x "${HOME}/.local/bin/agy" ]]; then
    AGY_BIN="${HOME}/.local/bin/agy"
  fi

  if [[ -z "${AGY_BIN}" ]]; then
    log_error "Antigravity CLI installation completed but 'agy' binary was not found in PATH or ~/.local/bin/agy."
    exit 1
  fi
  log_modified "Installed Antigravity CLI at '${AGY_BIN}'"
}

# ------------------------------------------------------------------------------
# Step 6: Configure ~/.gemini/antigravity-cli/settings.json
# ------------------------------------------------------------------------------
step_configure_agy_settings() {
  log_step 6 "Configure Antigravity CLI settings.json"

  local settings_dir
  settings_dir="$(dirname "${AGY_SETTINGS_FILE}")"
  mkdir -p "${settings_dir}"
  chmod 700 "${settings_dir}"

  local current_json="{}"
  if [[ -f "${AGY_SETTINGS_FILE}" ]]; then
    if [[ -s "${AGY_SETTINGS_FILE}" ]]; then
      if ! jq empty "${AGY_SETTINGS_FILE}" >/dev/null 2>&1; then
        log_error "Existing settings file '${AGY_SETTINGS_FILE}' contains invalid JSON. Refusing to overwrite."
        exit 1
      fi
      current_json="$(cat "${AGY_SETTINGS_FILE}")"
    fi
  fi

  local current_provider
  current_provider="$(printf '%s' "${current_json}" | jq -r '.modelProvider // ""')"

  if [[ "${current_provider}" == "gemini" ]]; then
    log_unchanged "'${AGY_SETTINGS_FILE}' already has modelProvider=\"gemini\"."
  else
    confirm_modification \
      "Set modelProvider=\"gemini\" in '${AGY_SETTINGS_FILE}'" \
      "Target file:   ${AGY_SETTINGS_FILE}" \
      "Previous:      modelProvider=${current_provider:-<unset>}" \
      "New:           modelProvider=\"gemini\" (all other keys preserved)"

    local tmp_settings
    tmp_settings="$(mktemp "${settings_dir}/settings.json.XXXXXX")"
    printf '%s' "${current_json}" | jq '.modelProvider = "gemini"' > "${tmp_settings}"
    chmod 600 "${tmp_settings}"
    mv "${tmp_settings}" "${AGY_SETTINGS_FILE}"
    log_modified "Configured modelProvider=\"gemini\" in '${AGY_SETTINGS_FILE}'"
  fi

  if [[ -n "${AGY_ADC_AUTH:-}" ]]; then
    log_info "Note: AGY_ADC_AUTH is currently set in your environment. Unset it ('unset AGY_ADC_AUTH') when using GEMINI_API_KEY."
  fi
}

# ------------------------------------------------------------------------------
# Step 7: Persist GEMINI_API_KEY securely & wire shell profile
# ------------------------------------------------------------------------------
extract_marker_block() {
  local file_path="$1"
  awk -v begin="${MARKER_BEGIN}" -v end="${MARKER_END}" '
    $0 == begin { in_block = 1 }
    in_block { print }
    $0 == end { in_block = 0 }
  ' "${file_path}"
}

replace_marker_block() {
  local target_file="$1"
  local block_file="$2"
  local out_file="$3"
  awk -v begin="${MARKER_BEGIN}" -v end="${MARKER_END}" '
    NR == FNR {
      block = (block == "" ? $0 : block ORS $0)
      next
    }
    $0 == begin {
      print block
      skip = 1
      next
    }
    skip && $0 == end {
      skip = 0
      next
    }
    !skip { print }
  ' "${block_file}" "${target_file}" > "${out_file}"
}

remove_marker_block() {
  local target_file="$1"
  local out_file="$2"
  awk -v begin="${MARKER_BEGIN}" -v end="${MARKER_END}" '
    $0 == begin {
      skip = 1
      next
    }
    skip && $0 == end {
      skip = 0
      next
    }
    !skip { print }
  ' "${target_file}" > "${out_file}"
}

step_persist_env_and_profile() {
  log_step 7 "Persist GEMINI_API_KEY (0600) and configure shell profile"
  set +x

  local env_dir
  env_dir="$(dirname "${AGY_ENV_FILE}")"
  mkdir -p "${env_dir}"
  chmod 700 "${env_dir}"

  local quoted_key
  quoted_key="$(shell_quote "${EFFECTIVE_API_KEY}")"

  local expected_env_content
  expected_env_content="$(cat <<EOF
# Managed by agy.sh — GCP-billed Gemini API key for Antigravity CLI
# Project:  ${PROJECT_ID}
# Resource: ${KEY_RESOURCE_NAME}
export GEMINI_API_KEY=${quoted_key}
EOF
)"
  unset quoted_key

  local env_matches="false"
  if [[ -f "${AGY_ENV_FILE}" ]]; then
    local existing_env_content
    existing_env_content="$(cat "${AGY_ENV_FILE}")"
    if [[ "${existing_env_content}" == "${expected_env_content}" ]]; then
      env_matches="true"
    fi
    unset existing_env_content
  fi

  if [[ "${env_matches}" == "true" ]]; then
    chmod 600 "${AGY_ENV_FILE}"
    log_unchanged "Environment file '${AGY_ENV_FILE}' is already up to date (mode 0600)."
  else
    confirm_modification \
      "Write GEMINI_API_KEY to '${AGY_ENV_FILE}' (mode 0600)" \
      "Target file: ${AGY_ENV_FILE}" \
      "Permissions: 0600 (owner read/write only)" \
      "GCP Project: ${PROJECT_ID}" \
      "Key resource: ${KEY_RESOURCE_NAME}"

    local tmp_env
    tmp_env="$(mktemp "${env_dir}/gemini-api-key.env.XXXXXX")"
    printf '%s\n' "${expected_env_content}" > "${tmp_env}"
    chmod 600 "${tmp_env}"
    mv "${tmp_env}" "${AGY_ENV_FILE}"
    log_modified "Wrote GEMINI_API_KEY environment file '${AGY_ENV_FILE}' (0600)"
  fi
  unset expected_env_content

  if [[ "${NO_SHELL_PROFILE}" == "true" ]]; then
    log_info "Skipping shell profile update (--no-shell-profile set)."
    return 0
  fi

  resolve_shell_profile

  local source_expr
  if [[ "${AGY_ENV_FILE}" == "${DEFAULT_AGY_ENV_FILE}" ]]; then
    source_expr="\"\$HOME/.config/agy/gemini-api-key.env\""
  else
    source_expr="$(shell_quote "${AGY_ENV_FILE}")"
  fi

  local expected_block
  expected_block="$(printf '%s\n[ -f %s ] && . %s\n%s' \
    "${MARKER_BEGIN}" "${source_expr}" "${source_expr}" "${MARKER_END}")"

  local profile_dir
  profile_dir="$(dirname "${SHELL_PROFILE}")"
  mkdir -p "${profile_dir}"

  if [[ -f "${SHELL_PROFILE}" ]] && grep -Fqx -- "${MARKER_BEGIN}" "${SHELL_PROFILE}"; then
    local existing_block
    existing_block="$(extract_marker_block "${SHELL_PROFILE}")"
    if [[ "${existing_block}" == "${expected_block}" ]]; then
      log_unchanged "Shell profile '${SHELL_PROFILE}' already loads '${AGY_ENV_FILE}'."
      return 0
    fi

    confirm_modification \
      "Update Antigravity CLI env hook in '${SHELL_PROFILE}'" \
      "Target file: ${SHELL_PROFILE}" \
      "Action:      Replace existing '${MARKER_BEGIN}' block"

    local block_file
    local tmp_profile
    block_file="$(mktemp "${profile_dir}/agy-block.XXXXXX")"
    tmp_profile="$(mktemp "${profile_dir}/profile.XXXXXX")"
    printf '%s\n' "${expected_block}" > "${block_file}"
    replace_marker_block "${SHELL_PROFILE}" "${block_file}" "${tmp_profile}"
    rm -f "${block_file}"
    mv "${tmp_profile}" "${SHELL_PROFILE}"
    log_modified "Updated Antigravity CLI env hook in '${SHELL_PROFILE}'"
  else
    confirm_modification \
      "Append Antigravity CLI env hook to '${SHELL_PROFILE}'" \
      "Target file: ${SHELL_PROFILE}" \
      "Action:      Source '${AGY_ENV_FILE}' on shell startup"

    local tmp_profile
    tmp_profile="$(mktemp "${profile_dir}/profile.XXXXXX")"
    if [[ -f "${SHELL_PROFILE}" ]]; then
      cp "${SHELL_PROFILE}" "${tmp_profile}"
      if [[ -s "${tmp_profile}" ]]; then
        printf '\n' >> "${tmp_profile}"
      fi
    fi
    printf '%s\n' "${expected_block}" >> "${tmp_profile}"
    mv "${tmp_profile}" "${SHELL_PROFILE}"
    log_modified "Added Antigravity CLI env hook to '${SHELL_PROFILE}'"
  fi
}

# ------------------------------------------------------------------------------
# Step 8: Verify Gemini Developer API access & print summary
# ------------------------------------------------------------------------------
step_verify_and_summarize() {
  log_step 8 "Verify Gemini Developer API key and print summary"
  set +x

  if [[ "${SKIP_VERIFY}" == "true" ]]; then
    log_info "Skipping live Gemini Developer API verification (--skip-verify set)."
  else
    local attempt=1
    local max_attempts=4
    local response=""
    local verified="false"

    while [[ "${attempt}" -le "${max_attempts}" ]]; do
      if response="$(printf 'header = "x-goog-api-key: %s"\n' "${EFFECTIVE_API_KEY}" | \
        curl -fsS --max-time 15 -K - "${GEMINI_MODELS_TEST_URL}" 2>/dev/null)"; then
        if printf '%s' "${response}" | jq -e '.models | length > 0' >/dev/null 2>&1; then
          verified="true"
          break
        fi
      fi

      if [[ "${attempt}" -lt "${max_attempts}" ]]; then
        log_info "API key verification attempt ${attempt}/${max_attempts} did not succeed yet; retrying in 5s for key propagation..."
        sleep 5
      fi
      attempt=$((attempt + 1))
    done

    if [[ "${verified}" != "true" ]]; then
      unset EFFECTIVE_API_KEY
      log_error "Gemini Developer API key verification failed against '${GEMINI_MODELS_TEST_URL}'."
      log_error "Confirm billing is active on '${PROJECT_ID}', generativelanguage.googleapis.com is enabled, and key propagation has completed."
      exit 1
    fi
    log_verified "Gemini Developer API key accepted by generativelanguage.googleapis.com (billed to '${PROJECT_ID}')"
  fi

  unset EFFECTIVE_API_KEY

  print_modifications_summary

  printf '\n==============================================================================\n'
  printf 'Setup summary\n'
  printf '==============================================================================\n'
  printf '  GCP Project:      %s\n' "${PROJECT_ID}"
  printf '  Billing Account:  %s\n' "${BILLING_ACCOUNT_NAME:-enabled}"
  printf '  API Key Resource: %s\n' "${KEY_RESOURCE_NAME}"
  printf '  API Restriction:  generativelanguage.googleapis.com only\n'
  printf '  CLI Settings:     %s (modelProvider="gemini")\n' "${AGY_SETTINGS_FILE}"
  printf '  Env File (0600):  %s\n' "${AGY_ENV_FILE}"
  if [[ "${NO_SHELL_PROFILE}" == "false" ]]; then
    printf '  Shell Profile:    %s\n' "${SHELL_PROFILE}"
  else
    printf '  Shell Profile:    (not modified; --no-shell-profile)\n'
  fi

  printf '\nNext steps:\n'
  printf '  1. Load the key into your current shell:\n'
  printf '       source %s\n' "$(shell_quote "${AGY_ENV_FILE}")"
  printf '  2. Launch Antigravity CLI:\n'
  printf '       agy\n'
  printf '  3. To revert back to Google Account sign-in later:\n'
  printf '       ./agy.sh --revert\n\n'
}

# ------------------------------------------------------------------------------
# Revert Mode (--revert)
# ------------------------------------------------------------------------------
run_revert() {
  TOTAL_STEPS=3

  if ! command -v jq >/dev/null 2>&1 || ! command -v awk >/dev/null 2>&1; then
    log_error "Required tools 'jq' and 'awk' must be installed to run --revert."
    exit 1
  fi

  guard_env_file_outside_repo

  log_step 1 "Remove modelProvider from Antigravity CLI settings.json"
  if [[ -f "${AGY_SETTINGS_FILE}" && -s "${AGY_SETTINGS_FILE}" ]]; then
    if ! jq empty "${AGY_SETTINGS_FILE}" >/dev/null 2>&1; then
      log_error "Settings file '${AGY_SETTINGS_FILE}' contains invalid JSON. Refusing to modify."
      exit 1
    fi
    if jq -e 'has("modelProvider")' "${AGY_SETTINGS_FILE}" >/dev/null 2>&1; then
      confirm_modification \
        "Remove modelProvider from '${AGY_SETTINGS_FILE}'" \
        "Target file: ${AGY_SETTINGS_FILE}" \
        "Action:      Delete .modelProvider key (preserve all other settings)"

      local settings_dir
      settings_dir="$(dirname "${AGY_SETTINGS_FILE}")"
      local tmp_settings
      tmp_settings="$(mktemp "${settings_dir}/settings.json.XXXXXX")"
      jq 'del(.modelProvider)' "${AGY_SETTINGS_FILE}" > "${tmp_settings}"
      chmod 600 "${tmp_settings}"
      mv "${tmp_settings}" "${AGY_SETTINGS_FILE}"
      log_modified "Removed modelProvider from '${AGY_SETTINGS_FILE}'"
    else
      log_unchanged "'${AGY_SETTINGS_FILE}' does not define modelProvider."
    fi
  else
    log_unchanged "Settings file '${AGY_SETTINGS_FILE}' does not exist."
  fi

  log_step 2 "Remove managed GEMINI_API_KEY environment file"
  if [[ -f "${AGY_ENV_FILE}" ]]; then
    confirm_modification \
      "Delete managed environment file '${AGY_ENV_FILE}'" \
      "Target file: ${AGY_ENV_FILE}"

    rm -f "${AGY_ENV_FILE}"
    log_modified "Removed environment file '${AGY_ENV_FILE}'"
  else
    log_unchanged "Environment file '${AGY_ENV_FILE}' does not exist."
  fi

  log_step 3 "Remove shell profile hook"
  if [[ "${NO_SHELL_PROFILE}" == "true" ]]; then
    log_info "Skipping shell profile cleanup (--no-shell-profile set)."
  else
    resolve_shell_profile
    if [[ -f "${SHELL_PROFILE}" ]] && grep -Fqx -- "${MARKER_BEGIN}" "${SHELL_PROFILE}"; then
      confirm_modification \
        "Remove Antigravity CLI env hook from '${SHELL_PROFILE}'" \
        "Target file: ${SHELL_PROFILE}" \
        "Action:      Delete '${MARKER_BEGIN}' ... '${MARKER_END}' block"

      local profile_dir
      profile_dir="$(dirname "${SHELL_PROFILE}")"
      local tmp_profile
      tmp_profile="$(mktemp "${profile_dir}/profile.XXXXXX")"
      remove_marker_block "${SHELL_PROFILE}" "${tmp_profile}"
      mv "${tmp_profile}" "${SHELL_PROFILE}"
      log_modified "Removed Antigravity CLI env hook from '${SHELL_PROFILE}'"
    else
      log_unchanged "No Antigravity CLI env hook found in '${SHELL_PROFILE}'."
    fi
  fi

  print_modifications_summary

  printf '\nNext steps:\n'
  printf '  Clear GEMINI_API_KEY in any open terminals before running agy:\n'
  printf '    unset GEMINI_API_KEY\n'
  printf '    agy\n\n'
}

# ------------------------------------------------------------------------------
# Main
# ------------------------------------------------------------------------------
main() {
  parse_args "$@"

  if [[ "${REVERT_MODE}" == "true" ]]; then
    run_revert
    return 0
  fi

  step_preflight_and_project
  step_ensure_billing
  step_enable_apis
  step_configure_api_key
  step_ensure_agy_installed
  step_configure_agy_settings
  step_persist_env_and_profile
  step_verify_and_summarize
}

main "$@"
