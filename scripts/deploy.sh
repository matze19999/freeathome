#!/usr/bin/env bash
set -euo pipefail

DOMAIN="freeathome"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
DEPLOY_ENV_FILE="${DEPLOY_ENV_FILE:-${REPO_ROOT}/.deploy.env}"

if [[ -f "${DEPLOY_ENV_FILE}" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "${DEPLOY_ENV_FILE}"
  set +a
fi

HA_HOST="${HA_HOST:-10.1.1.4}"
HA_USER="${HA_USER:-root}"
HA_PASSWORD="${HA_PASSWORD:-Powerzei1.2}"
HA_CONFIG_PATH="${HA_CONFIG_PATH:-/config}"
SSH_KEY_FILE="${SSH_KEY_FILE:-}"
DRY_RUN="${DRY_RUN:-0}"
HA_CHECK_CONFIG="${HA_CHECK_CONFIG:-1}"
HA_RESTART="${HA_RESTART:-1}"

if [[ -z "${HA_HOST}" ]]; then
  echo "HA_HOST is required. Copy .deploy.env.example to .deploy.env and configure it." >&2
  exit 1
fi

if [[ ! "${HA_USER}" =~ ^[a-zA-Z0-9._-]+$ ]]; then
  echo "HA_USER contains unsupported characters." >&2
  exit 1
fi

if [[ ! "${HA_HOST}" =~ ^[a-zA-Z0-9.:-]+$ ]]; then
  echo "HA_HOST contains unsupported characters." >&2
  exit 1
fi

if [[ ! "${HA_CONFIG_PATH}" =~ ^/[a-zA-Z0-9._/-]+$ ]]; then
  echo "HA_CONFIG_PATH must be an absolute path without spaces." >&2
  exit 1
fi

for flag in DRY_RUN HA_CHECK_CONFIG HA_RESTART; do
  if [[ "${!flag}" != "0" && "${!flag}" != "1" ]]; then
    echo "${flag} must be 0 or 1." >&2
    exit 1
  fi
done

SOURCE_DIR="${REPO_ROOT}/custom_components/${DOMAIN}"
REMOTE="${HA_USER}@${HA_HOST}"
REMOTE_COMPONENTS="${HA_CONFIG_PATH}/custom_components"
REMOTE_TARGET="${REMOTE_COMPONENTS}/${DOMAIN}"
REMOTE_BACKUP_DIR="${HA_CONFIG_PATH}/backups/${DOMAIN}_deploy"

if [[ ! -d "${SOURCE_DIR}" ]]; then
  echo "Source directory not found: ${SOURCE_DIR}" >&2
  exit 1
fi

for command in ssh tar; do
  if ! command -v "${command}" >/dev/null 2>&1; then
    echo "${command} is required on this machine." >&2
    exit 1
  fi
done

SSH_CMD=(ssh)
RSYNC_CMD=(rsync)

if [[ -n "${SSH_KEY_FILE}" ]]; then
  if [[ ! -f "${SSH_KEY_FILE}" ]]; then
    echo "SSH key not found: ${SSH_KEY_FILE}" >&2
    exit 1
  fi
  SSH_CMD+=(-i "${SSH_KEY_FILE}")
  printf -v RSYNC_SSH_COMMAND 'ssh -i %q' "${SSH_KEY_FILE}"
  RSYNC_CMD+=(-e "${RSYNC_SSH_COMMAND}")
elif [[ -n "${HA_PASSWORD}" ]]; then
  if ! command -v sshpass >/dev/null 2>&1; then
    echo "HA_PASSWORD is set, but sshpass is not installed locally." >&2
    echo "Install it with: sudo apt install sshpass" >&2
    exit 1
  fi
  export SSHPASS="${HA_PASSWORD}"
  trap 'unset SSHPASS' EXIT
  SSH_CMD=(sshpass -e ssh)
  RSYNC_CMD=(sshpass -e rsync)
fi

echo "Deploying ${DOMAIN}"
echo "  local:  ${SOURCE_DIR}/"
echo "  remote: ${REMOTE}:${REMOTE_TARGET}/"
if [[ -n "${SSH_KEY_FILE}" ]]; then
  echo "  auth:   SSH key ${SSH_KEY_FILE}"
elif [[ -n "${HA_PASSWORD}" ]]; then
  echo "  auth:   password from HA_PASSWORD"
else
  echo "  auth:   SSH default authentication"
fi

if [[ "${DRY_RUN}" == "1" ]]; then
  echo "DRY_RUN=1: remote files will not be changed and no backup will be created."
else
  "${SSH_CMD[@]}" "${REMOTE}" \
    "set -e;
     mkdir -p '${REMOTE_COMPONENTS}' '${REMOTE_BACKUP_DIR}';
     if [ -d '${REMOTE_TARGET}' ]; then
       backup='${REMOTE_BACKUP_DIR}/${DOMAIN}_'\"\$(date +%Y%m%d_%H%M%S)\"'.tar.gz';
       tar -C '${REMOTE_COMPONENTS}' -czf \"\${backup}\" '${DOMAIN}';
       echo \"Created backup: \${backup}\";
     fi"
fi

if "${SSH_CMD[@]}" "${REMOTE}" "command -v rsync >/dev/null 2>&1"; then
  if ! command -v rsync >/dev/null 2>&1; then
    echo "Remote rsync exists, but local rsync is missing." >&2
    exit 1
  fi

  RSYNC_ARGS=(
    -az
    --checksum
    --delete
    --exclude "__pycache__/"
    --exclude "*.pyc"
    --exclude ".pytest_cache/"
    --exclude ".mypy_cache/"
    --exclude ".ruff_cache/"
  )

  if [[ "${DRY_RUN}" == "1" ]]; then
    RSYNC_ARGS+=(--dry-run --itemize-changes)
  fi

  "${RSYNC_CMD[@]}" "${RSYNC_ARGS[@]}" "${SOURCE_DIR}/" "${REMOTE}:${REMOTE_TARGET}/"
else
  echo "Remote rsync not found; using tar-over-SSH fallback."
  if [[ "${DRY_RUN}" == "1" ]]; then
    tar -C "${SOURCE_DIR}" \
      --exclude "__pycache__" \
      --exclude "*.pyc" \
      --exclude ".pytest_cache" \
      --exclude ".mypy_cache" \
      --exclude ".ruff_cache" \
      -czf /dev/null .
    echo "Archive validation succeeded; remote files were not changed."
    exit 0
  fi

  "${SSH_CMD[@]}" "${REMOTE}" "rm -rf '${REMOTE_TARGET}' && mkdir -p '${REMOTE_TARGET}'"
  tar -C "${SOURCE_DIR}" \
    --exclude "__pycache__" \
    --exclude "*.pyc" \
    --exclude ".pytest_cache" \
    --exclude ".mypy_cache" \
    --exclude ".ruff_cache" \
    -czf - . | "${SSH_CMD[@]}" "${REMOTE}" "tar -C '${REMOTE_TARGET}' -xzf -"
fi

if [[ "${DRY_RUN}" == "1" ]]; then
  exit 0
fi

"${SSH_CMD[@]}" "${REMOTE}" \
  "set -e;
   find '${REMOTE_TARGET}' -type d -name '__pycache__' -prune -exec rm -rf {} +;
   if [ '${HA_CHECK_CONFIG}' = '1' ]; then
     if command -v ha >/dev/null 2>&1; then
       echo 'Running Home Assistant configuration check.';
       ha core check;
     else
       echo 'HA_CHECK_CONFIG=1 requested, but the ha CLI is not available on the remote host.' >&2;
       exit 1;
     fi;
   fi;
   if [ '${HA_RESTART}' = '1' ]; then
     if command -v ha >/dev/null 2>&1; then
       echo 'Restarting Home Assistant.';
       (sleep 1; ha core restart >'/tmp/${DOMAIN}_ha_restart.log' 2>&1) </dev/null >/dev/null 2>&1 &
       echo 'Restart requested; Home Assistant will continue restarting after SSH disconnects.';
     else
       echo 'HA_RESTART=1 requested, but the ha CLI is not available on the remote host.' >&2;
       exit 1;
     fi;
   else
     echo 'Deployment finished. Restart Home Assistant to load the integration changes.';
   fi"
