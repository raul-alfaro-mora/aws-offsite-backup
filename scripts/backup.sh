#!/usr/bin/env bash
# =============================================================
# backup.sh: encrypted, deduplicated offsite backup to AWS S3
#            (restic + email alert with SNS)
# Project:   small-business-backup-aws
# Usage:     ./backup.sh [--dry-run] [--init] [--help]
# =============================================================

# Stop on any error, unset variable or failure inside a pipe
set -euo pipefail

# By default the script does real work; --dry-run switches to simulation
DRY_RUN=false
INIT=false

# Shows how to use the script
show_help() {
  cat <<'HELP'
Usage: backup.sh [options]

  --dry-run   Simulate: show what would happen, without uploading, deleting or sending anything
  --init      Create the restic repository in S3 (first time only) and exit
  --help      Show this help
HELP
}

# Go through the arguments passed to the script
for arg in "$@"; do
  case "$arg" in
    --dry-run)  DRY_RUN=true ;;
    --init)     INIT=true ;;
    --help|-h)  show_help; exit 0 ;;
    *)          echo "Unknown option: $arg" >&2; show_help; exit 1 ;;
  esac
done

# ---------- Configuration and requirements ----------

# Folder where this script lives, to find backup.conf next to it
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="${SCRIPT_DIR}/backup.conf"

# If backup.conf doesn't exist, warn and exit
if [ ! -f "$CONFIG" ]; then
  echo "ERROR: $CONFIG not found" >&2
  echo "Copy backup.conf.example to backup.conf and fill it in." >&2
  exit 1
fi

# Load the variables in backup.conf as if they were written here
source "$CONFIG"

# Check that the required variables exist and are not empty
for var in RESTIC_REPO RESTIC_PASSWORD_FILE AWS_PROFILE_NAME AWS_REGION SNS_TOPIC_ARN \
           KEEP_DAILY KEEP_WEEKLY KEEP_MONTHLY; do
  if [ -z "${!var:-}" ]; then
    echo "ERROR: variable $var is missing in $CONFIG" >&2
    exit 1
  fi
done

# BACKUP_PATHS is a list: check that it exists and has at least one folder
if [ -z "${BACKUP_PATHS+x}" ] || [ "${#BACKUP_PATHS[@]}" -eq 0 ]; then
  echo "ERROR: BACKUP_PATHS is empty in $CONFIG" >&2
  exit 1
fi

# Check that the programs it needs are installed
for program in restic aws; do
  if ! command -v "$program" > /dev/null; then
    echo "ERROR: '$program' not found. Install it first." >&2
    exit 1
  fi
done

# The repository password lives in a separate file (chmod 600)
if [ ! -r "$RESTIC_PASSWORD_FILE" ]; then
  echo "ERROR: can't read the password file $RESTIC_PASSWORD_FILE" >&2
  exit 1
fi

# restic and aws read these environment variables: which repository, which password,
# which profile from ~/.aws/credentials and which region to use
export RESTIC_REPOSITORY="$RESTIC_REPO"
export RESTIC_PASSWORD_FILE
export AWS_PROFILE="$AWS_PROFILE_NAME"
export AWS_DEFAULT_REGION="$AWS_REGION"

# Storage class for the data (restic keeps its metadata in STANDARD)
S3_OPTIONS=(-o "s3.storage-class=${S3_STORAGE_CLASS:-STANDARD}")

# First time only: create the repository and exit
if [ "$INIT" = true ]; then
  restic init "${S3_OPTIONS[@]}"
  echo "Repository created. Save the password in $RESTIC_PASSWORD_FILE in your password manager."
  exit 0
fi

# ---------- Dated log ----------

# Log folder: the one in backup.conf if set, otherwise scripts/logs
LOG_DIR="${LOG_DIR:-${SCRIPT_DIR}/logs}"
mkdir -p "$LOG_DIR"
LOG="${LOG_DIR}/backup-$(date +%Y-%m-%d_%H%M%S).log"

# From here on, everything printed goes to the screen AND to the log
exec > >(tee -a "$LOG") 2>&1
echo "Start: $(date '+%Y-%m-%d %H:%M:%S') on $(hostname)"
echo "Log:   $LOG"

# ---------- Email alert (SNS) ----------

# Summary added to the email (filled in after the backup)
SUMMARY=""

# Send the alert; in simulation it only shows what it would send
send_alert() {
  local status="$1" detail="$2"
  local subject="Backup ${status} - $(hostname) - $(date +%Y-%m-%d)"
  local message
  message="Status:   ${status}
Host:     $(hostname)
Date:     $(date '+%Y-%m-%d %H:%M:%S')
Duration: ${SECONDS} s
Folders:  ${BACKUP_PATHS[*]}
${detail}
${SUMMARY}
Log:      ${LOG}"

  if [ "$DRY_RUN" = true ]; then
    echo "--- [DRY RUN] This email would be sent ---"
    echo "Subject: $subject"
    echo "$message"
    return
  fi

  # If sending fails, note it in the log but don't break the script
  if ! aws sns publish --topic-arn "$SNS_TOPIC_ARN" \
       --subject "$subject" --message "$message" > /dev/null; then
    echo "WARNING: could not send the email through SNS" >&2
  fi
}

# If the script stops because of an unexpected error, send an alert too
trap 'send_alert ERROR "Unexpected failure at line $LINENO"' ERR

# Say which mode it is running in
if [ "$DRY_RUN" = true ]; then
  echo "Mode: DRY RUN (nothing is uploaded, deleted or sent)"
else
  echo "Mode: REAL"
fi

# Summary of the loaded configuration
echo "Repository: $RESTIC_REPO"
echo "Profile:    $AWS_PROFILE_NAME ($AWS_REGION)"
echo "Folders:    ${BACKUP_PATHS[*]}"
echo "Retention:  ${KEEP_DAILY} daily, ${KEEP_WEEKLY} weekly, ${KEEP_MONTHLY} monthly"

# ---------- Check the repository ----------

# If it can't be opened (doesn't exist, wrong password, no permissions...), error
if ! restic cat config > /dev/null; then
  echo "ERROR: can't open the repository. Did you create it with --init?" >&2
  send_alert ERROR "Could not open the restic repository."
  exit 1
fi

# ---------- Backup ----------

# List of failures, and list of folders that do exist
FAILURES=()
EXISTING=()

for folder in "${BACKUP_PATHS[@]}"; do
  # If the folder doesn't exist, record it as a failure and move on
  if [ ! -d "$folder" ]; then
    echo "ERROR: folder $folder does not exist" >&2
    FAILURES+=("$folder does not exist")
    continue
  fi
  EXISTING+=("$folder")
done

# Backup options; in simulation restic's own --dry-run is added
BACKUP_OPTIONS=(--tag auto "${S3_OPTIONS[@]}")
FORGET_OPTIONS=(--keep-daily "$KEEP_DAILY" --keep-weekly "$KEEP_WEEKLY"
                --keep-monthly "$KEEP_MONTHLY" --prune)
if [ "$DRY_RUN" = true ]; then
  BACKUP_OPTIONS+=(--dry-run)
  FORGET_OPTIONS+=(--dry-run)
fi

# Temporary copy of restic's output, to put the summary in the email
OUTPUT="$(mktemp)"

if [ "${#EXISTING[@]}" -gt 0 ]; then
  echo "== Backing up: ${EXISTING[*]}"
  # One snapshot with every folder; restic only uploads what changed
  if restic backup "${EXISTING[@]}" "${BACKUP_OPTIONS[@]}" | tee "$OUTPUT"; then
    # restic's line with what was really uploaded (the new data)
    SUMMARY="$(grep -E 'Added to the repo|would add' "$OUTPUT" || true)"

    # ---------- Retention: delete old snapshots ----------
    echo "== Retention (forget + prune)"
    if ! restic forget "${FORGET_OPTIONS[@]}"; then
      FAILURES+=("cleanup failed (forget/prune)")
    fi
  else
    # Exit code 3 = backup done, but some files could not be read
    FAILURES+=("restic backup finished with errors (exit code ${PIPESTATUS[0]})")
  fi
fi
rm -f "$OUTPUT"

# ---------- Final result and alert ----------

# OK if nothing failed, ERROR if something did
if [ "${#FAILURES[@]}" -eq 0 ]; then
  echo "Result: OK"
  send_alert OK "Everything backed up without errors."
else
  echo "Result: ERROR: $(printf '%s; ' "${FAILURES[@]}")" >&2
  send_alert ERROR "Failures: $(printf '%s; ' "${FAILURES[@]}")"
  exit 1
fi
