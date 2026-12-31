#!/usr/bin/env bash
#
# upgrade-misp-3.0.sh - upgrade a MISP 2.5 server installation to MISP 3.0
#
# DOCUMENTATION
# Comments below cite these sources by tag, followed by the section anchor.
# For example, "[GUIDE] #steps, step 2" is step 2 at .../docs/UPGRADE.md#steps
#
#   [POST]   MISP 3.0 release post, "Upgrading from MISP 2.5"
#            https://www.misp-project.org/2026/12/10/misp.3.0.0.released.html/#upgrading-from-misp-25
#   [GUIDE]  MISP upgrade guide
#            https://github.com/MISP/MISP/blob/3.0/docs/UPGRADE.md
#   [JOBS]   Migration guide to the Supervisor background jobs
#            https://github.com/MISP/MISP/blob/3.0/docs/background-jobs-migration-guide.md
#   [INST]   Official installers (packages and PHP settings per distribution)
#            https://github.com/MISP/MISP/tree/3.0/INSTALL
#
# "Script addition" marks a safeguard or convenience that the official
# instructions do not contain.
#
# HOW THE OFFICIAL INSTRUCTIONS MAP TO THIS SCRIPT
#
#   Official instruction                       Source                    Function
#   -----------------------------------------  ------------------------  -------------
#   PHP 8.3, MariaDB 10.11 / MySQL 8.4         [POST] #before-you-start  detect_php
#                                              [GUIDE] #requirements     check_db
#   Free disk space, 3.5 x attributes          [POST] #before-you-start  check_disk
#   Move CakeResque workers to Supervisor      [JOBS]                    s_workers
#   Back up, and check that it restores        [POST] #on-a-server, 1    s_backup
#   Update code and submodules                 [POST] #on-a-server, 2    s_code
#   composer install                           [POST] #on-a-server, 2    s_composer
#   pip install -r requirements.txt            [POST] #on-a-server, 2    s_python
#   Admin migrationStatus, Admin runUpgrade    [POST] #on-a-server, 3, 4 s_convert
#                                              [GUIDE] #steps, step 1
#   Restart Apache or PHP-FPM                  [POST] #on-a-server, 5    s_restart
#                                              [GUIDE] #steps, step 2
#   Recorrelation, top correlations, logs      [POST] #on-a-server, 6    report_followup
#                                              [GUIDE] #steps, 3, 4, 6
#   Monitor migrations_pending / _failed       [GUIDE] #schema-monitoring-after-the-migration-ledger
#                                                                        s_verify, report_followup
#
# WHERE THE SCRIPT DIFFERS FROM THE OFFICIAL COMMANDS, AND WHY
#   - It takes MISP offline before the backup, not only during runUpgrade, so
#     that no data entered after the backup can be lost in a rollback.
#   - The dump omits --databases, so that it can be restored under another name.
#     Create the target database before you restore it (see RESTORE.txt).
#   - It sets the old composer.lock aside, because that file pins 2.5 packages.
#   - It starts the 'scheduler' worker automatically; [JOBS] has autostart=false.
#
# HOW THE SCRIPT RUNS
#   1. Read the options and prepare the log, lock and temporary directory.
#   2. preflight: check everything. Stop here if anything blocks the upgrade.
#   3. Ask for confirmation.
#   4. Run the s_* functions one by one through step().
#   5. on_exit: write the report, whether the run succeeded or not.
#   A run that stopped can be started again; it continues from the state file.
#   The flow diagram misp-upgrade-flow.svg shows the same sequence.
#
# THE UPGRADE IS ONE-WAY. MISP 2.5 cannot use a converted database. The only
# rollback is the backup that this script takes. Rehearse on a copy first.
#
# Supported : Ubuntu 24.04 / 26.04, Debian 12 / 13, MariaDB >= 10.11 or
#             MySQL >= 8.4, Apache (mod_php or PHP-FPM) or nginx (PHP-FPM).
# Refused   : Docker, PostgreSQL, RHEL. The script never upgrades the operating
#             system or the database server; it stops and says so instead.
#
# Usage:
#   sudo ./upgrade-misp-3.0.sh --check     # preflight only, changes nothing
#   sudo ./upgrade-misp-3.0.sh             # inside tmux or screen
#   sudo ./upgrade-misp-3.0.sh --help
#
# Exit codes: 0 success (possibly with warnings), 1 failed, 2 preflight blocked,
#             130 interrupted.

# -u          treat an unset variable as an error
# -o pipefail a pipeline fails when any command in it fails
# Not -e: each step tests its own commands, so that it can explain a failure.
set -uo pipefail
umask 022
export LC_ALL=C.UTF-8

##############################################################################
# SECTION 1: DEFAULTS AND COMMAND LINE OPTIONS
#
# Most values can be changed with an option; see usage() below.
##############################################################################

# Paths and account that the official instructions use ([POST] #on-a-server)
MISP_PATH=/var/www/MISP
WEB_USER=www-data
GIT_REF=3.0
# Where this script keeps backups, logs and temporary files
BACKUP_ROOT=/var/backups/misp-upgrade
LOG_ROOT=/var/log/misp-upgrade
TMP_ROOT=/tmp
DB_TMP_ROOT=
# Optional overrides; empty or 0 means "not used"
DB_DEFAULTS_FILE=
PHP_OVERRIDE=
CHECK_ONLY=0
ASSUME_YES=0
DISCARD_LOCAL=0
TEST_RESTORE=0
SKIP_DISK=0
SKIP_TMUX=0

# Minimum versions: [POST] #before-you-start and [GUIDE] #requirements
MIN_PHP=8.3
MIN_MARIADB=10.11
MIN_MYSQL=8.4

# Text for --help
usage() {
    cat <<EOF
Upgrade a MISP 2.5 server installation to MISP 3.0.

Usage: sudo $0 [options]

  --check                  Run the preflight checks only; change nothing
  --yes                    Do not ask for confirmation
  --test-restore           Restore the backup into a scratch database to prove
                           it works (local database, root socket login needed)
  --misp-path DIR          MISP directory              [$MISP_PATH]
  --web-user USER          Web server user             [$WEB_USER]
  --ref REF                Branch or tag, e.g. v3.0.2  [$GIT_REF]
  --backup-dir DIR         Backup directory            [$BACKUP_ROOT]
  --tmp-dir DIR            Directory for temporary files [$TMP_ROOT]
                           It must exist and $WEB_USER must be able to enter it.
                           Does not affect MariaDB; see --db-tmp-dir.
  --db-tmp-dir DIR         Directory for MariaDB's temporary files. The index
                           sort files of the conversion need far more space
                           than --tmp-dir. Changes tmpdir in the MariaDB
                           configuration and restarts MariaDB (local only)
  --db-defaults-file FILE  MySQL option file for the dump, if the MISP database
                           account lacks the rights or needs TLS options
  --php-version X.Y        PHP version that serves MISP, if detection fails
  --discard-local-changes  Save local changes to MISP code as a patch, then
                           drop them (default: stop)
  --skip-disk-check        Continue despite insufficient free disk space
  --skip-tmux-check        Continue outside tmux/screen
  -h, --help               Show this help

Environment: https_proxy, no_proxy, COMPOSER_HOME, COMPOSER_AUTH, PIP_INDEX_URL
and PIP_CERT are passed on, for sites that use a proxy or a package mirror.
With sudo, keep them: sudo --preserve-env=https_proxy,COMPOSER_HOME $0
EOF
}

# Stop when an option that needs a value has none
need_arg() { [ -n "${2:-}" ] || { echo "Option $1 needs a value." >&2; exit 2; }; }
# Read the command line, one option at a time
while [ $# -gt 0 ]; do
    case $1 in
        --check) CHECK_ONLY=1 ;;
        --yes) ASSUME_YES=1 ;;
        --test-restore) TEST_RESTORE=1 ;;
        --discard-local-changes) DISCARD_LOCAL=1 ;;
        --skip-disk-check) SKIP_DISK=1 ;;
        --skip-tmux-check) SKIP_TMUX=1 ;;
        --misp-path) need_arg "$@"; MISP_PATH=${2%/}; shift ;;
        --web-user) need_arg "$@"; WEB_USER=$2; shift ;;
        --ref) need_arg "$@"; GIT_REF=$2; shift ;;
        --backup-dir) need_arg "$@"; BACKUP_ROOT=${2%/}; shift ;;
        --tmp-dir) need_arg "$@"; TMP_ROOT=$2; shift ;;
        --db-tmp-dir) need_arg "$@"; DB_TMP_ROOT=$2; shift ;;
        --db-defaults-file) need_arg "$@"; DB_DEFAULTS_FILE=$2; shift ;;
        --php-version) need_arg "$@"; PHP_OVERRIDE=$2; shift ;;
        -h | --help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

# Root is needed for packages, services and backups. MISP commands themselves
# run as the web server user, as in [POST] #on-a-server; see as_web().
[ "$(id -u)" -eq 0 ] || { echo "Run this script as root (sudo)." >&2; exit 2; }

# MariaDB setting that --db-tmp-dir writes; "zz" makes it the last file read
DB_TMP_CONF=/etc/mysql/mariadb.conf.d/zz-misp-upgrade-tmpdir.cnf

##############################################################################
# SECTION 2: RUN STATE, LOGGING AND HELPER FUNCTIONS
#
# Script addition. Nothing in this section changes MISP. It prepares the log,
# the lock and the temporary directory, and defines the helpers used later.
##############################################################################

# Names and paths for this run
TS=$(date +%Y%m%d-%H%M%S)
START=$SECONDS
APP=$MISP_PATH/app
CAKE=$APP/Console/cake
STATE_FILE=$BACKUP_ROOT/state
LOG=$LOG_ROOT/upgrade-$TS.log
REPORT=$LOG_ROOT/report-$TS.txt

# Results collected for the report
STEPS=()        # "STATUS|seconds|name|detail"
WARNINGS=()
BLOCKERS=()
PACKAGES_DONE=()
RESULT=INCOMPLETE
FAILED_STEP=
CURRENT_STEP=
STEP_START=0
FAIL_REASON=
DETAIL=
# How far the run got. STAGE decides which recovery advice the report gives:
#   none       nothing changed          offline    only taken offline
#   code       code may be 3.0          database   conversion started
#   converted  conversion complete
STARTED=0       # 1 once the script starts changing the system
STAGE=none      # none | offline | code | database | converted
RESUME=0
BACKUP_DIR=
NEW_VERSION=-
FINAL_MIGRATIONS=- FINAL_WORKERS=- FINAL_HTTP=- FINAL_LIVE=-

# Logs are readable by root only
install -d -m 0700 "$LOG_ROOT" || exit 2
install -m 0600 /dev/null "$LOG" || exit 2

# Lock file: two upgrades must never run at the same time
exec 9>/run/lock/misp-upgrade.lock
flock -n 9 || { echo "Another run of this script is in progress." >&2; exit 2; }

# Private temporary directory (--tmp-dir), removed when the script ends. Its
# "web" part belongs to the web server user, for Composer, pip and git.
[ -d "$TMP_ROOT" ] || { echo "Temporary directory does not exist: $TMP_ROOT" >&2; exit 2; }
TMP_ROOT=$(realpath "$TMP_ROOT")
TMP=$(mktemp -d "${TMP_ROOT%/}/misp-upgrade.XXXXXX") || { echo "Cannot write to $TMP_ROOT." >&2; exit 2; }
trap 'rm -rf "$TMP"' EXIT # replaced below, once the report functions exist
chmod 0711 "$TMP"
install -d -m 0700 -o "$WEB_USER" "$TMP/web" || { echo "No such user: $WEB_USER" >&2; exit 2; }
sudo -u "$WEB_USER" test -w "$TMP/web" ||
    { echo "$WEB_USER cannot enter $TMP_ROOT. Choose another --tmp-dir or correct its permissions." >&2; exit 2; }
export TMPDIR=$TMP # for the programs that this script starts

# Colours only on a terminal, not in files or pipes
if [ -t 1 ]; then
    R=$'\e[31m' G=$'\e[32m' Y=$'\e[33m' B=$'\e[1m' N=$'\e[0m'
else
    R='' G='' Y='' B='' N=''
fi

# say   screen and log          log    log only
# warn  carry on, but report    block  preflight: do not start
# fail  remember why the current step failed
say()  { printf '%s\n' "$*"; printf '%s\n' "$*" >>"$LOG"; }
log()  { printf '[%s] %s\n' "$(date +%T)" "$*" >>"$LOG"; }
warn() { WARNINGS+=("$*"); log "WARNING: $*"; }
block() { BLOCKERS+=("$*"); log "BLOCKER: $*"; }
fail() { FAIL_REASON=$*; log "ERROR: $*"; return 1; }

# Run a command with its output in the log only.
run() {
    log "\$ $*"
    "$@" >>"$LOG" 2>&1 9>&-
    local rc=$?
    [ $rc -eq 0 ] || log "exit code $rc"
    return $rc
}

# Run a command as the web server user. The proxy and Composer variables are
# passed on for sites that use a proxy or an internal package mirror.
as_web() {
    local v pass=()
    for v in http_proxy https_proxy no_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY \
        SSL_CERT_FILE REQUESTS_CA_BUNDLE GIT_SSL_CAINFO CURL_CA_BUNDLE COMPOSER_AUTH PIP_INDEX_URL PIP_CERT; do
        [ -n "${!v:-}" ] && pass+=("$v=${!v}")
    done
    sudo -u "$WEB_USER" env HOME="$TMP/web" TMPDIR="$TMP/web" XDG_CACHE_HOME="$TMP/web/.cache" \
        COMPOSER_HOME="${COMPOSER_HOME:-$TMP/web/composer}" GIT_TERMINAL_PROMPT=0 \
        "${pass[@]}" "$@"
}
# MISP keeps its own temporary directory: jobs that it queues can outlive this run.
cake() { as_web env -u TMPDIR "$CAKE" "$@"; }
# git in the MISP directory. File mode changes are ignored: administrators often
# adjust permissions, and that is not a code change.
gitw() { as_web git -C "$MISP_PATH" -c safe.directory='*' -c core.fileMode=false "$@"; }

# step "name" function: run one step, time it and record it for the report.
step() {
    local name=$1 fn=$2 t0=$SECONDS w0=${#WARNINGS[@]} status
    DETAIL='' FAIL_REASON='' CURRENT_STEP=$name STEP_START=$t0
    printf '  %-44s ' "$name"
    log "===== $name ====="
    if "$fn"; then
        status=OK
        [ ${#WARNINGS[@]} -gt "$w0" ] && status=WARN
        [[ $DETAIL == SKIP:* ]] && { status=SKIP; DETAIL=${DETAIL#SKIP:}; }
    else
        status=FAIL
        DETAIL=${FAIL_REASON:-see the log}
    fi
    STEPS+=("$status|$((SECONDS - t0))|$name|$DETAIL")
    CURRENT_STEP=
    case $status in
        OK) printf '%s[ OK ]%s %s\n' "$G" "$N" "$DETAIL" ;;
        WARN) printf '%s[WARN]%s %s\n' "$Y" "$N" "$DETAIL" ;;
        SKIP) printf '[SKIP] %s\n' "$DETAIL" ;;
        FAIL)
            printf '%s[FAIL]%s %s\n' "$R" "$N" "$DETAIL"
            FAILED_STEP=$name RESULT=FAILED
            exit 1
            ;;
    esac
}

# Small key=value store, so that a second run can continue a stopped one.
state_get() { [ -f "$STATE_FILE" ] && sed -n "s/^$1=//p" "$STATE_FILE" | tail -1; }
state_set() {
    touch "$STATE_FILE" && chmod 0600 "$STATE_FILE" || return 1
    sed -i "/^$1=/d" "$STATE_FILE" && printf '%s=%s\n' "$1" "$2" >>"$STATE_FILE"
}

# ver_ge A B   true when version A is B or later
# human, hms   readable sizes and durations
# misp_version version of the code on disk, from VERSION.json
ver_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" = "$2" ]; }
human() { numfmt --to=iec --suffix=B "${1:-0}"; }
hms() { printf '%02d:%02d:%02d' $(($1 / 3600)) $(($1 % 3600 / 60)) $(($1 % 60)); }
misp_version() {
    php -r '$v = json_decode(file_get_contents($argv[1]), true);
        echo $v["major"], ".", $v["minor"], ".", $v["hotfix"];' "$MISP_PATH/VERSION.json" 2>/dev/null
}

# Value of one MISP setting (true/false for booleans).
get_setting() {
    cake Admin getSetting "$1" 2>>"$LOG" | php -r '
        $s = stream_get_contents(STDIN);
        $j = json_decode(substr($s, (int)strpos($s, "{")), true);
        if (!is_array($j)) { exit(1); }
        $v = $j["value"] ?? "";
        echo is_bool($v) ? ($v ? "true" : "false") : (is_scalar($v) ? $v : "");'
}
# MISP reports booleans as true or 1
truthy() { [[ $1 == true || $1 == 1 ]]; }

# Prints "pending failed deferred applied" counts from the migration ledger, the
# record of schema changes that replaces db_version in 3.0.
# [GUIDE] #schema-monitoring-after-the-migration-ledger
migration_counts() {
    cake Admin migrationStatus --json 2>>"$LOG" | php -r '
        $s = stream_get_contents(STDIN);
        $j = json_decode(substr($s, (int)strpos($s, "{")), true);
        if (!isset($j["pending"])) { exit(1); }
        foreach (["pending", "failed", "deferred", "applied"] as $k) { echo count($j[$k]), " "; }'
}

##############################################################################
# SECTION 3: REPORT, RECOVERY ADVICE AND CLEAN-UP
#
# Script addition. on_exit runs however the script ends, so a failed or
# interrupted upgrade also leaves a report that says what to do next.
##############################################################################

# Write the report to the log directory and show it on the screen
write_report() {
    local s st sec name det i line
    line=$(printf '%.0s=' {1..78})
    {
        echo "$line"
        echo " MISP 3.0 UPGRADE REPORT"
        echo "$line"
        printf ' %-14s %s\n' "Result" "$RESULT" "Host" "$(hostname -f 2>/dev/null || hostname)" \
            "Finished" "$(date '+%Y-%m-%d %H:%M:%S %Z')" "Duration" "$(hms $((SECONDS - START)))" \
            "MISP" "${OLD_VERSION:--} -> $NEW_VERSION" \
            "PHP" "${OLD_PHP:--} -> ${TARGET_PHP:--}" \
            "Database" "${DB_LABEL:--}" "Attributes" "${ATTR_ROWS:--}"
        echo
        echo " STEPS"
        printf ' %-6s %-8s  %s\n' "Status" "Time" "Step"
        printf ' '; printf '%.0s-' {1..76}; echo
        for s in "${STEPS[@]}"; do
            IFS='|' read -r st sec name det <<<"$s"
            printf ' %-6s %s  %s\n' "$st" "$(hms "$sec")" "$name"
            [ -n "$det" ] && printf '%s\n' "$det" | fold -s -w 58 | sed 's/^/                  /'
        done
        echo
        echo " FINAL STATUS"
        printf ' %-14s %s\n' "Migrations" "$FINAL_MIGRATIONS" "Workers" "$FINAL_WORKERS" \
            "Web login" "$FINAL_HTTP" "Instance live" "$FINAL_LIVE"
        if [ ${#PACKAGES_DONE[@]} -gt 0 ]; then
            echo
            echo " PACKAGES INSTALLED"
            printf '%s ' "${PACKAGES_DONE[@]}" | fold -s -w 74 | sed 's/^/   /'
            echo
        fi
        if [ ${#WARNINGS[@]} -gt 0 ]; then
            echo
            echo " WARNINGS (${#WARNINGS[@]})"
            for i in "${WARNINGS[@]}"; do
                printf '%s\n' "$i" | fold -s -w 72 | sed '1s/^/   - /;2,$s/^/     /'
            done
        fi
        echo
        if [ "$RESULT" = FAILED ] || [ "$RESULT" = INTERRUPTED ]; then report_recovery; else report_followup; fi
        echo
        echo " FILES"
        printf ' %-14s %s\n' "Backup" "${BACKUP_DIR:-none taken}" "Log" "$LOG" "Report" "$REPORT"
        echo "$line"
    } >"$REPORT"
    chmod 0600 "$REPORT"
    echo
    cat "$REPORT"
}

# After a failure: advice that matches how far the run got (STAGE).
# The advice for "database" follows [GUIDE] #steps, step 1: fix the cause, look
# for a statement that is still running, and run the upgrade again.
report_recovery() {
    echo " WHAT HAPPENED AND WHAT TO DO"
    echo "   Stopped at: ${FAILED_STEP:-interrupted}"
    [ -n "$FAIL_REASON" ] && printf '%s\n' "$FAIL_REASON" | fold -s -w 72 | sed 's/^/   /'
    echo
    case $STAGE in
        none)
            echo "   MISP code and database are unchanged and the instance was not"
            echo "   taken offline. Fix the cause and run this script again."
            ;;
        offline)
            echo "   MISP code and database are unchanged, but the instance is offline."
            echo "   Fix the cause and run this script again, or return to service:"
            echo "     sudo supervisorctl start 'misp-workers:*'"
            echo "     sudo -u $WEB_USER $CAKE Admin live 1"
            ;;
        code)
            echo "   The database is NOT converted, but the code may already be 3.0."
            echo "   Fix the cause and run this script again; it continues. To return"
            echo "   to ${OLD_VERSION:-2.5} instead:"
            echo "     cd $MISP_PATH"
            echo "     sudo -u $WEB_USER git checkout --force ${OLD_BRANCH:-$OLD_COMMIT}"
            echo "     sudo -u $WEB_USER git submodule update --init --recursive"
            echo "     sudo cp -p $BACKUP_DIR/composer.lock $BACKUP_DIR/composer.json app/"
            echo "     cd app && sudo -u $WEB_USER composer install --no-dev"
            echo "     sudo supervisorctl start 'misp-workers:*'"
            echo "     sudo -u $WEB_USER $CAKE Admin live 1"
            ;;
        database)
            echo "   The database conversion started and did not finish. The instance"
            echo "   stays offline. Do NOT bring it live by hand. Fix the cause and run"
            echo "   this script again: it continues where it stopped. After an"
            echo "   interruption, first check SHOW PROCESSLIST for an ALTER TABLE or"
            echo "   CREATE INDEX that is still running and let it finish."
            echo "   To go back to 2.5, restore BOTH the database and the code from"
            echo "   the backup; $BACKUP_DIR/RESTORE.txt has the steps."
            ;;
        converted) echo "   The conversion itself is complete; only the step above failed." ;;
    esac
}

# After a success: the work that is left for the administrator.
#   Correlations                     [GUIDE] #steps, step 3
#   Top and over-correlation lists   [GUIDE] #steps, step 4
#   Log history                      [GUIDE] #steps, step 6, and #the-log-tables
#   Monitoring                       [GUIDE] #schema-monitoring-after-the-migration-ledger
#   Custom SQL                       [GUIDE] #what-behaves-differently
report_followup() {
    local n=1
    item() { printf '%s\n' "$*" | fold -s -w 70 | sed "1s/^/   $n. /;2,\$s/^/      /"; n=$((n + 1)); }
    cmd() { echo "        sudo -u $WEB_USER $CAKE $*"; }
    echo " REMAINING ACTIONS"
    if truthy "${BACKGROUND_JOBS:-false}"; then
        item "Correlations rebuild in the background and can take hours. Follow them under Administration > Jobs."
    else
        item "Background jobs are off. Rebuild the correlations and copy the old logs back:"
        cmd "Admin jobGenerateCorrelation"
        cmd "LogTables upgrade"
        cmd "LogTables finish"
    fi
    item "Once the correlations are complete, regenerate the top correlations, then the over-correlation counts (button on the over-correlating values page):"
    cmd "Event generateTopCorrelations"
    item "Check that the old log entries have been copied back:"
    cmd "LogTables status"
    item "Load the updated galaxies, taxonomies, warninglists and object templates:"
    cmd "Admin updateJSON"
    if [ -f "$DB_TMP_CONF" ]; then
        item "MariaDB still uses the temporary directory set for this upgrade. After the background jobs have finished, return to the previous one (this restarts MariaDB):"
        echo "        sudo rm $DB_TMP_CONF"
        echo "        sudo systemctl restart mariadb"
    fi
    item "Change monitoring to alert on migrations_pending > 0 and migrations_failed > 0. db_version no longer changes."
    item "Review custom SQL and integrations that read attributes.value1, value2 or correlation_values; those columns are gone."
    item "Keep the backup until the instance has been accepted. It contains credentials and all MISP data; protect and then delete it."
}

# Runs at every exit: write the report and remove the temporary directory
on_exit() {
    local rc=$?
    trap - EXIT INT TERM HUP
    if [ "$STARTED" -eq 1 ]; then
        [ "$RESULT" = INCOMPLETE ] && RESULT=FAILED
        [ "$NEW_VERSION" = - ] && NEW_VERSION="$(misp_version) (code on disk)"
        write_report
    fi
    rm -rf "$TMP"
    exit "$rc"
}
# Ctrl-C, kill or a lost terminal: record which step was interrupted
on_signal() {
    RESULT=INTERRUPTED FAIL_REASON="Interrupted by a signal." FAILED_STEP=$CURRENT_STEP
    [ -n "$CURRENT_STEP" ] && STEPS+=("STOP|$((SECONDS - STEP_START))|$CURRENT_STEP|interrupted by a signal")
    exit 130
}
trap on_exit EXIT
trap on_signal INT TERM HUP

##############################################################################
# SECTION 4: PREFLIGHT CHECKS
#
# Reads only; MISP, its database and the packages stay as they are. Each check
# calls block() for a problem that must be solved first, or warn() for a remark.
# All checks run before the script stops, so that you see every problem at once.
# Requirements: [POST] #before-you-start and [GUIDE] #requirements
##############################################################################

# Operating system, and the PHP version that its packages provide.
# [POST] #before-you-start covers Ubuntu 24.04, Ubuntu 22.04 and Debian 12;
# the other versions follow [INST]. Containers: [POST] #with-docker.
detect_os() {
    # shellcheck disable=SC1091
    OS_ID=$(. /etc/os-release && echo "$ID")
    # shellcheck disable=SC1091
    OS_VER=$(. /etc/os-release && echo "${VERSION_ID:-}")
    case $OS_ID-$OS_VER in
        ubuntu-24.04 | debian-12) DISTRO_PHP=8.3 ;;
        debian-13) DISTRO_PHP=8.4 ;;
        ubuntu-26.04) DISTRO_PHP=8.5 ;;
        ubuntu-22.04) DISTRO_PHP='' ;; # works only if PHP and the DB were updated first
        *)
            DISTRO_PHP=''
            block "Unsupported operating system: $OS_ID $OS_VER. Supported: Ubuntu 24.04/26.04, Debian 12/13."
            ;;
    esac
    if [ -f /.dockerenv ] || [ -f /run/.containerenv ]; then
        block "This is a container. Upgrade misp-docker by pulling the 3.0 images, as the release notes describe."
    fi
}

# Find the PHP version that serves MISP, and the version to use from now on.
# MISP 3.0 needs PHP 8.3 or later ([POST] #before-you-start). A version that is
# recent enough is kept.
detect_php() {
    local f conf versions
    WEB_MODE='' OLD_PHP=''
    WEB_SERVICE=apache2
    # First choice: Apache with mod_php
    f=$(compgen -G '/etc/apache2/mods-enabled/php*.load' | sort -V | tail -1)
    if [ -n "$f" ]; then
        WEB_MODE=mod_php
        OLD_PHP=$(basename "$f" .load); OLD_PHP=${OLD_PHP#php}
    else
        # Otherwise PHP-FPM: look for its socket in the Apache and nginx sites
        conf=$(grep -rhoE 'php[0-9]+\.[0-9]+-fpm' /etc/apache2/sites-enabled /etc/apache2/conf-enabled \
            /etc/nginx/sites-enabled /etc/nginx/conf.d 2>/dev/null -R | grep -oE '[0-9]+\.[0-9]+' | sort -Vu)
        versions=${PHP_OVERRIDE:-$conf}
        if [ -z "$versions" ]; then
            versions=$(systemctl list-units --type=service --state=active --plain --no-legend 'php*-fpm.service' \
                2>/dev/null | grep -oE 'php[0-9]+\.[0-9]+' | tr -d php | sort -Vu)
        fi
        if [ "$(grep -c . <<<"$versions")" -eq 1 ]; then
            WEB_MODE=fpm OLD_PHP=$versions
        else
            block "Could not tell which PHP version serves MISP (found: $(xargs <<<"$versions")). Use --php-version X.Y."
        fi
    fi
    # Keep the current version, switch to the packaged one, or stop
    if [ -n "$OLD_PHP" ] && ver_ge "$OLD_PHP" $MIN_PHP; then
        TARGET_PHP=$OLD_PHP
    elif [ -n "$DISTRO_PHP" ]; then
        TARGET_PHP=$DISTRO_PHP
        if [ "$WEB_MODE" = fpm ] && [ ! -e "/etc/apache2/conf-enabled/php$OLD_PHP-fpm.conf" ]; then
            block "PHP-FPM $OLD_PHP is older than $MIN_PHP and its socket is set in a custom web server file. Point MISP at PHP $TARGET_PHP-FPM first, then run this script again."
        fi
    else
        TARGET_PHP=''
        block "PHP ${OLD_PHP:-unknown} is older than $MIN_PHP and $OS_ID $OS_VER has no suitable package. Upgrade the operating system (Ubuntu 24.04 ships both PHP 8.3 and MariaDB 10.11)."
    fi
    [ "$WEB_MODE" = fpm ] && WEB_SERVICE=php$TARGET_PHP-fpm
    CLI_PHP=$(php -r 'echo PHP_MAJOR_VERSION, ".", PHP_MINOR_VERSION;' 2>/dev/null)
}

# Find MISP and decide between a new upgrade and a continued one:
#   code is 2.5  start a new upgrade
#   code is 3.x  continue a stopped run, or report that there is nothing to do
# Continuing is supported by MISP itself: [GUIDE] #steps, step 1.
detect_misp() {
    [ -f "$MISP_PATH/VERSION.json" ] && [ -x "$CAKE" ] || { block "No MISP installation at $MISP_PATH (use --misp-path)."; return 1; }
    [ -e "$MISP_PATH/.git" ] || { block "$MISP_PATH is not a git checkout; this script upgrades through git."; return 1; }
    [ -f "$APP/Config/database.php" ] || { block "$APP/Config/database.php is missing."; return 1; }
    command -v php >/dev/null || { block "The php command is missing."; return 1; }
    CUR_VERSION=$(misp_version)
    OLD_VERSION=$CUR_VERSION
    OLD_BRANCH=$(gitw symbolic-ref --short -q HEAD)
    OLD_COMMIT=$(gitw rev-parse HEAD 2>>"$LOG") || { block "git cannot read $MISP_PATH as $WEB_USER; see $LOG."; return 1; }
    case $CUR_VERSION in
        2.5.*) ;;
        3.*)
            RESUME=1
            if [ "$(state_get BACKUP_OK)" = 1 ]; then
                OLD_VERSION=$(state_get OLD_VERSION) OLD_COMMIT=$(state_get OLD_COMMIT)
                OLD_BRANCH=$(state_get OLD_BRANCH)
                BACKUP_DIR=$(state_get BACKUP_DIR)
                if [ ! -s "$BACKUP_DIR/database.sql.gz" ]; then
                    block "An earlier run stopped, and its backup in $BACKUP_DIR is missing."
                fi
            elif [[ $(migration_counts) == "0 0 "* ]]; then
                say "  MISP $CUR_VERSION is installed and every migration has been applied. There is nothing to upgrade."
                exit 0
            else
                block "The code is already $CUR_VERSION, but this script has no record of a backup. If the database is still unconverted, check out 2.5 again and rerun; otherwise continue with: Console/cake Admin runUpgrade."
            fi
            ;;
        *) block "MISP $CUR_VERSION found; this script upgrades 2.5.x. Upgrade to the latest 2.5 first." ;;
    esac
}

# Is the 3.0 code reachable, and is the MISP checkout free of local changes?
# The git checkout of [POST] #on-a-server would fail on, or lose, such changes.
check_code() {
    local changes ahead
    gitw ls-remote --exit-code origin "$GIT_REF" >>"$LOG" 2>&1 ||
        block "The git remote 'origin' is not reachable as $WEB_USER or has no '$GIT_REF'. Check the network, proxy and remote."
    [ $RESUME -eq 1 ] && return
    changes=$(gitw status --porcelain --untracked-files=no --ignore-submodules=all | grep -v ' app/composer.json$')
    ahead=$(gitw rev-list --count HEAD --not --remotes --tags 2>/dev/null || echo 0)
    if [ -n "$changes" ] || [ "${ahead:-0}" -gt 0 ]; then
        log "Local changes:"; printf '%s\n' "$changes" >>"$LOG"
        local msg
        msg="MISP code has local changes ($(grep -c . <<<"$changes") files, $ahead unpublished commits): $(head -5 <<<"$changes" | awk '{print $2}' | xargs)"
        if [ $DISCARD_LOCAL -eq 1 ]; then
            warn "$msg. They are saved in the backup directory and NOT carried over to 3.0."
        else
            block "$msg. Review them, then use --discard-local-changes (a patch is kept)."
        fi
    fi
    # Packages that were added to composer.json by hand, e.g. for OIDC or S3
    EXTRA_COMPOSER=$(gitw show HEAD:app/composer.json 2>/dev/null | php -r '
        $old = json_decode(stream_get_contents(STDIN), true)["require"] ?? [];
        $now = json_decode(file_get_contents($argv[1]), true)["require"] ?? [];
        foreach (array_diff_key($now, $old, ["iglocska/cake-resque" => 1]) as $k => $v) { echo "$k:$v\n"; }' "$APP/composer.json")
}

# Script addition: Composer and pip need these two sites, or a mirror
check_downloads() {
    # Find a blocked download now, not after MISP has been taken offline.
    local h msg
    for h in https://repo.packagist.org/packages.json https://pypi.org/simple/pip/; do
        as_web curl -fsS --max-time 30 -o /dev/null "$h" 2>>"$LOG" && continue
        msg="$h is not reachable"
        if [[ $h == *packagist* && -n ${COMPOSER_HOME:-} ]] || [[ $h == *pypi* && -n ${PIP_INDEX_URL:-} ]]; then
            warn "$msg; relying on the package mirror you configured."
        else
            block "$msg. Open it, set https_proxy, or configure a mirror (COMPOSER_HOME with a config.json, PIP_INDEX_URL)."
        fi
    done
}

# Prepare access to the MISP database with the account from database.php
setup_db_client() {
    # Read database.php with PHP; write a private option file, so that no
    # password ever appears on a command line.
    install -m 0600 /dev/null "$TMP/my.cnf"
    php -r '
        require $argv[1];
        $d = (new DATABASE_CONFIG())->default;
        $q = function ($v) { return "\"" . addcslashes((string)$v, "\\\"") . "\""; };
        $o = "[client]\nuser=" . $q($d["login"]) . "\npassword=" . $q($d["password"]) . "\n";
        $socket = $d["unix_socket"] ?? "";
        if ($socket !== "") { $o .= "socket=" . $q($socket) . "\n"; }
        else {
            $o .= "host=" . $q($d["host"]) . "\n";
            if (!empty($d["port"]) && ctype_digit((string)$d["port"])) { $o .= "port=" . $d["port"] . "\n"; }
        }
        file_put_contents($argv[2], $o);
        $host = $socket !== "" ? "localhost" : $d["host"];
        echo $d["datasource"], "\n", $d["database"], "\n", $host, "\n";' \
        "$APP/Config/database.php" "$TMP/my.cnf" >"$TMP/db.info" 2>>"$LOG" || return 1
    { read -r DB_SOURCE; read -r DB_NAME; read -r DB_HOST; } <"$TMP/db.info"
    [ -n "$DB_DEFAULTS_FILE" ] && cp "$DB_DEFAULTS_FILE" "$TMP/my.cnf"
    DB_CLIENT=$(command -v mariadb || command -v mysql)
    DB_DUMP=$(command -v mariadb-dump || command -v mysqldump)
    [ -n "$DB_NAME" ]
}
# Run one SQL statement in the MISP database and print the plain result
sql() { "$DB_CLIENT" --defaults-file="$TMP/my.cnf" -N -B "$DB_NAME" -e "$1" 2>>"$LOG"; }

# Database server and version: MariaDB 10.11 or MySQL 8.4, or later.
# [GUIDE] #requirements. This script does not handle PostgreSQL.
# Galera clusters: [GUIDE] #how-long-it-takes-and-what-it-needs
check_db() {
    local v min kind page
    setup_db_client || { block "Could not read $APP/Config/database.php."; return; }
    if [[ $DB_SOURCE != *[Mm]ysql* ]]; then
        block "The datasource is $DB_SOURCE. This script handles MariaDB and MySQL only."
        return
    fi
    if [ -z "$DB_CLIENT" ] || [ -z "$DB_DUMP" ]; then
        block "The mariadb/mysql client and dump programs are missing. Install mariadb-client or mysql-client."
        return
    fi
    v=$(sql 'SELECT VERSION()') || { block "Cannot connect to the MISP database; see $LOG."; return; }
    if [[ $v == *MariaDB* ]]; then kind=MariaDB min=$MIN_MARIADB; else kind=MySQL min=$MIN_MYSQL; fi
    v=$(grep -oE '[0-9]+\.[0-9]+\.[0-9]+' <<<"${v#5.5.5-}" | head -1)
    DB_KIND=$kind DB_LABEL="$kind $v on $DB_HOST"
    ver_ge "$v" $min ||
        block "$kind $v is too old; MISP 3.0 needs $min or later. Upgrade the database server first. This script does not do that."
    page=$(sql 'SELECT @@innodb_page_size')
    [ "${page:-16384}" -ge 16384 ] || block "innodb_page_size is $page; MISP 3.0 needs 16384 or larger."
    [[ $(sql "SHOW GLOBAL VARIABLES LIKE 'wsrep_on'") == *ON* ]] &&
        warn "Galera cluster: every node is blocked for writes during the conversion. Run this on one node only."
    ATTR_ROWS=$(sql 'SELECT COUNT(*) FROM attributes')
    [ -n "$ATTR_ROWS" ] || block "The attributes table cannot be read in database $DB_NAME."
}

# Free bytes on, and device number of, the file system that holds a path
avail() { df -B1 --output=avail "$1" 2>/dev/null | tail -1 | tr -d ' '; }
dev() { stat -c %d "$1" 2>/dev/null; }

# Script addition: is the directory given with --db-tmp-dir usable by MariaDB?
check_db_tmp() {
    DB_TMP_ROOT=$(realpath -m "$DB_TMP_ROOT")
    if [ "${DB_KIND:-}" != MariaDB ]; then
        block "--db-tmp-dir applies to MariaDB only; MySQL does not write these sort files to tmpdir."
    elif ! [[ $DB_HOST =~ ^(localhost|127\.0\.0\.1|::1)$ ]] || [ ! -d /etc/mysql/mariadb.conf.d ]; then
        block "--db-tmp-dir needs a MariaDB server on this host. Change tmpdir on the database server instead."
    elif [ ! -d "$DB_TMP_ROOT" ]; then
        block "The directory for --db-tmp-dir does not exist: $DB_TMP_ROOT"
    elif [[ $DB_TMP_ROOT/ =~ ^/(home|root|run/user|usr|boot|efi|etc)/ ]]; then
        block "MariaDB's systemd service cannot write below $DB_TMP_ROOT. Choose a directory outside /home, /root, /usr, /boot and /etc."
    elif ! sudo -u mysql test -x "$DB_TMP_ROOT"; then
        block "The mysql user cannot enter $DB_TMP_ROOT. Correct the permissions of the directory and its parents."
    else
        return 0
    fi
    return 1
}

# Free disk space: about 3.5 times the attributes table, indexes included.
# On MariaDB roughly half of that is for sort files in the tmpdir of the
# database server, which is often /tmp.
# [POST] #before-you-start and [GUIDE] #how-long-it-takes-and-what-it-needs
check_disk() {
    local attr all datadir tmpdir bdir need_data need_tmp need_backup d
    [ -n "${ATTR_ROWS:-}" ] || return
    if [ -n "$DB_TMP_ROOT" ]; then check_db_tmp || return; fi
    # Nothing left to check once the largest table has been rebuilt
    [ $RESUME -eq 1 ] && [ "$(sql "SELECT COUNT(*) FROM schema_migrations WHERE migration_id='20261016_180339_schema_v3_attributes' AND status='applied'")" = 1 ] && return
    attr=$(sql "SELECT COALESCE(SUM(data_length+index_length),0) FROM information_schema.tables WHERE table_schema=DATABASE() AND table_name='attributes'")
    all=$(sql "SELECT COALESCE(SUM(data_length),0) FROM information_schema.tables WHERE table_schema=DATABASE()")
    datadir=$(sql 'SELECT @@datadir')
    # MISP reads innodb_tmpdir first, but MariaDB's table copy sorts in tmpdir.
    tmpdir=$(sql 'SELECT @@tmpdir'); tmpdir=${tmpdir%%:*}
    if [ "${DB_KIND:-}" = MariaDB ] && [ -n "$(sql "SELECT COALESCE(@@innodb_tmpdir,'')" | grep -v '^NULL$')" ]; then
        block "MariaDB has innodb_tmpdir set. MISP would check the free space there, but MariaDB sorts in tmpdir ($tmpdir). Remove innodb_tmpdir from the MariaDB configuration and restart MariaDB."
    fi
    [ -n "$DB_TMP_ROOT" ] && tmpdir=$DB_TMP_ROOT
    # Upstream: 3.5 x attributes in total, 1.7 in the data directory and 1.9 in
    # tmpdir on MariaDB. MISP itself has been seen to ask for 2.5 in tmpdir.
    # MySQL 8.4 writes no sort files to tmpdir.
    need_data=$((attr * 17 / 10)) need_tmp=$((attr * 25 / 10))
    [ "${DB_KIND:-}" = MySQL ] && need_tmp=0
    need_backup=$((all * 4 / 10)) # compressed dump, on the safe side
    [ $RESUME -eq 1 ] && need_backup=0
    bdir=$BACKUP_ROOT
    while [ ! -d "$bdir" ]; do bdir=$(dirname "$bdir"); done
    DISK_LABEL="attributes table $(human "$attr"); conversion needs $(human $((need_data + need_tmp))), backup about $(human $need_backup)"

    # Add up the needs per file system, as several directories may share one
    declare -A need=() where=()
    add() { d=$(dev "$1"); need[$d]=$((${need[$d]:-0} + $2)); where[$d]="${where[$d]:-}${where[$d]:+, }$1"; }
    if [[ $DB_HOST =~ ^(localhost|127\.0\.0\.1|::1)$ ]] && [ -d "$datadir" ]; then
        add "$datadir" "$need_data"
        add "$tmpdir" "$need_tmp"
    else
        warn "The database is remote. Verify there: about $(human $need_data) free in its data directory and $(human $need_tmp) in its tmpdir."
    fi
    add "$bdir" "$need_backup"
    for d in "${!need[@]}"; do
        local have; have=$(avail "${where[$d]%%,*}")
        if [ "${have:-0}" -lt "${need[$d]}" ]; then
            if [ $SKIP_DISK -eq 1 ] || [ $RESUME -eq 1 ]; then # MISP checks each table again
                warn "Low disk space for ${where[$d]}: $(human "$have") free, $(human "${need[$d]}") estimated. If the shortage is in MariaDB's tmpdir, use --db-tmp-dir."
            else
                block "Not enough disk space for ${where[$d]}: $(human "$have") free, $(human "${need[$d]}") needed. If the shortage is in MariaDB's tmpdir ($tmpdir), use --db-tmp-dir. --skip-disk-check overrides."
            fi
        fi
    done
}

# Background jobs: are they on, and do they still use CakeResque? MISP 3.0 runs
# them with Supervisor only. [POST] #before-you-start and [JOBS]
check_workers() {
    if [ $RESUME -eq 1 ]; then
        BACKGROUND_JOBS=$(state_get BACKGROUND_JOBS) WAS_LIVE=$(state_get WAS_LIVE)
        MIGRATE_WORKERS=0
        return
    fi
    BACKGROUND_JOBS=$(get_setting MISP.background_jobs) || { block "MISP's console does not run; see $LOG."; return; }
    # An unfinished earlier run took the instance offline; remember the state before it.
    WAS_LIVE=$(state_get WAS_LIVE)
    if [ -z "$WAS_LIVE" ]; then
        WAS_LIVE=true
        [[ $(cake Admin live 2>>"$LOG") == *False* ]] && WAS_LIVE=false
    fi
    MIGRATE_WORKERS=0
    if truthy "$BACKGROUND_JOBS" && ! truthy "$(get_setting SimpleBackgroundJobs.enabled)"; then
        MIGRATE_WORKERS=1
    fi
    grep -lsE 'worker/start\.sh' /etc/rc.local /etc/crontab /etc/cron.d/* /var/spool/cron/crontabs/* 2>/dev/null |
        while read -r f; do echo "$f"; done >"$TMP/oldstart"
    [ -s "$TMP/oldstart" ] &&
        warn "worker/start.sh is still started from: $(xargs <"$TMP/oldstart"). Remove that entry; the file does not exist in 3.0."
    cake Admin redisReady >>"$LOG" 2>&1 || block "MISP cannot reach Redis; see $LOG."
}

# Is this session inside tmux or screen? A closed SSH session would otherwise
# stop the conversion halfway. [POST] #on-a-server, step 4, and [GUIDE] #steps, step 1
in_multiplexer() {
    [ -n "${TMUX:-}${STY:-}" ] && return 0
    { [ -t 0 ] || [ -t 1 ]; } || return 0 # no terminal to lose
    local pid=$$ comm
    while [ "${pid:-1}" -gt 1 ]; do
        comm=$(ps -o comm= -p "$pid")
        [[ $comm == tmux* || $comm == screen* || $comm == SCREEN* ]] && return 0
        pid=$(ps -o ppid= -p "$pid" | tr -d ' ')
    done
    return 1
}

# Packages that MISP 3.0 needs and that are not installed yet. The list follows
# the installers in [INST]; supervisor comes from [JOBS] #install-requirements.
find_missing_packages() {
    local p v=$TARGET_PHP
    PKGS=(git curl ca-certificates sudo python3 python3-venv python3-dev gcc make libfuzzy-dev
        "php$v-cli" "php$v-xml" "php$v-mysql" "php$v-mbstring" "php$v-curl" "php$v-redis"
        "php$v-zip" "php$v-intl" "php$v-bcmath" "php$v-gd" "php$v-gnupg" "php$v-apcu" "php$v-readline")
    ver_ge "$v" 8.5 || PKGS+=("php$v-opcache") # part of PHP itself from 8.5
    if [ "$WEB_MODE" = mod_php ]; then PKGS+=("libapache2-mod-php$v"); else PKGS+=("php$v-fpm"); fi
    truthy "${BACKGROUND_JOBS:-false}" && PKGS+=(supervisor)
    MISSING=()
    for p in "${PKGS[@]}"; do
        [ "$(dpkg-query -W -f='${db:Status-Status}' "$p" 2>/dev/null)" = installed ] || MISSING+=("$p")
    done
}

# Run every check, print the summary, and stop if anything blocks the upgrade
preflight() {
    say "${B}Preflight checks${N}"
    detect_os
    if detect_misp; then
        detect_php
        check_code
        check_downloads
        check_db
        check_disk
        check_workers
        [ -n "$TARGET_PHP" ] && find_missing_packages
    fi
    if [ $CHECK_ONLY -eq 0 ] && [ $SKIP_TMUX -eq 0 ] && ! in_multiplexer; then
        block "Not inside tmux or screen. A lost session would stop the conversion halfway (--skip-tmux-check overrides)."
    fi

    local none="none"
    say "  MISP            ${CUR_VERSION:-?} at $MISP_PATH -> $GIT_REF$([ $RESUME -eq 1 ] && echo ' (continuing an earlier run)')"
    say "  System          $OS_ID $OS_VER"
    say "  PHP             web ${OLD_PHP:-?} (${WEB_MODE:-?}), command line ${CLI_PHP:-?} -> ${TARGET_PHP:-?}"
    say "  Database        ${DB_LABEL:-?}"
    say "  Attributes      ${ATTR_ROWS:-?} rows"
    say "  Disk            ${DISK_LABEL:-not checked}"
    say "  Temporary files $TMP_ROOT ($(human "$(avail "$TMP_ROOT")") free)"
    say "  Workers         background jobs: ${BACKGROUND_JOBS:-?}$([ "${MIGRATE_WORKERS:-0}" = 1 ] && echo '; CakeResque will be replaced by Supervisor')"
    say "  To install      $([ ${#MISSING[@]} -gt 0 ] && echo "${MISSING[*]}" || echo $none)"
    [ "$OS_ID-$OS_VER" = debian-12 ] && [[ " ${MISSING[*]} " == *" php"* ]] &&
        say "                  (adds the third-party repository packages.sury.org, as upstream does)"
    [ -n "${EXTRA_COMPOSER:-}" ] && say "  Extra Composer  $(xargs <<<"$EXTRA_COMPOSER")"

    local i
    for i in "${WARNINGS[@]}"; do say "  ${Y}WARNING${N}  $i"; done
    for i in "${BLOCKERS[@]}"; do say "  ${R}BLOCKED${N}  $i"; done
    if [ ${#BLOCKERS[@]} -gt 0 ]; then
        say ""; say "Resolve the ${#BLOCKERS[@]} blocking item(s) above. Nothing was changed."
        exit 2
    fi
    say "  ${G}All checks passed.${N}"
}

##############################################################################
# SECTION 5: UPGRADE STEPS
#
# One function per step, in the order in which section 6 calls them. Each one
#   - returns 0 on success, or calls fail() and returns 1, which stops the run;
#   - puts a short result in DETAIL for the report ("SKIP:..." when not needed);
#   - can safely run again when a stopped upgrade is continued.
##############################################################################

# apt without questions; keeps configuration files that you have changed
apt_get() {
    run env DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 \
        apt-get -o DPkg::Lock::Timeout=300 -o Dpkg::Options::=--force-confold "$@"
}

# STEP: Install required packages
# References: [INST] for the distribution, [JOBS] #install-requirements
# Installs only what is missing.
s_packages() {
    [ ${#MISSING[@]} -eq 0 ] && { DETAIL="SKIP:all required packages are present"; return 0; }
    apt_get update || { fail "apt-get update failed."; return 1; }
    # Debian 12 ships PHP 8.2. Like INSTALL.debian12.sh in [INST], take PHP 8.3
    # from the third-party repository packages.sury.org.
    if [ "$OS_ID-$OS_VER" = debian-12 ] && ! apt-cache show "php$TARGET_PHP-cli" >/dev/null 2>&1; then
        run curl -fsSLo "$TMP/sury.deb" https://packages.sury.org/debsuryorg-archive-keyring.deb &&
            run dpkg -i "$TMP/sury.deb" || { fail "Could not add the packages.sury.org keyring."; return 1; }
        cat >/etc/apt/sources.list.d/php.sources <<'EOF'
Types: deb
URIs: https://packages.sury.org/php/
Suites: bookworm
Components: main
Signed-By: /usr/share/keyrings/debsuryorg-archive-keyring.gpg
EOF
        apt_get update || { fail "apt-get update failed for packages.sury.org."; return 1; }
    fi
    apt_get install -y --no-install-recommends "${MISSING[@]}" ||
        { fail "Package installation failed; see the log."; return 1; }
    PACKAGES_DONE=("${MISSING[@]}")
    DETAIL="${#MISSING[@]} package(s) installed"
}

# STEP: Activate PHP
# Reference: [POST] #before-you-start (PHP 8.3 or later)
# Switches the web server and the php command to the new version, if needed, and
# checks that the extensions MISP needs are loaded.
s_php() {
    local sapi key val old_ini new_ini tool lost mods
    if [ "$OLD_PHP" != "$TARGET_PHP" ]; then
        if [ "$WEB_MODE" = mod_php ]; then sapi=apache2; else sapi=fpm; fi
        old_ini=/etc/php/$OLD_PHP/$sapi/php.ini new_ini=/etc/php/$TARGET_PHP/$sapi/php.ini
        # Carry over the values that the MISP installer tunes.
        if [ -f "$old_ini" ] && [ -f "$new_ini" ]; then
            cp -p "$new_ini" "$new_ini.before-misp-upgrade"
            for key in upload_max_filesize post_max_size max_execution_time max_input_time memory_limit \
                session.sid_length session.use_strict_mode session.save_handler session.save_path; do
                val=$(sed -n "s/^$key *= *//p" "$old_ini" | tail -1)
                [ -n "$val" ] || continue
                sed -i "/^$key *=/d" "$new_ini"
                printf '%s = %s\n' "$key" "$val" >>"$TMP/ini.add"
            done
            if [ "$OS_ID-$OS_VER" = ubuntu-26.04 ]; then
                # apache2.service denies executable memory there; upstream turns JIT off
                sed -i '/^pcre\.jit *=/d;/^opcache\.jit_buffer_size *=/d' "$new_ini"
                printf 'pcre.jit = 0\nopcache.jit_buffer_size = 0\n' >>"$TMP/ini.add"
            fi
            [ -f "$TMP/ini.add" ] && { printf '\n[PHP]\n; carried over from PHP %s\n' "$OLD_PHP"; cat "$TMP/ini.add"; } >>"$new_ini"
        fi
        # Switch Apache from the old PHP version to the new one
        if [ "$WEB_MODE" = mod_php ]; then
            run a2dismod "php$OLD_PHP"
            run a2enmod "php$TARGET_PHP" || { fail "Could not enable PHP $TARGET_PHP in Apache."; return 1; }
        else
            run a2disconf "php$OLD_PHP-fpm"
            run a2enconf "php$TARGET_PHP-fpm" || { fail "Could not enable PHP-FPM $TARGET_PHP in Apache."; return 1; }
            run systemctl enable --now "php$TARGET_PHP-fpm"
        fi
        run systemctl restart apache2 || { fail "Apache did not restart with PHP $TARGET_PHP."; return 1; }
        lost=$(comm -23 <("php$OLD_PHP" -m 2>/dev/null | sort -u) <("php$TARGET_PHP" -m 2>/dev/null | sort -u) | xargs)
        [ -n "$lost" ] && warn "PHP extensions loaded in $OLD_PHP but not in $TARGET_PHP: $lost. Rebuild those you need with pecl."
    fi
    # The php command must be the new version too: Console/cake uses it
    if [ "$(php -r 'echo PHP_MAJOR_VERSION, ".", PHP_MINOR_VERSION;')" != "$TARGET_PHP" ]; then
        for tool in php phpize php-config; do
            [ -x "/usr/bin/$tool$TARGET_PHP" ] && run update-alternatives --set $tool "/usr/bin/$tool$TARGET_PHP"
        done
        CLI_PHP=$(php -r 'echo PHP_MAJOR_VERSION, ".", PHP_MINOR_VERSION;')
        [ "$CLI_PHP" = "$TARGET_PHP" ] || { fail "The php command is still version $CLI_PHP, not $TARGET_PHP."; return 1; }
    fi
    lost='' mods=$(php -m)
    for key in curl dom json mbstring pdo_mysql redis simplexml xml; do
        grep -qix "$key" <<<"$mods" || lost+=" $key"
    done
    [ -z "$lost" ] || { fail "PHP $TARGET_PHP lacks required extensions:$lost"; return 1; }
    if [ "$OLD_PHP" = "$TARGET_PHP" ]; then DETAIL="PHP $TARGET_PHP already in use"; else DETAIL="switched from $OLD_PHP to $TARGET_PHP"; fi
}

# STEP: Check file ownership
# Reference: [POST] #on-a-server runs git, composer and pip as www-data
s_ownership() {
    # git, Composer and pip run as the web server user and need write access.
    local other
    other=$(find "$MISP_PATH" ! -user "$WEB_USER" -print -quit 2>/dev/null)
    [ -z "$other" ] && { DETAIL="SKIP:all files belong to $WEB_USER"; return 0; }
    run chown -R "$WEB_USER:" "$MISP_PATH" || { fail "chown failed."; return 1; }
    DETAIL="files now belong to $WEB_USER (first exception was $other)"
}

# Read one value from the [inet_http_server] section of the Supervisor settings
supervisor_ini() { sed -n "/^\[inet_http_server\]/,/^\[/s/^$1 *= *//p" /etc/supervisor/supervisord.conf | head -1; }

# STEP: Move workers to Supervisor
# Reference: [JOBS], required by [POST] #before-you-start
# Replaces CakeResque with Supervisor while MISP is still on 2.5. Skipped when
# Supervisor is in use already, or when background jobs are off.
s_workers() {
    if [ "$MIGRATE_WORKERS" -eq 0 ]; then
        DETAIL="SKIP:already on Supervisor"
        [ $RESUME -eq 1 ] && DETAIL="SKIP:done in an earlier run"
        truthy "$BACKGROUND_JOBS" || DETAIL="SKIP:background jobs are turned off"
        return 0
    fi
    local user pass port q n k conf=/etc/supervisor/conf.d/misp-workers.conf main=/etc/supervisor/supervisord.conf
    # [JOBS] #install-requirements, item 3: let MISP talk to Supervisor, on this
    # host only, with a random password
    if ! grep -q '^\[inet_http_server\]' $main; then
        cp -p $main "$main.before-misp-upgrade"
        pass=$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')
        printf '\n[inet_http_server]\nport=127.0.0.1:9001\nusername=supervisor\npassword=%s\n' "$pass" >>$main
        chmod 0600 $main
    fi
    user=$(supervisor_ini username) pass=$(supervisor_ini password) port=$(supervisor_ini port); port=${port##*:}

    # [JOBS] #install-requirements, item 4: define the MISP workers
    if ! grep -rqs '^\[group:misp-workers\]' /etc/supervisor/; then
        {
            printf '[group:misp-workers]\nprograms=default,email,cache,prio,update,scheduler\n'
            for q in default prio email update cache scheduler; do
                n=5; k="start_worker $q"
                [ $q = update ] && n=1
                [ $q = scheduler ] && { n=1; k=scheduler_worker; }
                cat <<EOF

[program:$q]
directory=$MISP_PATH
command=$CAKE $k
process_name=%(program_name)s_%(process_num)02d
numprocs=$n
autostart=true
autorestart=true
redirect_stderr=false
stderr_logfile=$APP/tmp/logs/misp-workers-errors.log
stdout_logfile=$APP/tmp/logs/misp-workers.log
user=$WEB_USER
EOF
            done
        } >$conf
    fi

    # [JOBS] #misp-config, item 8
    # Stop the CakeResque workers. Their systemd unit is misp-workers.service.
    if systemctl cat misp-workers.service >/dev/null 2>&1; then
        run systemctl disable --now misp-workers.service || warn "Could not disable the old misp-workers.service."
    fi
    [ -f "$APP/Console/worker/stop.sh" ] && run as_web bash "$APP/Console/worker/stop.sh"

    # [JOBS] #misp-config, items 1 to 4: the settings of the SimpleBackgroundJobs tab.
    # The new queue uses the same Redis server as MISP itself.
    local pair name value
    for pair in "redis_host=$(get_setting MISP.redis_host)" "redis_port=$(get_setting MISP.redis_port)" \
        "redis_database=$(get_setting MISP.redis_database)" "redis_password=$(get_setting MISP.redis_password)" \
        "redis_namespace=background_jobs" "supervisor_host=localhost" "supervisor_port=${port:-9001}" \
        "supervisor_user=$user" "supervisor_password=$pass" "enabled=1"; do
        name=${pair%%=*} value=${pair#*=}
        [ -z "$value" ] && [ "$name" != redis_password ] && continue
        log "setSetting SimpleBackgroundJobs.$name" # value not logged
        cake Admin setSetting "SimpleBackgroundJobs.$name" "$value" >"$TMP/set.out" 2>&1 ||
            { grep -v -i password "$TMP/set.out" >>"$LOG"; fail "Could not set SimpleBackgroundJobs.$name."; return 1; }
    done
    # [JOBS] #misp-config, items 5 and 6: restart Supervisor, check the workers
    run systemctl enable supervisor
    run systemctl restart supervisor || { fail "Supervisor did not start; see the log."; return 1; }
    wait_workers 60 || { fail "The Supervisor workers did not start; see $APP/tmp/logs/misp-workers-errors.log."; return 1; }
    warn "Jobs still waiting in the old CakeResque queue were not carried over. Check Administration > Jobs for unfinished jobs."
    DETAIL="CakeResque replaced by Supervisor ($WORKERS workers running)"
}

# Sets WORKERS to "running/total".
count_workers() {
    local out
    out=$(supervisorctl status 'misp-workers:*' 2>/dev/null | grep '^misp-workers:')
    WORKERS=$(grep -c ' RUNNING ' <<<"$out")/$(grep -c . <<<"$out")
}
# Wait up to $1 seconds until every worker is running
wait_workers() {
    local t=0
    while :; do
        count_workers
        [[ $WORKERS != 0/* && ${WORKERS%/*} == "${WORKERS#*/}" ]] && return 0
        [ $t -ge "$1" ] && return 1
        sleep 2; t=$((t + 2))
    done
}

# STEP: Take MISP offline
# Reference: [GUIDE] #steps, step 1. runUpgrade does this as well; doing it
# before the backup means that the backup misses nothing.
s_offline() {
    [ $RESUME -eq 1 ] && { DETAIL="SKIP:done in an earlier run"; return 0; }
    install -d -m 0700 "$BACKUP_ROOT" || { fail "Cannot create $BACKUP_ROOT."; return 1; }
    # Remember the starting point, for the report and for a continued run
    rm -f "$STATE_FILE"
    state_set WAS_LIVE "$WAS_LIVE" && state_set BACKGROUND_JOBS "$BACKGROUND_JOBS" &&
        state_set OLD_VERSION "$OLD_VERSION" && state_set OLD_COMMIT "$OLD_COMMIT" &&
        state_set OLD_BRANCH "$OLD_BRANCH" &&
        state_set EXTRA_COMPOSER "$(xargs <<<"${EXTRA_COMPOSER:-}")" ||
        { fail "Cannot write $STATE_FILE."; return 1; }
    STAGE=offline
    run cake Admin live 0 || { fail "MISP could not be taken offline."; return 1; }
    if truthy "$BACKGROUND_JOBS"; then
        count_workers
        if [ "${WORKERS#*/}" -gt 0 ]; then
            run supervisorctl stop 'misp-workers:*' || { fail "The workers could not be stopped."; return 1; }
            DETAIL="MISP offline, workers stopped"
        else
            warn "No local Supervisor group 'misp-workers'. If the workers run elsewhere, stop them before you continue."
            DETAIL="MISP offline"
        fi
    else
        DETAIL="MISP offline"
    fi
}

# STEP: Back up database and configuration
# Reference: [POST] #on-a-server, step 1. The backup is the only way
# back to 2.5. Script addition: configuration, Supervisor settings, local code
# changes and a RESTORE.txt with the rollback commands.
s_backup() {
    [ $RESUME -eq 1 ] && { DETAIL="SKIP:using the backup of the earlier run"; return 0; }
    local dump tables found extra=()
    BACKUP_DIR=$BACKUP_ROOT/$TS
    dump=$BACKUP_DIR/database.sql.gz
    install -d -m 0700 "$BACKUP_DIR" || { fail "Cannot create $BACKUP_DIR."; return 1; }

    # Without --databases, so that the dump can be restored under another name.
    [[ $("$DB_DUMP" --help 2>/dev/null) == *--no-tablespaces* ]] && extra+=(--no-tablespaces)
    log "dumping $DB_NAME"
    (umask 077
        "$DB_DUMP" --defaults-file="$TMP/my.cnf" --single-transaction --quick --routines --triggers \
            --hex-blob --default-character-set=utf8mb4 "${extra[@]}" "$DB_NAME" 2>>"$LOG" | gzip -c >"$dump") ||
        { fail "The database dump failed; see the log."; return 1; }
    # Check the dump: intact archive, complete, and every table present
    gzip -t "$dump" 2>>"$LOG" && [[ $(zcat "$dump" | tail -3) == *'Dump completed'* ]] ||
        { fail "The database dump is incomplete."; return 1; }
    tables=$(sql "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema=DATABASE() AND table_type='BASE TABLE'")
    found=$(zcat "$dump" | grep -ac '^CREATE TABLE')
    [ "$tables" = "$found" ] || { fail "The dump holds $found of $tables tables."; return 1; }

    # Configuration, encryption keys and custom images
    (umask 077
        cd "$MISP_PATH" || exit 1
        items=(app/Config)
        for f in .gnupg app/webroot/gpg.asc app/webroot/img/orgs app/webroot/img/custom app/files/img; do
            [ -e "$f" ] && items+=("$f")
        done
        tar -czf "$BACKUP_DIR/config.tar.gz" "${items[@]}") >>"$LOG" 2>&1 ||
        { fail "The configuration backup failed."; return 1; }
    [ -d /etc/supervisor ] && run tar -C / -czf "$BACKUP_DIR/supervisor.tar.gz" etc/supervisor
    cp -p "$APP/composer.json" "$BACKUP_DIR/" 2>/dev/null
    cp -p "$APP/composer.lock" "$BACKUP_DIR/" 2>/dev/null
    gitw diff --binary --ignore-submodules=all HEAD >"$BACKUP_DIR/local-changes.patch" 2>>"$LOG"
    gitw log --format=email -p HEAD --not --remotes --tags >"$BACKUP_DIR/local-commits.patch" 2>>"$LOG"
    cat >"$BACKUP_DIR/RESTORE.txt" <<EOF
Return this instance to MISP $OLD_VERSION (commit $OLD_COMMIT)

This discards everything entered into MISP after $TS.
app/files (attachments) is not part of this backup; the upgrade does not remove it.

  sudo systemctl stop $WEB_SERVICE
  sudo supervisorctl stop 'misp-workers:*'
  # As a database administrator: recreate the database empty, then load the dump.
  sudo mysql -e 'DROP DATABASE \`$DB_NAME\`; CREATE DATABASE \`$DB_NAME\`;'
  zcat $dump | sudo mysql $DB_NAME
  cd $MISP_PATH
  sudo -u $WEB_USER git checkout --force ${OLD_BRANCH:-$OLD_COMMIT}
  sudo -u $WEB_USER git submodule update --init --recursive
  sudo tar -xzf $BACKUP_DIR/config.tar.gz -C $MISP_PATH
  sudo cp -p $BACKUP_DIR/composer.json $BACKUP_DIR/composer.lock app/
  cd app && sudo -u $WEB_USER composer install --no-dev
  sudo -u $WEB_USER rm -f $APP/tmp/cache/models/myapp* $APP/tmp/cache/persistent/myapp*
  sudo systemctl restart supervisor $WEB_SERVICE
  sudo -u $WEB_USER $CAKE Admin live 1
EOF
    chmod 0600 "$BACKUP_DIR"/*
    DETAIL="$(human "$(stat -c %s "$dump")") dump, $tables tables, integrity checked"
    if [ $TEST_RESTORE -eq 1 ]; then
        test_restore "$dump" || return 1
        DETAIL+=", test restore passed"
    else
        DETAIL+="; not test-restored"
    fi
    state_set BACKUP_DIR "$BACKUP_DIR" && state_set BACKUP_OK 1
}

# --test-restore: load the dump into a scratch database, compare the number of
# attributes, and drop it again. [POST] #on-a-server, step 1, asks for a restore check.
test_restore() {
    local scratch=misp_restore_test_$$ rows rc=0
    log "test restore into $scratch"
    "$DB_CLIENT" -e "CREATE DATABASE $scratch" >>"$LOG" 2>&1 ||
        { fail "Test restore: root cannot create a database through the local socket."; return 1; }
    zcat "$1" | "$DB_CLIENT" $scratch >>"$LOG" 2>&1 || rc=1
    rows=$("$DB_CLIENT" -N -B -e "SELECT COUNT(*) FROM $scratch.attributes" 2>>"$LOG")
    "$DB_CLIENT" -e "DROP DATABASE $scratch" >>"$LOG" 2>&1
    # Compare with the offline database, not with the preflight count.
    [ $rc -eq 0 ] && [ "$rows" = "$(sql 'SELECT COUNT(*) FROM attributes')" ] ||
        { fail "Test restore: the restored database does not match."; return 1; }
}

# Wait up to two minutes until the database answers after a restart
wait_db() {
    local t
    for ((t = 0; t < 120; t += 2)); do
        "$DB_CLIENT" --defaults-file="$TMP/my.cnf" -e 'SELECT 1' >/dev/null 2>&1 && return 0
        sleep 2
    done
    return 1
}

# STEP: Set MariaDB temporary directory (only with --db-tmp-dir)
# Reference: [GUIDE] #how-long-it-takes-and-what-it-needs, "Free disk"
# MariaDB sorts the new indexes in its tmpdir, which can only be changed with a
# restart. innodb_tmpdir is no substitute: MISP checks the space there, but
# MariaDB 10.11 still sorts in tmpdir and the rebuild fails.
s_dbtmp() {
    local dir=$DB_TMP_ROOT/misp-mariadb-tmp old
    [ -z "$DB_TMP_ROOT" ] && { DETAIL="SKIP:unchanged ($(sql 'SELECT @@tmpdir'))"; return 0; }
    old=$(sql 'SELECT @@tmpdir')
    if [ "$old" != "$dir" ]; then
        # A restart would break off a statement left over from an interrupted run.
        if [ "$(sql "SELECT COUNT(*) FROM information_schema.PROCESSLIST WHERE ID<>CONNECTION_ID() AND INFO REGEXP '^(ALTER TABLE|CREATE.* INDEX)'")" != 0 ]; then
            fail "The database is still running an ALTER TABLE or CREATE INDEX. Wait until it has finished, then run the script again."
            return 1
        fi
        run install -d -m 0700 -o mysql -g mysql "$dir" || { fail "Cannot create $dir."; return 1; }
        printf '# Written by upgrade-misp-3.0.sh for the MISP 3.0 conversion\n[mariadbd]\ntmpdir = "%s"\n' "$dir" >"$DB_TMP_CONF"
        chmod 0644 "$DB_TMP_CONF"
        if ! run systemctl restart mariadb || ! wait_db || [ "$(sql 'SELECT @@tmpdir')" != "$dir" ]; then
            rm -f "$DB_TMP_CONF"
            run systemctl restart mariadb; wait_db
            fail "MariaDB did not accept $dir as its tmpdir. The setting was removed again; see the log and: journalctl -u mariadb"
            return 1
        fi
    fi
    DETAIL="MariaDB restarted, tmpdir is now $dir"
}

# STEP: Update the code
# Reference: [POST] #on-a-server, step 2: git fetch, git checkout 3.0, git submodule update
s_code() {
    [[ $STAGE == database || $STAGE == converted ]] || STAGE=code
    local target
    # --ref may name a branch (the default, 3.0) or a release tag
    if gitw ls-remote --exit-code --heads origin "$GIT_REF" >>"$LOG" 2>&1; then
        run gitw fetch --no-recurse-submodules origin "+refs/heads/$GIT_REF:refs/remotes/origin/$GIT_REF" ||
            { fail "git fetch failed; see the log."; return 1; }
        target=(-B "$GIT_REF" "origin/$GIT_REF")
    else
        run gitw fetch --no-recurse-submodules origin "+refs/tags/$GIT_REF:refs/tags/$GIT_REF" ||
            { fail "git fetch failed; see the log."; return 1; }
        target=(--detach "refs/tags/$GIT_REF")
    fi
    # The preflight has established that these changes may go; a patch is kept.
    run gitw reset --hard HEAD || { fail "git reset failed; see the log."; return 1; }
    run gitw checkout "${target[@]}" || { fail "git checkout of $GIT_REF failed; see the log."; return 1; }
    run gitw submodule sync --recursive
    run gitw submodule update --init --recursive || { fail "The submodule update failed; see the log."; return 1; }
    NEW_VERSION=$(misp_version)
    [[ $NEW_VERSION == 3.* ]] || { fail "$GIT_REF contains MISP $NEW_VERSION, not 3.x."; return 1; }
    DETAIL="$OLD_VERSION -> $NEW_VERSION ($(gitw rev-parse --short HEAD))"
}

# STEP: Install Composer dependencies
# Reference: [POST] #on-a-server, step 2: composer install --no-dev --no-interaction
s_composer() {
    local composer extra=()
    composer=$(command -v composer)
    if [ -z "$composer" ] || [[ $(as_web php "$composer" --version 2>/dev/null) != *'version 2.'* ]]; then
        composer=$APP/composer.phar # shipped with MISP
    fi
    # The 2.5 lock file pins packages that 3.0 no longer uses; a copy is in the backup.
    cmp -s "$APP/composer.lock" "$BACKUP_DIR/composer.lock" && rm -f "$APP/composer.lock"
    run as_web php "$composer" --working-dir="$APP" install --no-dev --no-interaction --prefer-dist ||
        { fail "composer install failed; see the log. Is repo.packagist.org reachable?"; return 1; }
    # Script addition: put back packages that were added by hand
    EXTRA_COMPOSER=$(state_get EXTRA_COMPOSER | tr ' ' '\n')
    if [ -n "${EXTRA_COMPOSER:-}" ]; then
        mapfile -t extra < <(grep . <<<"$EXTRA_COMPOSER")
        if run as_web php "$composer" --working-dir="$APP" require --update-no-dev --no-interaction "${extra[@]}"; then
            DETAIL="installed, with ${#extra[@]} extra package(s) kept"
        else
            warn "These extra Composer packages could not be reinstalled: ${extra[*]}. Features that use them (for example OIDC or S3) will fail."
            DETAIL="dependencies installed, but not the extra packages"
        fi
    else
        DETAIL="dependencies installed"
    fi
}

# STEP: Install Python dependencies
# Reference: [POST] #on-a-server, step 2: venv/bin/pip install -r requirements.txt
# Script addition: creates the venv when it is missing or broken.
s_python() {
    local venv=$MISP_PATH/venv created=0
    if ! as_web "$venv/bin/python" -m pip --version >>"$LOG" 2>&1; then
        [ -e "$venv" ] && { run mv "$venv" "$venv.broken-$TS" || { fail "Could not move the old venv away."; return 1; }; }
        run as_web python3 -m venv "$venv" || { fail "Could not create the Python environment."; return 1; }
        created=1
    fi
    (cd "$MISP_PATH" && run as_web "$venv/bin/python" -m pip install --disable-pip-version-check -r requirements.txt) ||
        { fail "pip install failed; see the log. Is pypi.org reachable?"; return 1; }
    if [ $created -eq 1 ]; then
        NEW_VENV=1
        DETAIL="new environment created, requirements installed"
    else
        DETAIL="requirements installed"
    fi
}

# STEP: Convert the database. This is the long step, and the point of no return.
# References: [POST] #on-a-server, step 3 (migrationStatus) and step 4 (runUpgrade)
#             [GUIDE] #steps, step 1
#             [GUIDE] #attribute-values-move-to-a-value-table-misp-30
# If it stops, MISP stays offline and a new run continues where it stopped.
s_convert() {
    local c rc
    # Review what is pending: cake Admin migrationStatus
    c=$(migration_counts) || { fail "Console/cake Admin migrationStatus failed; see the log."; return 1; }
    read -r PENDING _ <<<"$c"
    run cake Admin migrationStatus
    STAGE=database
    state_set STAGE database
    printf '\n      %s pending migrations; live output follows\n' "$PENDING"
    # Show progress on the terminal; the log keeps every line.
    cake Admin runUpgrade 2>&1 9>&- | tee -a "$LOG" |
        sed -u -e '/^ *Watch it:/d;/^applied /d' -e 's/^/      /'
    # Success means exit code 0 and nothing pending or failed in the ledger
    rc=${PIPESTATUS[0]}
    printf '  %-44s ' "Convert the database (runUpgrade)"
    c=$(migration_counts) || { fail "The migration status cannot be read after runUpgrade."; return 1; }
    local p f d a; read -r p f d a <<<"$c"
    if [ "$rc" -ne 0 ] && tail -n 40 "$LOG" | grep "sort files needs about" >/dev/null; then
        fail "MariaDB's temporary directory ($(sql 'SELECT @@tmpdir')) is too small for the conversion. Run this script again with --db-tmp-dir DIR, where DIR is on a file system with enough free space. The amount is in the message above."
        return 1
    fi
    [ "$rc" -eq 0 ] && [ "$((p + f))" -eq 0 ] ||
        { fail "runUpgrade stopped (exit code $rc; $p pending, $f failed). The cause is above and in the log."; return 1; }
    STAGE=converted
    state_set STAGE converted
    [ "$d" -gt 0 ] && warn "$d migration(s) are deferred. See: Console/cake Admin migrationStatus"
    DETAIL="$PENDING migrations were pending, $a applied in total"
}

# STEP: Restart web server and go live
# References: [POST] #on-a-server, step 5, and [GUIDE] #steps, step 2
# The restart clears PHP caches that still hold the old database layout.
s_restart() {
    run systemctl restart "$WEB_SERVICE" || { fail "$WEB_SERVICE did not restart. Restart it by hand; stale caches break pages."; return 1; }
    [ "${NEW_VENV:-0}" -eq 1 ] && { run cake Admin setSetting MISP.python_bin "$MISP_PATH/venv/bin/python" ||
        warn "Set MISP.python_bin to $MISP_PATH/venv/bin/python by hand."; }
    # runUpgrade brings the instance live, except when it had nothing left to do.
    if [ "$WAS_LIVE" = true ]; then
        run cake Admin live 1 || { fail "MISP could not be brought back online."; return 1; }
        DETAIL="$WEB_SERVICE restarted, MISP live"
    else
        run cake Admin live 0
        warn "MISP was offline before the upgrade and has been left offline. Bring it back with: Console/cake Admin live 1"
        DETAIL="$WEB_SERVICE restarted, MISP left offline"
    fi
    if truthy "$BACKGROUND_JOBS"; then
        count_workers
        if [ "${WORKERS#*/}" -gt 0 ] && [ "${WORKERS%/*}" != "${WORKERS#*/}" ]; then
            run supervisorctl start 'misp-workers:*'
        fi
    fi
}

# STEP: Verify the result
# Reference: [GUIDE] #schema-monitoring-after-the-migration-ledger
# Script addition: also checks the workers, the live status and the login page.
s_verify() {
    local p f d a url code diag
    NEW_VERSION=$(misp_version)
    read -r p f d a <<<"$(migration_counts)"
    FINAL_MIGRATIONS="${a:-?} applied, ${p:-?} pending, ${f:-?} failed, ${d:-?} deferred"
    [ "${p:-1}" -eq 0 ] && [ "${f:-1}" -eq 0 ] || { fail "Migrations are incomplete: $FINAL_MIGRATIONS"; return 1; }
    diag=$(cake Admin schemaDiagnostics 2>&1); printf '%s\n' "$diag" >>"$LOG"
    grep -q 'legacy updates pending' <<<"$diag" && { fail "Legacy database updates are still pending."; return 1; }

    if truthy "$BACKGROUND_JOBS"; then
        wait_workers 60 || warn "Not every worker is running ($WORKERS). Check: supervisorctl status 'misp-workers:*'"
        FINAL_WORKERS="$WORKERS running"
        [[ $(supervisorctl status 'misp-workers:*' 2>/dev/null) == *:scheduler* ]] ||
            warn "Supervisor has no 'scheduler' worker, which scheduled tasks need. Add it as shown in docs/background-jobs-migration-guide.md."
    else
        FINAL_WORKERS="background jobs are turned off"
    fi

    if [[ $(cake Admin live 2>>"$LOG") == *False* ]]; then FINAL_LIVE=no; else FINAL_LIVE=yes; fi
    url=$(get_setting MISP.baseurl); url=${url:-https://localhost}
    code=$(curl -ksS -L --max-time 60 -o /dev/null -w '%{http_code}' "$url/users/login" 2>>"$LOG")
    FINAL_HTTP="HTTP $code from $url/users/login"
    [ "$code" = 200 ] || warn "The login page returned HTTP $code instead of 200. Check it in a browser."
    [ -n "$(sql 'SELECT COUNT(*) FROM attribute_values')" ] || { fail "The attribute_values table cannot be read."; return 1; }
    DETAIL="MISP $NEW_VERSION, no pending or failed migrations"
}

##############################################################################
# SECTION 6: MAIN PROGRAM
#
# Preflight, confirmation, then the steps in order. A step that fails ends the
# script, and on_exit writes the report.
##############################################################################

MISSING=()
preflight
[ $CHECK_ONLY -eq 1 ] && { say ""; say "Check only: nothing was changed."; exit 0; }

# Ask for confirmation, unless --yes was given.
# Times quoted: [GUIDE] #how-long-it-takes-and-what-it-needs
if [ $ASSUME_YES -eq 0 ]; then
    cat <<EOF

${B}This upgrade is one-way.${N} MISP goes offline until it finishes. Upstream reports
under ten minutes for 2 million attributes and five hours or more for 100 million.
Rehearse it on a copy of this server before you run it in production.

EOF
    read -r -p "Type 'upgrade' to continue: " answer || answer=
    [ "$answer" = upgrade ] || { echo "Cancelled. Nothing was changed."; exit 0; }
fi

# From here on the system is changed. A continued run picks up its old STAGE.
STARTED=1
[ $RESUME -eq 1 ] && STAGE=$(state_get STAGE) && STAGE=${STAGE:-code}
say ""
say "${B}Upgrading (log: $LOG)${N}"
# Prepare the server. MISP 2.5 stays online, apart from short restarts.
step "Install required packages" s_packages
step "Activate PHP $TARGET_PHP" s_php
step "Check file ownership" s_ownership
step "Move workers to Supervisor" s_workers
# Go offline and save everything. MISP is still 2.5 after this block.
step "Take MISP offline" s_offline
step "Back up database and configuration" s_backup
step "Set MariaDB temporary directory" s_dbtmp
# Install MISP 3.0 and convert the database
step "Update the code to $GIT_REF" s_code
step "Install Composer dependencies" s_composer
step "Install Python dependencies" s_python
step "Convert the database (runUpgrade)" s_convert
# Return to service and check the result
step "Restart web server and go live" s_restart
step "Verify the result" s_verify

# Done. The state file moves into the backup, so a later run starts afresh.
RESULT=SUCCESS
[ ${#WARNINGS[@]} -gt 0 ] && RESULT="SUCCESS WITH WARNINGS"
mv "$STATE_FILE" "$BACKUP_DIR/state" 2>/dev/null
exit 0
