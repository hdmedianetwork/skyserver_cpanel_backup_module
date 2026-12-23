#!/bin/bash
# Shared S3 helper functions. Source this file from other scripts:
#   source "$(dirname "$0")/s3-lib.sh"
set -euo pipefail

# cron runs these scripts with a bare PATH — typically /sbin:/bin:/usr/sbin:
# /usr/bin — which contains none of cPanel's own binaries. A missing whmapi1
# is not a visible error, it is an empty account list: backup-all.sh died at
# its first command substitution without writing a reason, and every restore
# was recorded as "unknown user" and then thrown away. Every script in this
# module sources this file, so the path is fixed here rather than in each of
# them.
for _sky_dir in /usr/local/cpanel/bin /usr/local/cpanel/scripts /usr/local/bin /usr/local/sbin; do
  case ":$PATH:" in
    *":$_sky_dir:"*) ;;
    *) if [ -d "$_sky_dir" ]; then PATH="$_sky_dir:$PATH"; fi ;;
  esac
done
unset _sky_dir
export PATH

# whmapi1's JSON reply, and nothing else, on stdout.
#
# Two things used to get mixed into it. Started from the WHM panel, these
# scripts inherit the CGI environment cpsrvd gave the page, and whmapi1 run
# inside that behaves like part of a web request rather than a command; and
# its warnings went into the same capture as the reply when stderr was
# folded in. Either one leaves jq looking at something that is not JSON,
# and "could not parse" reads exactly like "WHM said no". So it runs with a
# clean environment, its stderr is kept apart (and printed if it fails), and
# anything before the opening brace is dropped.
sky_whmapi() { # <function> [key=value...]
  local out err rc
  err="$(mktemp)"
  out="$(env -i PATH="$PATH" HOME=/root LANG=C whmapi1 "$@" --output=json 2>"$err")"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    cat "$err" >&2
    rm -f "$err"
    return "$rc"
  fi
  rm -f "$err"
  printf '%s\n' "$out" | sed -n '/^[[:space:]]*{/,$p'
}

# Checked up front so a run fails with the reason in hand, rather than dying
# halfway through on a command substitution that set -e turns into silence.
sky_require_tools() { # <command>...
  local missing=() t
  for t in "$@"; do
    command -v "$t" >/dev/null 2>&1 || missing+=("$t")
  done
  if [ "${#missing[@]}" -eq 0 ]; then
    return 0
  fi

  echo "[!] Required command(s) not found: ${missing[*]}" >&2
  echo "[!] PATH was: $PATH" >&2
  echo "[!] On a cPanel server whmapi1 lives in /usr/local/cpanel/bin, and jq" >&2
  echo "[!] and aws usually in /usr/local/bin or /usr/bin. If this ran from cron," >&2
  echo "[!] check the PATH line in /etc/cron.d/skyserver-backup." >&2
  return 1
}

: "${SKYSERVER_CONF:=/etc/skyserver-backup.conf}"

if [ ! -f "$SKYSERVER_CONF" ]; then
  echo "[skyserver-backup] Config file not found: $SKYSERVER_CONF" >&2
  echo "[skyserver-backup] Copy etc/skyserver-backup.conf.example to $SKYSERVER_CONF and edit it." >&2
  exit 1
fi
# shellcheck disable=SC1090
source "$SKYSERVER_CONF"

: "${S3_BUCKET:?S3_BUCKET not set in $SKYSERVER_CONF}"
: "${AWS_DEFAULT_REGION:=us-east-1}"
: "${RETENTION_DAYS:=7}"
# A number of days, or the nightly cleanup has nothing sane to compare with.
# 0 is kept as 0 so bin/retention-cleanup.sh can refuse it: at 0 every
# backup, today's included, is older than "now".
case "$RETENTION_DAYS" in ''|*[!0-9]*) RETENTION_DAYS=7 ;; esac
RETENTION_DAYS=$(( 10#$RETENTION_DAYS ))
# Backups of a terminated account are moved to terminated/<user>/<stamp>/
# and kept this many days from the day it was terminated; 0 keeps them until
# they are deleted by hand. See bin/archive-terminated.sh.
: "${TERMINATED_RETENTION_DAYS:=90}"
case "$TERMINATED_RETENTION_DAYS" in ''|*[!0-9]*) TERMINATED_RETENTION_DAYS=90 ;; esac
# Back up an account one last time when it is terminated, unless it already
# has a backup from today. See bin/termination-hook.sh.
: "${TERMINATION_FINAL_BACKUP:=1}"
# Defaults keep configs written before these options existed working.
: "${BACKUP_WORK_DIR:=/root}"
: "${DISK_SAFETY_MARGIN_MB:=2048}"
# How long one account may take before the run gives up on it and moves to
# the next. Without a limit, a single account that hangs stalls the whole
# nightly run — and because the run holds a lock, every following night is
# skipped too.
: "${ACCOUNT_TIMEOUT_MIN:=90}"
# Stage somewhere else when the configured directory cannot hold an account.
# A 40GB account cannot be packaged in /root on a server whose root
# filesystem is 50GB, and failing it outright while /home has 800GB free
# helps nobody. Set to 0 to stage only where BACKUP_WORK_DIR says.
: "${BACKUP_WORK_DIR_FALLBACK:=1}"
# Run mysqlcheck --auto-repair on a database whose dump failed because a
# table is marked as crashed, then try once more. Off by default: repairing
# is a write to a customer's data, and that is the administrator's call.
: "${MYSQL_AUTO_REPAIR:=0}"
: "${ENABLE_USER_RESTORE:=0}"
: "${ALERT_EMAIL:=}"
# Where mysqldump/mysql find root's MySQL credentials. Nothing here may
# assume $HOME is /root: when a backup is triggered from the WHM plugin the
# CGI environment carries a different HOME, root's ~/.my.cnf is never read,
# and mysqldump connects with no password at all — "Access denied for user
# 'root'@'localhost' (using password: NO)". Naming the file explicitly makes
# the credentials independent of whoever launched us.
: "${MYSQL_DEFAULTS_FILE:=/root/.my.cnf}"
# Empty means real AWS S3. Set it for any S3-compatible provider
# (Wasabi, Backblaze B2, IDrive e2, DigitalOcean Spaces, MinIO, Contabo…).
: "${S3_ENDPOINT_URL:=}"
: "${S3_ADDRESSING_STYLE:=}"
export AWS_DEFAULT_REGION AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY

# The AWS CLI rejects an endpoint without a scheme outright, and typing
# the bare hostname is the obvious mistake to make.
if [ -n "$S3_ENDPOINT_URL" ]; then
  case "$S3_ENDPOINT_URL" in
    http://*|https://*) ;;
    *) S3_ENDPOINT_URL="https://${S3_ENDPOINT_URL}" ;;
  esac
fi

# With virtual-host addressing the bucket becomes a subdomain, so a bucket
# whose name contains a dot breaks TLS: a wildcard certificate matches one
# label only, and "my.bucket.host" is two. Path style avoids that, and every
# S3-compatible provider accepts it — so it is the default whenever a custom
# endpoint is in play, and whenever the bucket name has a dot in it, which is
# just as fatal on real Amazon S3 as it is anywhere else.
case "$S3_BUCKET" in
  *.*) : "${S3_ADDRESSING_STYLE:=path}" ;;
esac

if [ -n "$S3_ENDPOINT_URL" ] || [ "${S3_ADDRESSING_STYLE:-}" = "path" ]; then
  : "${S3_ADDRESSING_STYLE:=path}"
  AWS_CFG_DIR="/var/spool/skyserver-backup/aws"
  mkdir -p "$AWS_CFG_DIR"
  chmod 700 "$AWS_CFG_DIR"
  cat > "$AWS_CFG_DIR/config" <<AWSCFG
[default]
s3 =
    addressing_style = ${S3_ADDRESSING_STYLE}
AWSCFG
  export AWS_CONFIG_FILE="$AWS_CFG_DIR/config"
fi

# The first line of a log that looks like the actual error, for showing to
# the person waiting. Falls back to the last non-empty line, which is where
# a failing script usually leaves its complaint.
sky_failure_reason() { # <logfile>
  local line=""
  [ -r "$1" ] || { echo "no output was produced"; return; }

  line="$(grep -aiE '\b(error|failed|fatal|denied|refused|cannot|unable|no such|not found|exists)\b' "$1" \
          | grep -avE '^\s*$' | head -n1 || true)"
  if [ -z "$line" ]; then
    line="$(grep -av '^\s*$' "$1" | tail -n1 || true)"
  fi
  [ -n "$line" ] || line="no output was produced"

  # One tidy line: our own log markers stripped (they are not part of the
  # error), no control characters, and short enough to sit in a table cell
  # without pushing everything else off the screen.
  printf '%s' "$line" | sed -e 's/^\[[!*]\] *//' | tr -d '\r' | tr '\t' ' ' | cut -c1-180
}

# Somewhere with room for <needed_kb>, preferring the configured directory.
# Prints the chosen path, or nothing when no filesystem has room.
sky_pick_work_dir() { # <needed_kb>
  local needed="$1" cand avail

  for cand in "$BACKUP_WORK_DIR" $(sky_work_dir_candidates); do
    [ -d "$cand" ] || continue
    [ -w "$cand" ] || continue
    avail="$(df -Pk "$cand" 2>/dev/null | awk 'NR==2 {print $4}')"
    if [ -n "$avail" ] && [ "$avail" -ge "$needed" ]; then
      printf '%s' "$cand"
      return 0
    fi
    [ "$BACKUP_WORK_DIR_FALLBACK" = "1" ] || return 1
  done
  return 1
}

# Mount points of local, writable filesystems, most free space first.
sky_work_dir_candidates() {
  [ "$BACKUP_WORK_DIR_FALLBACK" = "1" ] || return 0
  df -PkT 2>/dev/null | awk '
    NR > 1 && $2 !~ /^(tmpfs|devtmpfs|squashfs|overlay|iso9660|nfs|nfs4|cifs|fuse.*)$/ {
      print $5, $7
    }' | sort -rn | awk '{print $2}'
}

# What each candidate actually had, for an error message that says where to
# look rather than only that it gave up.
sky_work_dir_report() {
  local cand avail
  for cand in "$BACKUP_WORK_DIR" $(sky_work_dir_candidates); do
    [ -d "$cand" ] || continue
    avail="$(df -Pk "$cand" 2>/dev/null | awk 'NR==2 {print $4}')"
    [ -n "$avail" ] || continue
    echo "      $cand — $(( avail / 1024 ))MB free"
  done | sort -u
}

# Every directory a backup or a restore may have staged in, once each.
sky_stage_roots() {
  { printf '%s\n' "$BACKUP_WORK_DIR" /root; sky_work_dir_candidates; } | awk 'NF && !seen[$0]++'
}

# Removes staging directories that a backup or restore left behind.
#
# A run that is killed outright — SIGKILL after ACCOUNT_TIMEOUT_MIN, the OOM
# killer, a reboot — never reaches its own cleanup, and what it leaves is as
# big as the account it was packaging. Nothing else ever removed them, so a
# few of those were enough to fill the disk. bin/backup-user.sh holds a lock
# on <dir>/.lock for as long as the directory is in use (a pkgacct it left
# running still holds it), so a directory whose lock is free is abandoned.
sky_clean_stale_stages() { # <prefix> <min age, locked dirs> <min age, dirs without a lock>
  local prefix="$1" age="$2" age_nolock="$3" root d
  while IFS= read -r root; do
    [ -d "$root" ] || continue
    while IFS= read -r -d '' d; do
      if [ -e "$d/.lock" ]; then
        flock -n "$d/.lock" true 2>/dev/null || continue   # still in use
      elif [ -z "$(find "$d" -maxdepth 0 -mmin +"$age_nolock" 2>/dev/null)" ]; then
        continue   # no lock to ask, and not old enough to be sure
      fi
      echo "[*] Removing leftover staging directory $d ($(du -sh "$d" 2>/dev/null | cut -f1))"
      rm -rf -- "$d"
    done < <(find "$root" -maxdepth 1 -type d -name "${prefix}-*" -mmin +"$age" -print0 2>/dev/null)
  done < <(sky_stage_roots)
}

USER_RESTORE_MARKER="/var/spool/skyserver-backup/user-restore-enabled"
SKY_PROGRESS_DIR="/var/spool/skyserver-backup/progress"

# Live progress for the account's own Backup Manager page.
#
# A backup takes minutes and a restore can take much longer, and for all of
# that the customer was looking at a page that said nothing. These write one
# small file per account which the plugin reads — the same 0640 root:<user>
# arrangement the manifests use, so an account sees its own progress and
# nobody else's.
sky_progress() { # <user> <step> <of> <message> [percent] [detail]
  local user="$1" step="$2" of="$3" msg="$4" pct="${5:-}" detail="${6:-}"
  mkdir -p "$SKY_PROGRESS_DIR" 2>/dev/null || return 0
  chmod 751 "$SKY_PROGRESS_DIR" 2>/dev/null || true

  local f="$SKY_PROGRESS_DIR/${user}.json"
  # Written to a temporary file and moved into place, so the plugin never
  # reads a half-written one.
  jq -n --arg step "$step" --arg of "$of" --arg msg "$msg" \
        --arg pct "$pct" --arg detail "$detail" --arg ts "$(date -Iseconds)" \
    '{step: ($step|tonumber), steps: ($of|tonumber), message: $msg, updated_at: $ts}
     + (if $pct    != "" then {percent: ($pct|tonumber)} else {} end)
     + (if $detail != "" then {detail: $detail} else {} end)' \
    > "$f.tmp" 2>/dev/null || return 0
  mv "$f.tmp" "$f" 2>/dev/null || return 0
  chmod 640 "$f" 2>/dev/null || true
  chown "root:${user}" "$f" 2>/dev/null || true
}

sky_progress_clear() { # <user>
  rm -f "$SKY_PROGRESS_DIR/${1}.json" "$SKY_PROGRESS_DIR/${1}.json.tmp" 2>/dev/null || true
}

# The size of an object in the bucket, so a transfer can be reported as a
# percentage instead of a spinner. Prints nothing when it cannot be found.
s3_object_size() { # <s3_key>
  aws_s3 s3api head-object --bucket "$S3_BUCKET" --key "$1" \
    --query ContentLength --output text 2>/dev/null | tr -dc '0-9' || true
}

# Every aws call goes through here so the custom endpoint is never
# forgotten on one of them — and is omitted entirely for real AWS, where
# passing --endpoint-url would be wrong.
aws_s3() {
  if [ -n "$S3_ENDPOINT_URL" ]; then
    aws --endpoint-url "$S3_ENDPOINT_URL" "$@"
  else
    aws "$@"
  fi
}

s3_upload() { # <local_path> <s3_key>
  aws_s3 s3 cp "$1" "s3://${S3_BUCKET}/$2" --only-show-errors
}

s3_download() { # <s3_key> <local_path>
  aws_s3 s3 cp "s3://${S3_BUCKET}/$1" "$2" --only-show-errors
}

s3_list() { # <prefix>
  aws_s3 s3 ls "s3://${S3_BUCKET}/$1" --recursive
}

s3_rm() { # <s3_key>
  aws_s3 s3 rm "s3://${S3_BUCKET}/$1" --only-show-errors
}

# Every MySQL client call goes through here so the credentials file is never
# forgotten on one of them.
mysql_cmd() { # <mysql|mysqldump|mysqladmin> [args...]
  local bin="$1"
  shift
  if [ -n "$MYSQL_DEFAULTS_FILE" ] && [ -r "$MYSQL_DEFAULTS_FILE" ]; then
    # --defaults-extra-file has to be the first argument, and is read after
    # the system my.cnf, so socket/port settings there still apply.
    "$bin" --defaults-extra-file="$MYSQL_DEFAULTS_FILE" "$@"
  else
    "$bin" "$@"
  fi
}

# Checked up front so a run fails with the fix in hand, instead of
# discovering the problem halfway through as a cryptic mysqldump error.
mysql_check_access() {
  local err
  if err="$(mysql_cmd mysql --batch --skip-column-names -e 'SELECT 1' 2>&1)"; then
    return 0
  fi
  echo "[!] Cannot connect to MySQL/MariaDB as root: $err" >&2
  if [ ! -r "$MYSQL_DEFAULTS_FILE" ]; then
    cat >&2 <<EOF
[!] $MYSQL_DEFAULTS_FILE is missing or unreadable, and that is where a cPanel
    server keeps root's MySQL password. Recreate it (chmod 600, owned by root):
        [client]
        user=root
        password="<root mysql password>"
    or reset the password in WHM » SQL Services » MySQL Root Password, which
    rewrites the file for you. If the credentials live somewhere else, set
    MYSQL_DEFAULTS_FILE in $SKYSERVER_CONF.
EOF
  else
    cat >&2 <<EOF
[!] $MYSQL_DEFAULTS_FILE exists but its credentials were rejected. Verify with:
        mysql --defaults-extra-file=$MYSQL_DEFAULTS_FILE -e 'SELECT 1'
EOF
  fi
  return 1
}
