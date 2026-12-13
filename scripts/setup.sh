#!/usr/bin/env bash
# =============================================================
# setup.sh: menu-driven assistant to install and use backup.sh
#           without editing files by hand
# Project:  small-business-backup-aws
# Usage:    sudo ./setup.sh   (in the same folder as backup.sh)
# =============================================================

# No "set -e": whiptail returns an error when you press Cancel and we don't want the script to stop
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="${SCRIPT_DIR}/backup.conf"
BACKUP="${SCRIPT_DIR}/backup.sh"
CRON="/etc/cron.d/backup-aws"
TITLE="small-business-backup-aws"

# backup.sh must be executable (downloads sometimes lose the x permission)
[ -f "$BACKUP" ] && [ ! -x "$BACKUP" ] && chmod +x "$BACKUP" 2>/dev/null

# ---------- Screen helpers ----------

# whiptail is the program that draws the menus (the same one the Debian installer uses)
if ! command -v whiptail > /dev/null; then
  echo "'whiptail' is missing. Install it with: apt install whiptail" >&2
  exit 1
fi

# Message with an OK button
notice() { whiptail --title "$TITLE" --msgbox "$1" 0 0; }

# Yes/no question: returns 0 for yes
ask() { whiptail --title "$TITLE" --yesno "$1" 0 0; }

# Ask for text. $1 = question, $2 = default value. Prints the answer.
prompt() { whiptail --title "$TITLE" --inputbox "$1" 0 70 "${2:-}" 3>&1 1>&2 2>&3; }

# Run a command, show its output and wait for Enter
run() {
  clear
  echo "\$ $*"
  echo
  "$@"
  local code=$?
  echo
  if [ $code -eq 0 ]; then echo "Finished successfully."; else echo "Finished with errors (exit code $code)."; fi
  read -rp "Press Enter to go back to the menu..." _
  return $code
}

# Read a value from backup.conf (if it exists) to use as the default.
# $1 = variable, $2 = fallback value. For lists (BACKUP_PATHS) it returns every item.
current_value() {
  local v=""
  [ -f "$CONFIG" ] && v=$( source "$CONFIG" 2>/dev/null; eval "echo \"\${$1[*]:-}\"" )
  echo "${v:-${2:-}}"
}

# Load backup.conf and export what restic and aws need (same as backup.sh)
load_config() {
  if [ ! -f "$CONFIG" ]; then
    notice "There is no configuration yet. Use \"Configure\" first."
    return 1
  fi
  source "$CONFIG"
  export RESTIC_REPOSITORY="$RESTIC_REPO" RESTIC_PASSWORD_FILE
  export AWS_PROFILE="$AWS_PROFILE_NAME" AWS_DEFAULT_REGION="$AWS_REGION"
}

# Ask for the admin profile and check that it exists for THIS user (root uses /root/.aws)
ask_admin_profile() {
  local p
  p=$(prompt "$1\n\nIt must be configured for $(whoami) (in ~/.aws). Existing profiles: $(aws configure list-profiles 2>/dev/null | tr '\n' ' ')" "admin") || return 1
  if ! aws configure list-profiles 2>/dev/null | grep -qx "$p"; then
    notice "The profile \"$p\" doesn't exist for $(whoami).\n\nCreate it in another terminal, as $(whoami):\n\n  aws configure --profile $p\n\nwith the access key of your admin IAM user (IAM -> Users -> your user -> Security credentials), then try this step again." > /dev/tty  # this runs inside $(...): draw on the terminal, not in the captured output
    return 1
  fi
  echo "$p"
}

needs_root() {
  if [ "$(id -u)" -ne 0 ]; then
    notice "This step needs root. Open the assistant again with: sudo $0"
    return 1
  fi
}

# ---------- 1. Requirements ----------

requirements() {
  local report="" missing=()
  for p in restic aws; do
    if command -v "$p" > /dev/null; then
      report+="[OK] $p: $("$p" --version 2>&1 | head -1)\n"
    else
      report+="[MISSING] $p: not installed\n"
      missing+=("$p")
    fi
  done
  [ -f "$BACKUP" ] && report+="[OK] backup.sh in $SCRIPT_DIR\n" || report+="[MISSING] backup.sh not found next to this assistant\n"
  [ -f "$CONFIG" ] && report+="[OK] backup.conf created\n" || report+="[--] backup.conf doesn't exist yet (Configure step)\n"

  if [ ${#missing[@]} -eq 0 ]; then
    notice "$(echo -e "$report")\nAll set."
    return
  fi
  if ask "$(echo -e "$report")\nInstall what's missing? (apt first; if the package isn't there, the official download)"; then
    needs_root || return
    run install_missing "${missing[@]}"
  fi
}

# Install each missing program: from apt if the package exists, otherwise from the official site
install_missing() {
  apt-get update -qq || true
  local p
  for p in "$@"; do
    local pkg="$p"; [ "$p" = aws ] && pkg=awscli
    echo "== $p"
    if apt-get install -y "$pkg"; then continue; fi
    echo "'$pkg' is not in apt. Downloading the official version..."
    case "$p" in
      restic) install_restic_official || return 1 ;;
      aws)    install_aws_official || return 1 ;;
    esac
  done
}

# restic: official binary from GitHub (https://github.com/restic/restic/releases)
install_restic_official() {
  local arch ver
  case "$(uname -m)" in
    x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; armv7l) arch=arm ;;
    *) echo "Unknown CPU $(uname -m): install restic by hand"; return 1 ;;
  esac
  apt-get install -y curl bzip2 > /dev/null
  ver=$(curl -fsSL https://api.github.com/repos/restic/restic/releases/latest 2>/dev/null | grep -m1 '"tag_name"' | cut -d'"' -f4)
  ver=${ver#v}
  # If GitHub's API doesn't answer (rate limit, proxy...), use a version known to work with this project
  [ -n "$ver" ] || ver=0.18.0
  curl -fsSL "https://github.com/restic/restic/releases/download/v${ver}/restic_${ver}_linux_${arch}.bz2" \
    | bunzip2 > /usr/local/bin/restic && chmod +x /usr/local/bin/restic && restic version
}

# AWS CLI v2: official installer (https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html)
install_aws_official() {
  local arch tmp
  case "$(uname -m)" in
    x86_64) arch=x86_64 ;; aarch64) arch=aarch64 ;;
    *) echo "Unknown CPU $(uname -m): install the AWS CLI by hand"; return 1 ;;
  esac
  apt-get install -y curl unzip > /dev/null
  tmp=$(mktemp -d)
  curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-${arch}.zip" -o "$tmp/awscliv2.zip" \
    && unzip -q "$tmp/awscliv2.zip" -d "$tmp" && "$tmp/aws/install" --update && aws --version
  local code=$?
  rm -rf "$tmp"
  return $code
}

# ---------- 2. AWS credentials ----------

credentials() {
  local profile
  profile=$(prompt "AWS CLI profile name for the backup user:" "$(current_value AWS_PROFILE_NAME backup)") || return
  profile=${profile:-backup}

  # CloudFormation doesn't create the access key: offer to create it with the admin profile
  if ! ask "Do you already have an access key for the backup IAM user?\n\n(CloudFormation does NOT create it. Say No and I'll create it with your admin profile.)"; then
    local user admin_profile keys
    user=$(prompt "IAM user name (the UserName of the stack):" "backup") || return
    admin_profile=$(ask_admin_profile "AWS CLI profile with admin permissions (to create the key):") || return
    clear
    echo "Creating an access key for $user..."
    if ! keys=$(aws iam create-access-key --user-name "$user" --profile "$admin_profile" \
                  --query 'AccessKey.[AccessKeyId,SecretAccessKey]' --output text); then
      read -rp "Could not create the key (see the error above). Press Enter..." _
      return
    fi
    # Save the key straight into the profile, without showing it on screen
    aws configure set aws_access_key_id "$(echo "$keys" | cut -f1)" --profile "$profile"
    aws configure set aws_secret_access_key "$(echo "$keys" | cut -f2)" --profile "$profile"
    aws configure set region "$(current_value AWS_REGION eu-south-2)" --profile "$profile"
    echo "Key saved in the \"$profile\" profile (~/.aws/credentials)."
    echo
    echo "Checking which user you are connected as (a new key can take a few seconds to work):"
    sleep 10
    aws sts get-caller-identity --profile "$profile"
    read -rp "It should say \"user/$user\". Press Enter..." _
    return
  fi

  notice "Next you'll be asked for the Access Key ID and Secret Access Key of the backup IAM user (NOT your admin keys), and the region.\n\nThey are saved in ~/.aws/credentials, never in backup.conf."
  clear
  aws configure --profile "$profile"
  echo
  echo "Checking which user you are connected as:"
  aws sts get-caller-identity --profile "$profile"
  read -rp "It should say \"user/...\" with your backup user. Press Enter..." _
}

# ---------- 3. Configure backup.conf ----------

configure() {
  local bucket region repo profile sns class paths daily weekly monthly pass_file

  if ask "Did you create the AWS side with the CloudFormation template?\n\nIf yes, I'll read the bucket and the SNS topic from its Outputs (this needs permission to read the stack: use your admin profile)."; then
    local stack admin_profile stacks menu=()
    admin_profile=$(ask_admin_profile "AWS CLI profile allowed to read the stack:") || return
    region=$(prompt "Region where you created the stack (top-right corner of the console):" "eu-south-2") || return
    # List the stacks in that region so you pick the name instead of typing it
    stacks=$(aws cloudformation list-stacks --region "$region" --profile "$admin_profile" \
      --stack-status-filter CREATE_COMPLETE UPDATE_COMPLETE --query 'StackSummaries[].StackName' --output text 2>&1) \
      || { notice "Could not list the stacks:\n\n$stacks"; return; }
    if [ -z "$stacks" ] || [ "$stacks" = "None" ]; then
      notice "There are no finished stacks in $region.\n\nCheck the region, or wait until the stack shows CREATE_COMPLETE."
      return
    fi
    for st in $stacks; do menu+=("$st" ""); done
    stack=$(whiptail --title "$TITLE" --menu "Which stack did you create for the backup?" 0 0 0 "${menu[@]}" 3>&1 1>&2 2>&3) || return
    # Read one stack Output by its name
    read_output() {
      aws cloudformation describe-stacks --stack-name "$stack" --region "$region" --profile "$admin_profile" \
        --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text
    }
    local error
    if ! error=$(read_output BucketName 2>&1); then notice "Could not read the stack:\n\n$error"; return; fi
    bucket=$(read_output BucketName)
    sns=$(read_output SnsTopicArn)
  fi

  bucket=$(prompt "S3 bucket name:" "${bucket:-}") || return
  region=$(prompt "AWS region (e.g. eu-south-2):" "${region:-$(current_value AWS_REGION eu-south-2)}") || return
  repo="s3:s3.${region}.amazonaws.com/${bucket}/restic"
  repo=$(prompt "restic repository (you usually don't need to change it):" "$repo") || return
  profile=$(prompt "AWS CLI profile of the backup user:" "$(current_value AWS_PROFILE_NAME backup)") || return
  sns=$(prompt "SNS topic ARN for the emails:" "${sns:-$(current_value SNS_TOPIC_ARN)}") || return

  class=$(whiptail --title "$TITLE" --menu "Storage class (for new uploads):" 0 0 0 \
    GLACIER_IR  "Cheap and readable right away (recommended)" \
    STANDARD_IA "More expensive, 30-day minimum" \
    STANDARD    "Most expensive, no minimums" 3>&1 1>&2 2>&3) || return

  paths=$(prompt "Folders to back up, separated by spaces (no spaces inside each path):" \
    "$(current_value BACKUP_PATHS "/mnt/backups/offsite /mnt/backups/host")") || return

  daily=$(prompt "How many daily snapshots to keep?" "$(current_value KEEP_DAILY 7)") || return
  weekly=$(prompt "How many weekly?" "$(current_value KEEP_WEEKLY 4)") || return
  monthly=$(prompt "How many monthly?" "$(current_value KEEP_MONTHLY 6)") || return
  pass_file=$(current_value RESTIC_PASSWORD_FILE /root/.config/restic/password)

  # Check that the folders exist (only a warning: maybe you haven't created them yet)
  local not_found=""
  for c in $paths; do [ -d "$c" ] || not_found+="  $c\n"; done
  [ -n "$not_found" ] && notice "Heads up, these folders don't exist right now:\n\n$not_found\nbackup.sh will send an error email if they still don't exist."

  # Write backup.conf (keeps a copy of the previous one)
  [ -f "$CONFIG" ] && cp "$CONFIG" "${CONFIG}.previous"
  {
    echo "# Generated by setup.sh on $(date '+%F %T'). You can edit it by hand."
    echo "RESTIC_REPO=\"$repo\""
    echo "RESTIC_PASSWORD_FILE=\"$pass_file\""
    echo "S3_STORAGE_CLASS=\"$class\""
    echo "AWS_PROFILE_NAME=\"$profile\""
    echo "AWS_REGION=\"$region\""
    echo "SNS_TOPIC_ARN=\"$sns\""
    echo "BACKUP_PATHS=("
    for c in $paths; do echo "  \"$c\""; done
    echo ")"
    echo "KEEP_DAILY=$daily"
    echo "KEEP_WEEKLY=$weekly"
    echo "KEEP_MONTHLY=$monthly"
  } > "$CONFIG"
  chmod 600 "$CONFIG"
  notice "Saved to $CONFIG\n\n$(cat "$CONFIG")"
}

# ---------- 4. restic password ----------

password() {
  local file
  file=$(current_value RESTIC_PASSWORD_FILE /root/.config/restic/password)
  if [ -s "$file" ]; then
    notice "A password already exists in $file.\n\nI won't change it: if the repository already exists, you would lose access to your backups."
    return
  fi
  ask "I'll create a random password in:\n$file\n\nI'll show it ONCE so you can save it in your password manager. Without it NOTHING can be restored. Continue?" || return
  mkdir -p "$(dirname "$file")"
  ( umask 077; openssl rand -base64 32 > "$file" )
  chmod 600 "$file"
  notice "Repository password (copy it NOW to your password manager):\n\n$(cat "$file")"
}

# ---------- 5-7. Use backup.sh ----------

init_repo()  { run bash "$BACKUP" --init; }
dry_run()    { run bash "$BACKUP" --dry-run; }
backup_now() { ask "I'll make a real backup now and upload it to S3. Continue?" && run bash "$BACKUP"; }

# ---------- 8. Schedule with cron ----------

schedule() {
  needs_root || return
  local current hour min
  current=$( [ -f "$CRON" ] && awk '{printf "%02d:%02d", $2, $1}' "$CRON" || echo "05:30")
  hour=$(prompt "What time should the daily backup run? (HH:MM, 24 h)\nSet it after your local backups." "$current") || return
  if ! [[ "$hour" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then notice "Invalid time: $hour"; return; fi
  min=$((10#${hour#*:})); hour=$((10#${hour%:*}))
  echo "$min $hour * * * root /bin/bash $BACKUP > /dev/null 2>&1" > "$CRON"
  notice "Scheduled every day at $(printf '%02d:%02d' "$hour" "$min").\n\nFile: $CRON\n$(cat "$CRON")"
}

# ---------- 9. List backups ----------

list_snapshots() {
  load_config || return
  run restic snapshots
}

# ---------- 10. Restore ----------

restore() {
  load_config || return
  local list snap path target
  list=$(restic snapshots --compact 2>/dev/null | awk '$1 ~ /^[0-9a-f]{8}$/ {print $1, $2"_"$3}')
  if [ -z "$list" ]; then notice "No backups found (or I can't open the repository)."; return; fi
  # shellcheck disable=SC2086
  snap=$(whiptail --title "$TITLE" --menu "Which backup should I restore?" 0 0 0 latest "The most recent one" $list 3>&1 1>&2 2>&3) || return
  path=$(prompt "What should I restore? A path or pattern (e.g. /mnt/backups/offsite/dump/vzdump-lxc-103-*.tar).\nEmpty = everything." "") || return
  target=$(prompt "Where should I put it? (a new folder; originals are not touched)" "/tmp/restored") || return
  if [ -n "$path" ]; then
    run restic restore "$snap" --target "$target" --include "$path"
  else
    run restic restore "$snap" --target "$target"
  fi
  notice "The files are in $target, with their original path inside.\n\nFor a Proxmox container:\npct restore <new ID> <path to the .tar> --storage local-lvm"
}

# ---------- Main menu ----------

while true; do
  option=$(whiptail --title "$TITLE" --menu "Pick a step. The first time, go in order from 1 to 8." 0 0 0 \
    1 "Check requirements (restic, AWS CLI)" \
    2 "AWS credentials for the backup user" \
    3 "Configure (bucket, folders, retention)" \
    4 "Create the restic password" \
    5 "Create the repository in S3 (first time only)" \
    6 "Test without uploading anything (--dry-run)" \
    7 "Back up now" \
    8 "Schedule the daily backup" \
    9 "List backups" \
    10 "Restore" \
    0 "Exit" 3>&1 1>&2 2>&3) || break
  case "$option" in
    1) requirements ;;
    2) credentials ;;
    3) configure ;;
    4) password ;;
    5) init_repo ;;
    6) dry_run ;;
    7) backup_now ;;
    8) schedule ;;
    9) list_snapshots ;;
    10) restore ;;
    0) break ;;
  esac
done
clear
