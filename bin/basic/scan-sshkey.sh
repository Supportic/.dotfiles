#!/usr/bin/env bash
# Sequential SSH public-key scanning and rotation.
if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
    printf 'Error: Bash 4.4 or newer is required.\n' >&2; exit 1
fi
set -u
umask 077
export LC_ALL=C

SEARCH_KEY=""
REPLACE_KEY=""
MODE=check
DRY_RUN=0
VERBOSE=0
SSH_TIMEOUT=60
KEY_FILE='~/.ssh/authorized_keys'
TARGET_USER=''
MAX_SIZE=33554432
HOSTS=()
DISCOVERY_FAILED=0
LOG_FAILED=0
LOG_FILE=''

usage() {
    cat <<'HELP'
Usage: scan-ssh.sh [OPTIONS]
Scan concrete SSH config hosts sequentially. Match key type and data, not comments.
  -k, --key KEY             Public key to find (required unless hardcoded).
  -d, --delete              Remove all occurrences of the key, unless doing so
                            leaves no unrestricted, validated ordinary public key in the file.
  -r, --replace KEY         Replace all occurrences; retain existing key options.
                            Cannot be combined with --delete.
  -n, --dry-run             Report planned changes without modifying authorized_keys.
  -H, --host DESTINATION    Select an SSH alias, hostname, IP or user@host; repeatable.
  -u, --target-user USER    Optional: restrict a root scan to one named account.
  --timeout SECONDS         Overall SSH timeout (default: 60).
  --authorized-keys PATH    Remote path, absolute or relative to the scanned user's home.
                            Default: ~/.ssh/authorized_keys
  -v, --verbose             Show detailed results and save SSH diagnostics in a private log.
  -h, --help                Show this help.

Examples:
  ./scan-ssh.sh -k "$(cat old.pub)"
  ./scan-ssh.sh -k "$(cat old.pub)" -d --dry-run
  ./scan-ssh.sh -k "$(cat old.pub)" -r "$(cat new.pub)" -H server01
  ./scan-ssh.sh -k "$(cat old.pub)" -H root@server01 -u deploy
  ./scan-ssh.sh -k "$(cat old.pub)" -d -H root@server01 -u deploy -n

Root scans all discoverable account homes (including service accounts); other
sessions scan only their own HOME. Shared key paths are processed once.
An absolute --authorized-keys path selects one file, not a file per account.
If the process UID is unavailable, only a HOME check is possible.
Updates require a trusted SSH host key, supported Linux and local filesystem.
User-owned key files are updated with runuser when connected as root.
Deletion requires another validated unrestricted ordinary key in each file.
Updates preserve metadata and use locking, change checks and atomic rename.
No automatic backup or prompt. FreeBSD and managed appliances are check-only.
Read-only checks do not require stat or key-validation tools on the remote.
Only selected key files are scanned, not custom/external SSH key sources.
Ctrl+C stops after the current host and prints the partial summary.
Exit: 0 successful scan (including MISS), 1 operational failure, 2 invalid
arguments, 130 interrupted (143 for TERM).
HELP
}
arg_error() { printf 'Error: %s\n' "$*" >&2; exit 2; }
fatal() { printf 'Error: %s\n' "$*" >&2; exit 1; }
need_value() {
    [[ $# -ge 2 && -n ${2//[[:space:]]/} && $2 != -* ]] || arg_error "$1 requires a nonempty value."
}
# Limit destinations to literal host/user/IP characters; no shell metacharacters.
valid_host() { [[ $1 =~ ^[A-Za-z0-9_:][A-Za-z0-9_.@:%+:-]*$ && $1 != *'@' && $1 != *'@@'* ]]; }
while (( $# )); do
    case $1 in
        -k|--key) need_value "$@"; SEARCH_KEY=$2; shift 2 ;;
        -d|--delete) [[ $MODE != replace ]] || arg_error '--delete and --replace cannot be combined.'; MODE=delete; shift ;;
        -r|--replace) need_value "$@"; [[ $MODE != delete ]] || arg_error '--delete and --replace cannot be combined.'; MODE=replace; REPLACE_KEY=$2; shift 2 ;;
        -n|--dry-run) DRY_RUN=1; shift ;;
        -H|--host) need_value "$@"; valid_host "$2" || arg_error 'Invalid concrete SSH destination.'; HOSTS+=("$2"); shift 2 ;;
        -u|--target-user) need_value "$@"; [[ -z $TARGET_USER ]] || arg_error 'Specify --target-user only once.'; TARGET_USER=$2; shift 2 ;;
        --timeout) need_value "$@"; SSH_TIMEOUT=$2; shift 2 ;;
        --authorized-keys) need_value "$@"; KEY_FILE=$2; shift 2 ;;
        -v|--verbose) VERBOSE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) arg_error "Unknown argument: $1. Use --help." ;;
    esac
done
[[ $SSH_TIMEOUT =~ ^[1-9][0-9]{0,8}$ ]] || arg_error '--timeout must be a positive integer (up to 999999999 seconds).'
[[ $KEY_FILE != *[[:cntrl:]]* && ${KEY_FILE##*/} != '' && ${KEY_FILE##*/} != . && ${KEY_FILE##*/} != .. ]] || arg_error 'Invalid authorized_keys path.'
if [[ -n $TARGET_USER ]]; then
    [[ $TARGET_USER =~ ^[A-Za-z0-9_][A-Za-z0-9_.@-]*[$]?$ ]] || arg_error 'Invalid --target-user account name; specify a literal Linux username.'
fi
for cmd in ssh ssh-keygen timeout mktemp cat rm awk date compgen sort tr; do
    command -v "$cmd" >/dev/null 2>&1 || fatal "Required local command not found: $cmd"
done
LOCAL_WORK=$(mktemp -d "${TMPDIR:-/tmp}/scan-ssh.XXXXXXXX") || fatal 'Cannot create private local temporary directory.'
trap 'rm -rf -- "$LOCAL_WORK"' EXIT
STOP_CODE=0
WAIT_INTERRUPTED=0
exec {CONSOLE_ERR}>&2
request_stop() {
    WAIT_INTERRUPTED=1
    if (( STOP_CODE == 0 )); then
        STOP_CODE=$1
        printf '\nStopping after the current host.\n' >&"$CONSOLE_ERR"
    fi
}
trap 'request_stop 130' INT
trap 'request_stop 143' TERM
trap 'request_stop 129' HUP
wait_for_command() {
    local pid code
    # GNU timeout runs the command in a separate process group; wait is
    # interruptible, but a stop request does not terminate the active SSH job.
    ( trap '' INT QUIT; exec "$@" ) <&0 &
    pid=$!
    while :; do
        WAIT_INTERRUPTED=0
        wait "$pid"; code=$?
        (( WAIT_INTERRUPTED )) || return "$code"
    done
}

# Data is passed literally; do not evaluate public key comments or paths.
validate_key() {
    local value=$1 label=$2 type blob comment clean
    clean=${value#"${value%%[!$' \t']*}"}
    clean=${clean%"${clean##*[!$' \t']}"}
    [[ -n $clean && ${#clean} -le 8192 ]] || arg_error "$label must contain a nonempty public key of at most 8192 bytes."
    [[ ${clean//$'\t'/} != *[[:cntrl:]]* ]] || arg_error "$label must contain a single public key without control characters."
    IFS=$' \t' read -r type blob comment <<< "$clean"
    [[ $type =~ ^(ssh-|ecdsa-|sk-|rsa-sha2-)[A-Za-z0-9@._+-]+$ && $blob =~ ^[A-Za-z0-9+/]+={0,2}$ ]] || arg_error "$label is not in OpenSSH public-key format."
    printf '%s\n' "$clean" > "$LOCAL_WORK/key.pub" || fatal 'Cannot write local validation file.'
    if ! timeout --kill-after=2s 10s ssh-keygen -l -f "$LOCAL_WORK/key.pub" > "$LOCAL_WORK/key.out" 2> "$LOCAL_WORK/key.err" || [[ ! -s $LOCAL_WORK/key.out ]]; then
        if ((VERBOSE)); then cat "$LOCAL_WORK/key.err" >&2; fi
        arg_error "$label could not be validated by ssh-keygen."
    fi
    KEY_TYPE=$type; KEY_BLOB=${blob%%=*}; KEY_TEXT=$clean
}
validate_key "$SEARCH_KEY" '-k/--key'
OLD_TYPE=$KEY_TYPE; OLD_BLOB=$KEY_BLOB
NEW_TYPE=''; NEW_BLOB=''
if [[ $MODE != check && $OLD_TYPE == *-cert-* ]]; then
    arg_error 'Automatic certificate deletion/replacement is unsupported; use check-only mode.'
fi
if [[ $MODE == replace ]]; then
    validate_key "$REPLACE_KEY" '-r/--replace'
    NEW_TYPE=$KEY_TYPE; NEW_BLOB=$KEY_BLOB; REPLACE_KEY=$KEY_TEXT
    [[ $NEW_TYPE != *-cert-* ]] || arg_error 'Automatic replacement with a certificate is unsupported.'
    [[ $OLD_TYPE != "$NEW_TYPE" || $OLD_BLOB != "$NEW_BLOB" ]] || arg_error 'Replacement and search key are identical (comments do not change key identity).'
fi

# Enumerate concrete aliases from Host directives and unconditional Includes.
# OpenSSH interprets the SSH configuration when establishing connections.
warn_discovery() { printf '[WARNING] %s\n' "$*" >&2; DISCOVERY_FAILED=1; }
# Tokenize quoted config arguments without eval or shell expansion.
config_tokens() {
    local s=$1 c quote='' token='' started=0 i
    TOKENS=()
    for ((i=0;i<${#s};i++)); do
        c=${s:i:1}
        if [[ $c == '\' ]]; then
            ((i++)); (( i < ${#s} )) || return 1
            token+=${s:i:1}; started=1
        elif [[ -n $quote ]]; then
            if [[ $c == "$quote" ]]; then quote=''; else token+=$c; fi
        elif [[ $c == '"' || $c == "'" ]]; then quote=$c; started=1
        elif [[ $c == '#' && $started == 0 ]]; then break
        elif [[ $c == [[:space:]] ]]; then
            if ((started)); then TOKENS+=("$token"); token=''; started=0; fi
        else token+=$c; started=1
        fi
    done
    [[ -z $quote ]] || return 1
    if ((started)); then TOKENS+=("$token"); fi
    return 0
}
parse_config() {
    local file=$1 depth=$2 line keyword args h neg excluded glob inc unconditional=1
    local lineno=0
    local -a vals includes
    (( depth <= 16 )) || { warn_discovery "Include nesting limit reached: $file"; return; }
    [[ -f $file && -r $file ]] || { warn_discovery "Cannot read SSH configuration: $file"; return; }
    while IFS= read -r line || [[ -n $line ]]; do
        ((lineno++))
        if [[ $line =~ ^[[:space:]]*([A-Za-z]+)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
            keyword=${BASH_REMATCH[1],,}; args=${BASH_REMATCH[2]}
        elif [[ $line =~ ^[[:space:]]*([A-Za-z]+)[[:space:]]+(.*)$ ]]; then
            keyword=${BASH_REMATCH[1],,}; args=${BASH_REMATCH[2]}
        else continue; fi
        case $keyword in host|include|match) ;; *) continue ;; esac
        if ! config_tokens "$args"; then warn_discovery "$file:$lineno: malformed $keyword directive."; continue; fi
        vals=("${TOKENS[@]}")
        case $keyword in
            host)
                unconditional=0
                [[ ${#vals[@]} == 1 && ${vals[0]:-} == '*' ]] && unconditional=1
                for h in "${vals[@]}"; do
                    case $h in '!'*|*'*'*|*'?'*) continue;; esac
                    if ! valid_host "$h" || [[ $h == *@* ]]; then
                        warn_discovery "$file:$lineno: unsupported literal Host alias; use an explicit supported --host destination."
                        continue
                    fi
                    excluded=0
                    for neg in "${vals[@]}"; do
                        [[ $neg == '!'* ]] || continue
                        neg=${neg:1}
                        # OpenSSH host patterns support * and ?, not shell bracket classes.
                        neg=${neg//\\/\\\\}; neg=${neg//\[/\\[}; neg=${neg//\]/\\]}
                        if [[ ${h,,} == ${neg,,} ]]; then excluded=1; break; fi
                    done
                    ((excluded)) || HOSTS+=("$h")
                done ;;
            match)
                unconditional=0
                [[ ${#vals[@]} == 1 && ${vals[0],,} == all ]] && unconditional=1 ;;
            include)
                if (( ! unconditional )); then warn_discovery "$file:$lineno: conditional Include not enumerated; use --host."; continue; fi
                for glob in "${vals[@]}"; do
                    if [[ $glob == *'%'* || $glob == *'$'* || $glob == '~'* && $glob != '~/'* ]]; then
                        warn_discovery "$file:$lineno: dynamic Include not enumerated: $glob"; continue
                    fi
                    if [[ $glob == '~/'* ]]; then glob="$HOME/${glob:2}"; fi
                    [[ $glob == /* ]] || glob="$HOME/.ssh/$glob"
                    includes=()
                    if [[ $glob == *'*'* || $glob == *'?'* || $glob == *'['* ]]; then
                        while IFS= read -r inc; do includes+=("$inc"); done < <(compgen -G "$glob" | sort)
                    elif [[ -e $glob || -L $glob ]]; then includes+=("$glob"); fi
                    for inc in "${includes[@]}"; do parse_config "$inc" "$((depth+1))"; done
                done ;;
        esac
    done < "$file" || warn_discovery "Error reading SSH configuration: $file"
    return 0
}
if (( ${#HOSTS[@]} == 0 )); then
    [[ -r $HOME/.ssh/config ]] || fatal "No readable SSH config at $HOME/.ssh/config; use --host."
    parse_config "$HOME/.ssh/config" 0
fi
# Exact aliases are deduplicated; different aliases may target the same account.
unique_hosts=()
for host in "${HOSTS[@]}"; do
    duplicate=0
    for existing in "${unique_hosts[@]}"; do [[ $existing != "$host" ]] || { duplicate=1; break; }; done
    ((duplicate)) || unique_hosts+=("$host")
done
HOSTS=("${unique_hosts[@]}")
(( ${#HOSTS[@]} )) || fatal 'No concrete SSH hosts discovered; select destinations with --host.'
if (( DISCOVERY_FAILED )) && [[ $MODE != check ]]; then
    fatal 'Incomplete SSH config discovery; no hosts modified. Use explicit --host destinations.'
fi
if ((VERBOSE)); then
    LOG_FILE=$(mktemp "$PWD/ssh_scan_$(date +%Y%m%d_%H%M%S)_XXXXXXXX.log") || fatal 'Cannot create debug log in current directory.'
    printf 'Detailed debug log: %s\n' "$LOG_FILE"
fi

shell_quote() { printf "'%s'" "${1//\'/\'\\\'\'}"; }
remote_identity_helpers() {
    cat <<'IDENTITY'
scan_uid_valid() {
    case $1 in ''|*[!0-9]*|0[0-9]*) return 1;; *) return 0;; esac
}
scan_process_identity() {
    scan_euid=''; scan_ruid=''; scan_uid_source=''; scan_uid_pair=''
    if command -v id >/dev/null 2>&1; then
        if scan_euid=$(id -u 2>/dev/null) && scan_ruid=$(id -ru 2>/dev/null) &&
            scan_uid_valid "$scan_euid" && scan_uid_valid "$scan_ruid"; then
            scan_uid_source=id
            return 0
        fi
    fi
    if [ "$1" = Linux ] && [ -r "/proc/$$/status" ]; then
        if scan_uid_pair=$(awk '
            $1=="Uid:" {
                n++
                if(NF==5 && $2 ~ /^(0|[1-9][0-9]*)$/ && $3 ~ /^(0|[1-9][0-9]*)$/ &&
                   $4 ~ /^(0|[1-9][0-9]*)$/ && $5 ~ /^(0|[1-9][0-9]*)$/) {
                    pair=$2 ":" $3
                }
            }
            END {if(n!=1 || pair=="") exit 1; print pair}
        ' "/proc/$$/status" 2>/dev/null); then
            scan_ruid=${scan_uid_pair%%:*}; scan_euid=${scan_uid_pair#*:}
            if scan_uid_valid "$scan_ruid" && scan_uid_valid "$scan_euid"; then
                scan_uid_source='/proc process status'
                return 0
            fi
        fi
    fi
    if command -v ps >/dev/null 2>&1 &&
        scan_ps_output=$(ps -p "$$" -o ruid= -o uid= 2>/dev/null) &&
        scan_uid_pair=$(printf '%s\n' "$scan_ps_output" | awk '
            NF {n++; if(NF==2 && $1 ~ /^(0|[1-9][0-9]*)$/ && $2 ~ /^(0|[1-9][0-9]*)$/) pair=$1 ":" $2}
            END {if(n!=1 || pair=="") exit 1; print pair}
        '); then
        scan_ruid=${scan_uid_pair%%:*}; scan_euid=${scan_uid_pair#*:}
        if scan_uid_valid "$scan_ruid" && scan_uid_valid "$scan_euid"; then
            scan_uid_source='ps process credentials'
            return 0
        fi
    fi
    scan_euid=''; scan_ruid=''; scan_uid_source=''
    return 1
}
IDENTITY
}
remote_worker() {
    local var
    for var in DRY_RUN VERBOSE OLD_TYPE OLD_BLOB NEW_TYPE NEW_BLOB REPLACE_KEY MAX_SIZE NONCE; do
        printf '%s=' "$var"; shell_quote "${!var}"; printf '\n'
    done
    remote_identity_helpers
    cat <<'REMOTE'
MODE=$1; path=$2; WORKER_UID=$3
umask 077
LC_ALL=C; export LC_ALL
export OLD_TYPE OLD_BLOB NEW_TYPE NEW_BLOB REPLACE_KEY
work=''; lock=''; have_lock=0; commit_started=0; stage=initialization
platform_note=''
cleanup() {
    cleanup_warning=''
    if [ -n "$work" ] && ! rm -rf -- "$work"; then cleanup_warning=' Temporary workspace cleanup failed.'; fi
    if [ "$have_lock" = 1 ] && ! rmdir -- "$lock"; then cleanup_warning="$cleanup_warning Lock cleanup failed; inspect the lock directory."; fi
}
finish() {
    result=$1; message=$2; count=${3:-0}; existing_new=${4:-0}
    trap '' HUP INT TERM
    cleanup
    trap - 0
    if [ -n "$cleanup_warning" ]; then
        case $result in ERROR|SKIPPED|UNKNOWN) ;; *) message="Result $result verified, but cleanup failed: $message"; result=ERROR;; esac
    fi
    case $result in FOUND|MISS|DELETED|REPLACED|WOULD_DELETE|WOULD_REPLACE) message="$message$platform_note";; esac
    printf 'SCANSSH/2 %s\t%s\t%s\t%s\t%s\n' "$NONCE" "$result" "$count" "$existing_new" "$message$cleanup_warning"
    case $result in ERROR) exit 20;; SKIPPED) exit 21;; UNKNOWN) exit 22;; *) exit 0;; esac
}
error() { finish ERROR "$*"; }
unsafe() { finish SKIPPED "$*"; }
interrupted() {
    if [ "$commit_started" = 1 ]; then finish UNKNOWN "Interrupted during $stage; verify authorized_keys before retrying."; fi
    error "Interrupted during $stage; no update installed."
}
trap cleanup 0
trap interrupted HUP INT TERM
case ${MODE-}:${DRY_RUN-} in check:0|check:1|delete:0|delete:1|replace:0|replace:1) ;; *) error 'Invalid or incomplete remote scan request.';; esac
[ -n "${OLD_TYPE:-}" ] && [ -n "${OLD_BLOB:-}" ] && [ -n "${NONCE:-}" ] && [ -n "${path:-}" ] || error 'Remote scan request is incomplete; no update installed.'
if [ "$MODE" = replace ]; then
    [ -n "${NEW_TYPE:-}" ] && [ -n "${NEW_BLOB:-}" ] && [ -n "${REPLACE_KEY:-}" ] || error 'Incomplete replacement request; no update installed.'
fi
command -v awk >/dev/null 2>&1 || error 'Required remote command missing: awk.'
command -v uname >/dev/null 2>&1 || error 'Required remote command missing: uname; cannot identify platform.'
platform=$(uname -s) || error 'Cannot determine remote operating system.'
case $platform in
    Linux|FreeBSD) ;;
    VMkernel) unsafe 'Native ESXi requires appliance-specific SSH key handling.';;
    *) unsafe "Unsupported remote operating system: $platform.";;
esac
if [ "$MODE" != check ]; then
    [ "$platform" = Linux ] || unsafe "Direct key updates unsupported on $platform."
        distro=''
        for release in /etc/os-release /usr/lib/os-release; do
            if [ -r "$release" ]; then
                distro=$(awk -F= '$1=="ID" { gsub(/["\047]/,"",$2); print $2; exit }' "$release" 2>/dev/null) || distro=''
                break
            fi
        done
        appliance=''
        for marker in /etc/vmware/.buildInfo /etc/applmgmt /usr/lib/applmgmt /etc/vmware-vpx /etc/vmware-vmafd /etc/synoinfo.conf /etc.defaults/synoinfo.conf /etc/config/uLinux.conf /etc/config/qpkg.conf /etc/openwrt_release /etc/unraid-version /etc/truenas /etc/pve /opt/vyatta/etc; do
            if [ -e "$marker" ]; then appliance=$marker; break; fi
        done
        [ -z "$appliance" ] || unsafe "Managed Linux appliance ($appliance); direct key updates unsupported."
        case $distro in
            ubuntu|debian|rhel|centos|rocky|almalinux|fedora|ol|sles|sled|opensuse|opensuse-leap|opensuse-tumbleweed|linuxmint|amzn) ;;
            *) unsafe "Linux distribution '${distro:-unknown}' not approved for direct key updates.";;
        esac
fi
transform() {
    ACTION=$1 STATS=$2 FINAL_LF=$3 SCAN_MAX_SIZE=$MAX_SIZE awk '
    BEGIN {
        action=ENVIRON["ACTION"]; stats=ENVIRON["STATS"]; lf=ENVIRON["FINAL_LF"]+0
        oldtype=ENVIRON["OLD_TYPE"]; oldblob=ENVIRON["OLD_BLOB"]
        newtype=ENVIRON["NEW_TYPE"]; newblob=ENVIRON["NEW_BLOB"]; newkey=ENVIRON["REPLACE_KEY"]
        maxsize=ENVIRON["SCAN_MAX_SIZE"]+0; nul=sprintf("%c",0)
    }
    function skip(s,p) { while(p<=length(s) && substr(s,p,1) ~ /[ \t]/) p++; return p }
    function endtoken(s,p, i,c,q) {
        q=0
        for(i=p;i<=length(s);i++) {
            c=substr(s,i,1)
            if(c=="\\" && substr(s,i+1,1)=="\"") { i++; continue }
            if(c=="\"") q=!q
            else if(!q && c ~ /[ \t]/) break
        }
        return q ? 0 : i
    }
    function keyfields(s, a,ae,b,be,c,ce,first) {
        a=skip(s,1); if(a>length(s) || substr(s,a,1)=="#") return 0
        ae=endtoken(s,a); if(!ae) return 0
        b=skip(s,ae); be=endtoken(s,b); if(!be) return 0
        first=substr(s,a,ae-a)
        if(first ~ /^(ssh-|ecdsa-|sk-|rsa-sha2-)/) {
            kt=first; kb=substr(s,b,be-b); return a
        }
        c=skip(s,be); ce=endtoken(s,c); if(!ce) return 0
        kt=substr(s,b,be-b); kb=substr(s,c,ce-c); return b
    }
    # CA and security-key options are recognized outside quoted values.
    function hasoption(s,wanted, i,c,q,part) {
        q=0; part=""
        for(i=1;i<=length(s);i++) {
            c=substr(s,i,1)
            if(c=="\\" && substr(s,i+1,1)=="\"") {part=part c substr(s,++i,1); continue}
            if(c=="\"") q=!q
            if(!q && c==",") {
                if(optname(part)==wanted) return 1
                part=""
            } else part=part c
        }
        return optname(part)==wanted
    }
    function optname(s) {sub(/^[ \t]+/,"",s); sub(/[ \t]+$/,"",s); sub(/=.*/,"",s); return tolower(s)}
    function same(t,b, v) {
        if(t=="" || kt!=t || kb !~ /^[A-Za-z0-9+\/]+(=|==)?$/) return 0
        v=kb; sub(/=+$/,"",v); return ("x" v)==("x" b)
    }
    {
        if(stats=="") {
            bytes+=length($0)+1
            if(bytes>maxsize+1) {bad=13; exit 13}
            if(length(nul)==1 && index($0,nul)) {bad=14; exit 14}
        }
        # Flush the previous retained input line once we know it was not last.
        if(pending) { printf "%s\n", output; pending=0 }
        body=$0; cr=""; if(sub(/\r$/,"",body)) cr="\r"
        pos=keyfields(body); isold=pos && same(oldtype,oldblob)
        isnew=pos && same(newtype,newblob)
        prefix=pos ? substr(body,1,pos-1) : ""
        ca=pos && hasoption(prefix,"cert-authority")
        if(isnew) {existing++; if(ca) ca_new++}
        if(isold) {
            old++
            if(ca) ca_old++
            if(hasoption(prefix,"verify-required") || hasoption(prefix,"no-touch-required")) fido_opts++
        }
        if(action=="candidates") {
            if(pos && !isold && length(body)<=8192 && kt ~ /^(ssh-|ecdsa-|sk-|rsa-sha2-)[A-Za-z0-9@._+-]+$/ && kt !~ /-cert-/ && kb ~ /^[A-Za-z0-9+\/]+(=|==)?$/ && prefix ~ /^[ \t]*$/) print kt " " kb
            next
        }
        if(action=="check" || (isold && action=="delete")) next
        if(isold && action=="replace") {
            output=substr(body,1,pos-1) newkey cr
            if(length(output)>8192) { bad=11; exit 11 }
        } else output=$0
        pending=1
    }
    END {
        if(bad) exit bad
        if(pending) printf "%s%s", output, (lf ? "\n" : "")
        if(stats=="") printf "%d %d %d %d %d\n", old+0, existing+0, ca_old+0, ca_new+0, fido_opts+0
        else {
            printf "%d %d %d %d %d\n", old+0, existing+0, ca_old+0, ca_new+0, fido_opts+0 > stats
            if(close(stats)!=0) exit 12
        }
    }' < "$4"
}
if [ "$MODE" = check ]; then
    parent=${path%/*}; [ -n "$parent" ] || parent=/
    if [ ! -d "$parent" ]; then
        if [ -e "$parent" ] || [ -L "$parent" ]; then error 'Key-file parent is not an accessible directory.'; fi
        ancestor=$parent
        while [ ! -d "$ancestor" ]; do
            if [ -e "$ancestor" ] || [ -L "$ancestor" ]; then error 'Key path has an inaccessible or non-directory ancestor.'; fi
            ancestor=${ancestor%/*}; [ -n "$ancestor" ] || ancestor=/
        done
        [ -x "$ancestor" ] || error 'Cannot search key-file parent.'
        finish MISS 'Key-file directory missing.'
    fi
    [ -x "$parent" ] || error 'Cannot search key-file directory.'
    [ ! -L "$path" ] || unsafe 'Symlinked key file.'
    [ -e "$path" ] || finish MISS 'Key file missing.'
    [ -f "$path" ] && [ -r "$path" ] || error 'Key file is not a readable regular file.'
    if command -v wc >/dev/null 2>&1; then
        size=$(wc -c < "$path" 2>/dev/null) || error 'Cannot read key file size.'
        # wc may pad its output; shell numeric comparison tolerates padding.
        [ "$size" -le "$MAX_SIZE" ] 2>/dev/null || unsafe 'Key file exceeds size limit or size unavailable.'
    fi
    stats=$(transform check '' 0 "$path"); code=$?
    case $code in 0) ;; 13) unsafe 'Key file exceeds size limit.';; 14) unsafe 'Key file contains NUL bytes.';; *) error 'Cannot read or scan key file.';; esac
    IFS=' ' read -r count existing_new ca_old ca_new fido_opts <<SCANSSH_STATS
$stats
SCANSSH_STATS
    for number in "$count" "$existing_new" "$ca_old" "$ca_new" "$fido_opts"; do
        case $number in ''|*[!0-9]*) error 'Invalid key match counts.';; esac
    done
    [ "$count" != 0 ] || finish MISS 'Public key not found.' 0 "$existing_new"
    if [ "$ca_old" -gt 0 ]; then finish FOUND 'Matching public key entries found, including certificate-authority entries.' "$count"; fi
    finish FOUND 'Matching public key entries found.' "$count"
fi
for cmd in awk cmp mktemp cat tr tail od rm; do
    command -v "$cmd" >/dev/null 2>&1 || error "Required remote command missing: $cmd."
done
find_gnu_tool() (
    tool=$1
    for candidate in "$tool" "gnu$tool"; do
        executable=$(command -v "$candidate" 2>/dev/null) || continue
        case $executable in /*) ;; *) continue;; esac
        [ -x "$executable" ] || continue
        version=$("$executable" --version 2>/dev/null) || continue
        case $version in *'GNU coreutils'*) printf '%s\n' "$executable"; exit 0;; esac
    done
    exit 1
)
STAT_BIN=$(find_gnu_tool stat) || unsafe 'GNU stat unavailable (stat or gnustat required for key updates).'
platform_note="$platform_note Stat: $STAT_BIN (GNU)."
file_identity() { "$STAT_BIN" -Lc '%d:%i' -- "$1"; }
file_size() { "$STAT_BIN" -c '%s' -- "$1"; }
file_fingerprint() { "$STAT_BIN" -c '%d:%i:%f:%u:%g:%h:%s:%y:%z' -- "$1"; }
probe=$(file_identity . 2>/dev/null) || unsafe "Unsupported $platform stat interface; cannot safely inspect files."
case $probe in *[!0-9:]*|:*|*:|*:*:*) unsafe "Unexpected $platform stat identity output; cannot safely inspect files.";; *:*) ;; *) unsafe "Unexpected $platform stat identity output; cannot safely inspect files.";; esac
probe_identity=$probe
probe=$(file_size . 2>/dev/null) || unsafe "Unsupported $platform stat size interface."
case $probe in ''|*[!0-9]*) unsafe "Unexpected $platform stat size output; cannot safely inspect files.";; esac
probe=$(file_fingerprint . 2>/dev/null) || unsafe "Unsupported $platform stat metadata interface."
[ -n "$probe" ] || unsafe "Empty $platform stat metadata output; cannot safely inspect files."
    printf '%s\n' "$probe" | awk -F: -v identity="$probe_identity" '
        NR==1 && NF>=9 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ &&
        ($1 ":" $2)==identity && $3 ~ /^[0-9a-fA-F]+$/ &&
        $4 ~ /^[0-9]+$/ && $5 ~ /^[0-9]+$/ && $6 ~ /^[0-9]+$/ &&
        $7 ~ /^[0-9]+$/ && $0 !~ /%[yz]|[?]/ { valid=1 }
        END {exit !(NR==1 && valid)}' || unsafe 'Unexpected Linux stat metadata format.'
mutating=0
    for cmd in mkdir rmdir ssh-keygen; do command -v "$cmd" >/dev/null 2>&1 || error "Required remote command missing: $cmd."; done
    CP_BIN=$(find_gnu_tool cp) || unsafe 'GNU cp unavailable (cp or gnucp required for key updates).'
    MV_BIN=$(find_gnu_tool mv) || unsafe 'GNU mv unavailable (mv or gnumv required for key updates).'
    SYNC_BIN=$(find_gnu_tool sync) || unsafe 'GNU sync unavailable (sync or gnusync required for key updates).'
    platform_note="$platform_note GNU update tools: $CP_BIN, $MV_BIN, $SYNC_BIN."
[ "$DRY_RUN" = 1 ] || mutating=1
scan_process_identity "$platform" || unsafe 'Cannot determine update process UID.'
remote_uid=$scan_euid
[ "$scan_ruid" = "$remote_uid" ] || unsafe 'Real and effective process UIDs differ.'
[ "$remote_uid" = "$WORKER_UID" ] || unsafe 'Update process UID differs from the selected account.' 
parent=${path%/*}; name=${path##*/}; [ -n "$parent" ] || parent=/
trusted_mode_owner() {
    object=$1
    attributes=$("$STAT_BIN" -c '%u:%a' -- "$object") || error 'Cannot inspect path ownership and permissions.'
    owner=${attributes%%:*}; perm=${attributes#*:}
    case $owner in ''|*[!0-9]*) error 'Invalid filesystem owner returned by stat.';; esac
    case $perm in ''|*[!0-7]*) error 'Invalid filesystem permissions returned by stat.';; esac
    if [ "$owner" != 0 ] && [ "$owner" != "$remote_uid" ]; then
        unsafe "Unsafe path owner: $object."
    fi
    case $perm in *[2367][0-7]|*[2367]) unsafe "Group/world-writable path '$object'; refusing unsafe update.";; esac
}
trusted_parent() {
    case $parent/ in */../*|*/./*|*//* )
        [ "$parent" = / ] || unsafe 'Update path contains ambiguous dot or empty components.';;
    esac
    walk=/; rest=${parent#/}
    trusted_mode_owner /
    while [ -n "$rest" ]; do
        component=${rest%%/*}
        case $rest in */*) rest=${rest#*/};; *) rest='';; esac
        walk="${walk%/}/$component"
        [ ! -L "$walk" ] || unsafe "Symlinked directory '$walk'; refusing unsafe update."
        [ -d "$walk" ] || error "Cannot verify directory '$walk'."
        trusted_mode_owner "$walk"
    done
}
if [ ! -d "$parent" ]; then
    if [ -e "$parent" ] || [ -L "$parent" ]; then error 'authorized_keys parent exists but is not an accessible directory.'; fi
    ancestor=$parent
    while [ ! -d "$ancestor" ]; do
        if [ -e "$ancestor" ] || [ -L "$ancestor" ]; then error 'authorized_keys path has an inaccessible or non-directory ancestor.'; fi
        ancestor=${ancestor%/*}; [ -n "$ancestor" ] || ancestor=/
    done
    [ -x "$ancestor" ] || error 'Cannot search authorized_keys parent path (permission denied).'
    finish MISS 'authorized_keys directory does not exist.'
fi
trusted_parent
cd -P "$parent" || error 'Cannot enter authorized_keys directory (permission denied or inaccessible).'
file="./$name"
parent_id=$(file_identity .) || error 'Cannot inspect authorized_keys directory identity.'
inspect_file() {
    [ ! -L "$file" ] || unsafe 'Refusing a symlinked authorized_keys file.'
    if [ ! -e "$file" ]; then finish MISS 'authorized_keys does not exist.'; fi
    [ -f "$file" ] || unsafe 'authorized_keys is not a regular file.'
    [ -r "$file" ] || error 'authorized_keys is not readable by the SSH user.'
        links=$("$STAT_BIN" -c '%h' -- "$file") || error 'Cannot inspect authorized_keys hard-link count.'
        [ "$links" = 1 ] || unsafe 'authorized_keys has multiple hard links; atomic replacement would leave other links unchanged.'
        trusted_mode_owner "$file"
        file_owner=$("$STAT_BIN" -c '%u' -- "$file") || error 'Cannot inspect key-file owner.'
        [ "$file_owner" = "$remote_uid" ] || unsafe 'Key file is not owned by the update account.' 
        for object in . "$file"; do
            filesystem=$("$STAT_BIN" -f -c '%T' -- "$object") || error 'Cannot identify authorized_keys filesystem.'
            case $filesystem in ext2/ext3|xfs|btrfs|zfs|f2fs|jfs|reiserfs) ;;
                *) unsafe "Filesystem '$filesystem' is not approved for direct key updates (shared, transient or unknown filesystem).";;
            esac
        done
}
inspect_file
if [ "$mutating" = 1 ]; then
    stage='lock acquisition'
    lock="./$name.scan-ssh.lock.d"
    if mkdir -- "$lock" 2>/dev/null; then
        have_lock=1
    elif [ -e "$lock" ] || [ -L "$lock" ]; then
        error 'Lock already exists; another scan may be active or a previous scan was interrupted. Do not remove the lock until verified inactive.'
    else error 'Cannot create lock directory in authorized_keys directory (permission denied, read-only filesystem or other filesystem error).'; fi
    [ -e "$file" ] || [ -L "$file" ] || error 'authorized_keys disappeared during lock acquisition.'
    inspect_file
    work=$(mktemp -d './.scan-ssh.XXXXXXXX') || error 'Cannot create private temporary workspace beside authorized_keys.'
else
    work=$(mktemp -d "/tmp/scan-ssh.XXXXXXXX") || error 'Cannot create private temporary workspace for read-only scan.'
fi
# Compare the current path, metadata and bytes to the private snapshot.
fingerprint() { file_fingerprint "$file"; }
check_unchanged() {
    trusted_parent
    current_parent=$(file_identity "$parent") || error 'authorized_keys directory disappeared or cannot be inspected.'
    [ "$current_parent" = "$parent_id" ] || error 'authorized_keys directory changed during scan; no update installed.'
    [ ! -L "$file" ] && [ -f "$file" ] || error 'authorized_keys was removed or its file type changed; no update installed.'
    current=$(fingerprint) || error 'Cannot recheck authorized_keys metadata.'
    [ "$current" = "$original_id" ] || error 'Concurrent modification detected: authorized_keys metadata changed; no update installed.'
    cmp -s -- "$file" "$work/original"
    case $? in 0) ;; 1) error 'Concurrent modification detected: authorized_keys contents changed; no update installed.';; *) error 'Cannot compare authorized_keys against the original snapshot.';; esac
    current=$(fingerprint) || error 'Cannot recheck authorized_keys metadata after comparison.'
    [ "$current" = "$original_id" ] || error 'Concurrent modification detected during content comparison; no update installed.'
}
stage='read original file'
original_id=$(fingerprint) || error 'Cannot inspect authorized_keys metadata.'
size=$(file_size "$file") || error 'Cannot inspect authorized_keys file size.'
[ "$size" -le "$MAX_SIZE" ] || unsafe 'authorized_keys exceeds the 32 MiB safety limit.'
cat -- "$file" > "$work/original" || error 'Cannot read authorized_keys or write the private snapshot.'
size=$(file_size "$work/original") || error 'Cannot inspect snapshot size.'
[ "$size" -le "$MAX_SIZE" ] || unsafe 'authorized_keys grew beyond the 32 MiB safety limit.'
check_unchanged
tr -d '\000' < "$work/original" > "$work/textcheck" || error 'Cannot inspect authorized_keys for NUL bytes.'
cmp -s -- "$work/original" "$work/textcheck"
case $? in 0) ;; 1) unsafe 'authorized_keys contains NUL bytes; refusing to process a binary or damaged file.';; *) error 'Cannot compare textual snapshot.';; esac
tail -c 1 -- "$work/original" > "$work/last" || error 'Cannot inspect final line ending.'
last=$(od -An -tu1 "$work/last") || error 'Cannot inspect final byte.'
final_lf=0
case $last in *[!0-9]10|10) final_lf=1;; esac
stage='match keys and generate proposed contents'
transform "$MODE" "$work/stats" "$final_lf" "$work/original" > "$work/desired"
case $? in 0) ;; 11) error 'Replacement would exceed the 8192-byte authorized_keys line limit.';; *) error 'AWK could not scan or generate authorized_keys (read/write or parser error).';; esac
IFS=' ' read -r count existing_new ca_old ca_new fido_opts < "$work/stats" || error 'Cannot read key match counts.'
for number in "$count" "$existing_new" "$ca_old" "$ca_new" "$fido_opts"; do
    case $number in ''|*[!0-9]*) error 'Invalid match counts returned by AWK.';; esac
done
check_unchanged
if [ "$count" = 0 ]; then finish MISS 'Public key not found.' 0 "$existing_new"; fi
[ "$ca_old" = 0 ] || finish SKIPPED 'Matching certificate-authority entry detected; refusing automatic CA deletion or rotation.' "$count"
[ "$ca_new" = 0 ] || finish SKIPPED 'Replacement key already appears as a certificate authority; refusing to authorize it as an ordinary login key.' "$count" "$existing_new"
if [ "$MODE" = replace ]; then
    if [ "$fido_opts" -gt 0 ] && [ "$OLD_TYPE" != "$NEW_TYPE" ]; then
        finish SKIPPED 'Key-type change with security-key-specific options is unsafe; no replacement installed.' "$count"
    fi
    stage='remote replacement key validation'
    printf '%s\n' "$REPLACE_KEY" > "$work/replacement.pub" || error 'Cannot write replacement validation file.'
    if ! ssh-keygen -l -f "$work/replacement.pub" > "$work/replacement.fingerprint" || [ ! -s "$work/replacement.fingerprint" ]; then
        finish SKIPPED 'Remote ssh-keygen could not validate the replacement public key; no update installed.' "$count"
    fi
fi
[ -w "$file" ] || unsafe 'authorized_keys is not writable by the scan account.'
[ -w . ] && [ -x . ] || unsafe 'authorized_keys directory is not writable/searchable.'
size=$(file_size "$work/desired") || error 'Cannot inspect proposed file size.'
[ "$size" -le "$MAX_SIZE" ] || unsafe 'Proposed authorized_keys exceeds the 32 MiB safety limit.'
transform check "$work/verify.stats" 0 "$work/desired" > /dev/null || error 'Cannot verify proposed authorized_keys.'
IFS=' ' read -r remaining new_total verify_ca_old verify_ca_new verify_fido < "$work/verify.stats" || error 'Cannot read verification counts.'
[ "$remaining" = 0 ] || error 'Proposed file still contains the search key; no update installed.'
if [ "$MODE" = replace ]; then
    [ "$new_total" -eq "$((count + existing_new))" ] || error 'Replacement count verification failed; no update installed.'
else
    stage='last-key protection'
    transform candidates "$work/candidate.stats" 0 "$work/desired" > "$work/candidates" || error 'Cannot inspect remaining public keys; no update installed.'
    if [ ! -s "$work/candidates" ]; then
        finish SKIPPED 'Deletion refused: no unrestricted ordinary public key would remain. Restricted keys, certificates and CA entries do not qualify; use --replace to rotate the last key.' "$count"
    fi
    valid_remaining=0
    while IFS= read -r candidate; do
        printf '%s\n' "$candidate" > "$work/candidate.pub" || error 'Cannot write remaining key validation file.'
        if ssh-keygen -l -f "$work/candidate.pub" > "$work/candidate.fingerprint" 2>/dev/null && [ -s "$work/candidate.fingerprint" ]; then
            valid_remaining=1; break
        fi
    done < "$work/candidates"
    [ "$valid_remaining" = 1 ] || finish SKIPPED 'Deletion refused: no unrestricted remaining key could be validated by remote ssh-keygen; authorized_keys unchanged.' "$count"
    check_unchanged
fi
stage='inspect file attributes'
acl_check=0; xattr_check=0; context_check=0
if command -v getfacl >/dev/null 2>&1; then
    acl_check=1
    getfacl -c -n -- "$file" > "$work/original.acl" || error 'Cannot inspect original ACL; no update installed.'
fi
read_xattrs() {
    getfattr -d -m - -e hex -- "$1" > "$work/xattrs.raw" || return 1
    awk '!/^# file: / && NF' "$work/xattrs.raw" > "$work/xattrs.unsorted" || return 1
    sort "$work/xattrs.unsorted" > "$2"
}
if command -v getfattr >/dev/null 2>&1; then
    command -v sort >/dev/null 2>&1 || error 'sort is required for xattr verification.'
    xattr_check=1
    read_xattrs "$file" "$work/original.xattr" || error 'Cannot inspect original extended attributes; no update installed.'
    if awk '/^security\.(ima|evm)=/ {found=1} END {exit !found}' "$work/original.xattr"; then
        unsafe 'Content-integrity security attributes detected; direct replacement could invalidate the signature.'
    fi
fi
selinux=0
if [ -e /sys/fs/selinux/enforce ]; then selinux=1
elif command -v getenforce >/dev/null 2>&1; then
    case $(getenforce 2>/dev/null) in Enforcing|Permissive) selinux=1;; esac
fi
if [ "$selinux" = 1 ]; then
    original_context=$("$STAT_BIN" -c '%C' -- "$file") || error 'Cannot inspect SELinux context; no update installed.'
    case $original_context in ''|\?) error 'Original SELinux context is unavailable; no update installed.';; esac
    context_check=1
fi
verify_attributes() {
    target=$1
    if [ "$acl_check" = 1 ]; then
        getfacl -c -n -- "$target" > "$work/current.acl" && cmp -s -- "$work/original.acl" "$work/current.acl" || return 1
    fi
    if [ "$xattr_check" = 1 ]; then
        read_xattrs "$target" "$work/current.xattr" && cmp -s -- "$work/original.xattr" "$work/current.xattr" || return 1
    fi
    if [ "$context_check" = 1 ]; then
        context=$("$STAT_BIN" -c '%C' -- "$target") && [ "$context" = "$original_context" ] || return 1
    fi
    return 0
}
if [ "$DRY_RUN" = 1 ]; then
    check_unchanged
    verify_attributes "$file" || error 'Original ACL, extended attributes or SELinux context changed during dry run.'
    case $MODE in delete) finish WOULD_DELETE 'Would delete all matching entries (write/rename not attempted).' "$count";; replace) finish WOULD_REPLACE 'Would replace all matching entries, preserving key restrictions (write/rename not attempted).' "$count" "$existing_new";; esac
fi
stage='prepare atomic replacement'
cat -- "$work/desired" > "$work/install" || error 'Cannot write the replacement temporary file (disk full or permission denied).'
# Copy ownership, permission bits, ACLs and extended attributes AFTER writing.
# Explicit xattr preservation makes GNU cp report preservation failures.
preserve=mode,ownership,xattr
[ "$context_check" = 0 ] || preserve=$preserve,context
"$CP_BIN" --attributes-only --preserve="$preserve" -- "$file" "$work/install" || error 'Cannot preserve authorized_keys ownership, permissions, ACLs or extended attributes; no update installed.'
meta=$("$STAT_BIN" -c '%f:%u:%g' -- "$file") || error 'Cannot inspect original owner/group/mode.'
newmeta=$("$STAT_BIN" -c '%f:%u:%g' -- "$work/install") || error 'Cannot inspect temporary owner/group/mode.'
[ "$meta" = "$newmeta" ] || error 'Temporary file owner, group or mode differs from the original; no update installed.'
cmp -s -- "$work/desired" "$work/install" || error 'Temporary file content verification failed; no update installed.'
verify_attributes "$work/install" || error 'Temporary file ACL, extended attributes or SELinux context differ; no update installed.'
"$SYNC_BIN" "$work/install" || error 'Cannot synchronize temporary file to disk (or remote sync lacks file operands); no update installed.'
check_unchanged
verify_attributes "$file" || error 'Original ACL, extended attributes or SELinux context changed; no update installed.'
check_unchanged
stage='atomic rename'
commit_started=1
# Same-directory filesystem; -T prevents accidentally moving into a directory.
if ! "$MV_BIN" -fT -- "$work/install" "$file"; then
    if [ -f "$work/install" ] && [ ! -L "$file" ] && [ -f "$file" ] && cmp -s -- "$file" "$work/original"; then
        commit_started=0; error 'Atomic rename failed; original contents remain unchanged.'
    fi
    finish UNKNOWN 'Atomic rename failed; final file state could not be established.'
fi
stage='post-write verification'
"$SYNC_BIN" . || finish UNKNOWN 'File renamed, but directory synchronization failed; persistence after a crash is uncertain.'
[ ! -L "$file" ] && [ -f "$file" ] || finish UNKNOWN 'File type changed after rename; inspect authorized_keys.'
cmp -s -- "$file" "$work/desired" || finish UNKNOWN 'File contents differ from the expected result after rename; inspect authorized_keys.'
installed_meta=$("$STAT_BIN" -c '%f:%u:%g' -- "$file") || finish UNKNOWN 'Cannot verify installed file metadata after rename.'
[ "$installed_meta" = "$meta" ] || finish UNKNOWN 'Installed owner, group or mode differs from expected metadata; inspect authorized_keys.'
verify_attributes "$file" || finish UNKNOWN 'Installed ACL, extended attributes or SELinux context differ; inspect authorized_keys.'
case $MODE in delete) finish DELETED 'All matching entries deleted.' "$count";; replace) finish REPLACED 'All matching entries replaced.' "$count" "$existing_new";; esac
REMOTE
}
remote_payload() {
    local var
    for var in MODE DRY_RUN VERBOSE NONCE EXPECTED_USER TARGET_USER KEY_FILE; do
        printf '%s=' "$var"; shell_quote "${!var}"; printf '\n'
    done
    remote_identity_helpers
    cat <<'CONTROLLER'
worker_script=$(cat <<'SCANSSH_WORKER_BODY'
CONTROLLER
    remote_worker
    cat <<'CONTROLLER'
SCANSSH_WORKER_BODY
)
LC_ALL=C; export LC_ALL
umask 077
records=0
emit() {
    records=$((records+1))
    printf 'SCANSSH/3 %s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$NONCE" "$1" "$2" "$3" "$account" "$path" "$4"
}
complete() {
    printf 'SCANSSH/3 %s\tDONE\t%s\t0\t-\t-\t%s\n' "$NONCE" "$records" "$1"
    exit 0
}
# Only lexical normalization: never resolve symlinks before write-path checks.
normalize_path() {
    printf '%s\n' "$1" | awk -F/ 'NR==1 && substr($0,1,1)=="/" && $0 !~ /[[:cntrl:]]/ {p="";for(i=2;i<=NF;i++) if($i!="" && $i!=".") p=p "/" $i; print (p==""?"/":p);ok=1} END{if(NR!=1||!ok)exit 1}'
}
make_path() {
    case $KEY_FILE in
        /*) normalize_path "$KEY_FILE";;
        '~/'*) normalize_path "${1%/}/${KEY_FILE#\~/}";;
        *) normalize_path "${1%/}/$KEY_FILE";;
    esac
}
account='session'; path='-'
command -v awk >/dev/null 2>&1 || { emit ERROR 0 0 'Missing remote awk.'; complete incomplete; }
platform=$(uname -s 2>/dev/null) || { emit ERROR 0 0 'Cannot identify operating system.'; complete incomplete; }
uid=''; scope=home
if scan_process_identity "$platform"; then uid=$scan_euid; fi
if [ "$uid" = 0 ] && [ "$scan_ruid" = 0 ]; then scope=all; fi
if [ -n "$TARGET_USER" ] && [ "$scope" != all ]; then
    emit SKIPPED 0 0 'Selecting another account requires root.'; complete incomplete
fi
if [ "$VERBOSE" = 1 ]; then printf 'Scope: %s; effective UID: %s\n' "$scope" "${uid:-unavailable}" >&2; fi
# Use the same worker for discovery and modification, with a second pass only
# for matches. Missing write tools never prevent an ordinary read-only check.
run_worker() {
    worker_mode=$1; worker_uid=$2; delegate=$3
    if [ "$delegate" = 1 ]; then
        output=$(printf '%s\n' "$worker_script" | "$runuser_bin" -u "$update_user" -- "$env_bin" -i PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C HOME="$home" USER="$update_user" LOGNAME="$update_user" SHELL=/bin/sh /bin/sh -s -- "$worker_mode" "$path" "$worker_uid")
        worker_code=$?
    else
        output=$(printf '%s\n' "$worker_script" | /bin/sh -s -- "$worker_mode" "$path" "$worker_uid")
        worker_code=$?
    fi
    row=$(printf '%s\n' "$output" | SCAN_MARKER="SCANSSH/2 $NONCE" SCAN_MODE="$worker_mode" SCAN_CODE="$worker_code" SCAN_DRY="$DRY_RUN" awk -F '\t' '
        $1==ENVIRON["SCAN_MARKER"] {
            n++; code=ENVIRON["SCAN_CODE"]+0; mode=ENVIRON["SCAN_MODE"]; dry=ENVIRON["SCAN_DRY"]
            ok=(($2=="ERROR" && code==20)||($2=="SKIPPED" && code==21)||($2=="UNKNOWN" && code==22)||($2=="MISS" && code==0)||($2=="FOUND" && code==0 && mode=="check")||($2=="DELETED" && code==0 && mode=="delete" && dry==0)||($2=="REPLACED" && code==0 && mode=="replace" && dry==0)||($2=="WOULD_DELETE" && code==0 && mode=="delete" && dry==1)||($2=="WOULD_REPLACE" && code==0 && mode=="replace" && dry==1))
            if(NF==5 && ok && $3~/^(0|[1-9][0-9]*)$/ && $4~/^(0|[1-9][0-9]*)$/ && length($3)<=9 && length($4)<=9 && $5!="") result=$2 "\t" $3 "\t" $4 "\t" $5
        } END {if(n!=1||result=="")exit 1;print result}')
    if [ "$?" != 0 ]; then
        if [ "$worker_mode" != check ] && [ "$DRY_RUN" = 0 ]; then
            result=UNKNOWN; detail="Worker exited $worker_code; modification result not verified."
        else result=ERROR; detail="Worker exited $worker_code without a valid result."; fi
        matches=0; existing=0; return
    fi
    IFS="$(printf '\t')" read -r result matches existing detail <<SCANSSH_RESULT
$row
SCANSSH_RESULT
}
scan_path() {
    # The read-only phase runs with the session's privileges and writes only
    # private temporary files. Actual user-owned updates are delegated.
    run_worker check "$uid" 0
    if [ "$result" != FOUND ] || [ "$MODE" = check ]; then
        emit "$result" "$matches" "$existing" "$detail"; return
    fi
    found_count=$matches
    if [ -z "$uid" ]; then emit SKIPPED "$found_count" 0 'Cannot determine process UID for update.'; return; fi
    if [ "$scan_ruid" != "$uid" ]; then emit SKIPPED "$found_count" 0 'Real and effective process UIDs differ.'; return; fi
    delegate=0; update_uid=$uid; update_user=$account
    if [ "$platform" != Linux ]; then
        emit SKIPPED "$found_count" 0 "Direct key updates unsupported on $platform."; return
    fi
    if [ "$scope" = all ]; then
        # Select the actual file owner when it belongs to a discovered account
        # for this path; the worker independently checks every path component.
        owner=$("$owner_stat" -c '%u' -- "$path" 2>/dev/null) || owner=''
        case $owner in ''|*[!0-9]*) emit SKIPPED "$found_count" 0 'Cannot determine key-file owner.'; return;; esac
        update_uid=$owner
        if [ -n "$TARGET_USER" ] && [ "$owner" != "$selected_uid" ]; then
            emit SKIPPED "$found_count" 0 'Key file belongs to a different account.'; return
        fi
        if [ "$owner" != 0 ]; then
            update_user=''
            while IFS=: read -r name password number group gecos candidate_home shell; do
                [ "$number" = "$owner" ] || continue
                if [ "$absolute" = 1 ] || [ "$(make_path "$candidate_home")" = "$path" ]; then
                    case $name in ''|-*) continue;; esac
                    update_user=$name; home=$candidate_home; break
                fi
            done <<SCANSSH_ACCOUNTS
$accounts
SCANSSH_ACCOUNTS
            if [ -z "$update_user" ]; then emit SKIPPED "$found_count" 0 'Key-file owner is not a discoverable account for this path.'; return; fi
            if [ "$platform" != Linux ] || [ -z "$runuser_bin" ] || [ -z "$env_bin" ]; then emit SKIPPED "$found_count" 0 'Safe user-owned updates require Linux runuser and env.'; return; fi
            delegate=1
        fi
    fi
    run_worker "$MODE" "$update_uid" "$delegate"
    if [ "$result" = MISS ]; then emit ERROR "$found_count" 0 'Matching key disappeared before update.'; return; fi
    if [ "$matches" = 0 ] && [ "$result" != DELETED ] && [ "$result" != REPLACED ] && [ "$result" != WOULD_DELETE ] && [ "$result" != WOULD_REPLACE ]; then matches=$found_count; fi
    emit "$result" "$matches" "$existing" "$detail"
}
absolute=0; case $KEY_FILE in /*) absolute=1;; esac
if [ "$scope" = all ]; then
    if [ "$platform" = Linux ]; then
        # Do not let a user-controlled PATH select a privileged launcher.
        PATH=/usr/sbin:/usr/bin:/sbin:/bin; export PATH
        unset ENV BASH_ENV CDPATH
    fi
    accounts=''; source=''
    if command -v getent >/dev/null 2>&1; then
        accounts=$(getent passwd 2>/dev/null) && [ -n "$accounts" ] && source=getent
    fi
    if [ -z "$source" ] && [ -r /etc/passwd ]; then
        accounts=$(cat /etc/passwd 2>/dev/null) && [ -n "$accounts" ] && source=/etc/passwd
    fi
    if [ -z "$source" ]; then
        emit ERROR 0 0 'Cannot enumerate accounts.'
        complete incomplete
    fi
    # Keep valid enumerated records, including service and UID-zero aliases.
    accounts=$(printf '%s\n' "$accounts" | awk -F: 'NF==7 && $1!="" && $1 !~ /[[:cntrl:]]/ && $3~/^(0|[1-9][0-9]*)$/ && $6~/^\// && $6 !~ /[[:cntrl:]]/ {print}')
    [ -n "$accounts" ] || { emit ERROR 0 0 'No usable account records.'; complete incomplete; }
    [ "$VERBOSE" != 1 ] || printf 'Account source: %s\n' "$source" >&2
    owner_stat=$(command -v stat 2>/dev/null) || owner_stat=''
    runuser_bin=$(command -v runuser 2>/dev/null) || runuser_bin=''
    env_bin=$(command -v env 2>/dev/null) || env_bin=''
    cd / || { emit ERROR 0 0 'Cannot enter root directory.'; complete incomplete; }
    seen=''; selected=0
    while IFS=: read -r name password number group gecos home shell; do
        [ -n "$name" ] || continue
        [ -z "$TARGET_USER" ] || [ "$name" = "$TARGET_USER" ] || continue
        selected=1
        selected_uid=$number
        account=$name
        path=$(make_path "$home") || { path='-'; emit ERROR 0 0 'Invalid account key path.'; continue; }
        case "
$seen
" in *"
$path
"*) continue;; esac
        seen="$seen
$path"
        # Absent key files are normal for service accounts. Do not start a
        # worker or report a separate result for every nonexistent file.
        if [ ! -e "$path" ] && [ ! -L "$path" ]; then
            [ "$VERBOSE" != 1 ] || printf 'No key file: %s (%s)\n' "$account" "$path" >&2
            continue
        fi
        if [ "$absolute" = 1 ] && [ -z "$TARGET_USER" ]; then account='explicit-file'; fi
        scan_path
    done <<SCANSSH_ACCOUNTS
$accounts
SCANSSH_ACCOUNTS
    [ "$selected" = 1 ] || { account=$TARGET_USER; path='-'; emit SKIPPED 0 0 'Account not found.'; }
    complete "$scope"
else
    home=${HOME:-}
    account=${EXPECTED_USER:-session}
    path=$(make_path "$home") || { path='-'; emit ERROR 0 0 'Invalid HOME or key path.'; complete incomplete; }
    case $home in /*) ;; *) [ "$absolute" = 1 ] || { emit ERROR 0 0 'HOME unavailable.'; complete incomplete; };; esac
    # Non-root scans stay inside the session home; a custom absolute path is
    # allowed only within that home. Do not walk another account via '..'.
    case $path/ in */../*) emit SKIPPED 0 0 'Key path contains parent-directory traversal.'; complete incomplete;; esac
    home_path=$(normalize_path "$home") || { emit ERROR 0 0 'Invalid session HOME.'; complete incomplete; }
    case $path in "${home_path%/}/"*) ;; *) emit SKIPPED 0 0 'Key path is outside the session home.'; complete incomplete;; esac
    scan_path
    if [ -z "$uid" ]; then complete home-only; else complete home; fi
fi
CONTROLLER
}

HOST_KEY_POLICY=accept-new
[[ $MODE == check ]] || HOST_KEY_POLICY=yes
SSH_OPTS=(-T -a -x -o "StrictHostKeyChecking=$HOST_KEY_POLICY" -o UpdateHostKeys=no -o BatchMode=yes
    -o PreferredAuthentications=publickey -o PasswordAuthentication=no
    -o KbdInteractiveAuthentication=no -o NumberOfPasswordPrompts=0
    -o ConnectTimeout=5 -o ConnectionAttempts=1 -o ServerAliveInterval=10
    -o ServerAliveCountMax=2 -o ControlMaster=no -o ControlPath=none
    -o ClearAllForwardings=yes -o PermitLocalCommand=no)
((VERBOSE)) && SSH_OPTS+=(-v)
# Remove terminal control characters from untrusted remote diagnostic output.
safe_print() { printf '%s' "$1" | tr -d '\000-\010\013-\037\177'; }
report_transport() {
    local code=$1 diagnostics lower
    diagnostics=$(<"$LOCAL_WORK/stderr"); lower=${diagnostics,,}
    RESULT=ERROR; MESSAGE="SSH exited with status $code without a valid remote result."
    if [[ $code == 255 ]]; then
        case $lower in
            *'remote host identification has changed'*) MESSAGE='SSH host key changed; connection refused.';;
            *'no '*"host key is known"*|*'host key verification failed'*) MESSAGE='SSH host key verification failed (unknown, changed or untrusted key); establish trust independently.';;
            *'could not resolve hostname'*) MESSAGE='SSH hostname could not be resolved.';;
            *'connection refused'*) MESSAGE='SSH connection refused.';;
            *'no route to host'*|*'network is unreachable'*) MESSAGE='SSH host or network unreachable.';;
            *'too many authentication failures'*) MESSAGE='SSH rejected too many authentication attempts; configure an appropriate IdentityFile and IdentitiesOnly.';;
            *'permission denied ('*) MESSAGE='SSH public-key authentication failed.';;
            *'connection timed out'*) MESSAGE='SSH connection timed out.';;
            *'connection reset'*|*'broken pipe'*) MESSAGE='SSH connection interrupted.';;
        esac
    fi
    case $code in
        124|137) MESSAGE="SSH operation timed out or was killed (timeout: ${SSH_TIMEOUT}s).";;
        125|126|127) MESSAGE="SSH or remote command could not execute successfully (exit $code).";;
        0) MESSAGE='SSH returned success without a valid scan result; the remote shell may not have executed the script.';;
    esac
    # Restricted shells and appliances may write their refusal to stdout.
    # Without a valid result, never assume that a requested write did not happen.
    diagnostics+=$'\n'$(<"$LOCAL_WORK/stdout"); lower=${diagnostics,,}
    case $lower in
        *'this account is currently not available'*|*'account is not available'*|*'account is disabled'*|*'shell access is disabled'*)
            MESSAGE='Remote account reports that shell access is unavailable; a noninteractive shell is required.';;
        *'restricted shell'*|*'this service allows sftp connections only'*|*'not allowed to execute'*|*'shell access is not permitted'*)
            MESSAGE='Remote account or SSH policy restricts command execution; no valid scan result received.';;
        *'/bin/sh: not found'*|*'/bin/sh: no such file or directory'*)
            MESSAGE='Remote /bin/sh is unavailable; no valid scan result received.';;
        *'enter an option:'*|*'command not found: /bin/sh'*|*'unknown command: /bin/sh'*)
            MESSAGE='Remote menu or appliance shell did not execute the noninteractive scan; no valid result received.';;
    esac
    if [[ $MODE != check && $DRY_RUN == 0 ]]; then
        RESULT=UNKNOWN; MESSAGE+=' Remote modification state is uncertain; inspect the host before retrying.'
    fi
}
declare -A COUNTS=() ENTRIES=()
PROCESSED=0; COMPLETE=0; FAILED=0; HOST_MISSES=0
print_result() {
    local host=$1 account=$2 path=$3 status=$4 count=$5 existing=$6 message=$7
    COUNTS[$status]=$(( ${COUNTS[$status]:-0} + 1 ))
    ENTRIES[$status]=$(( ${ENTRIES[$status]:-0} + count ))
    case $status in ERROR|SKIPPED|UNKNOWN) HOST_FAILED=1;; esac
    if [[ $status == MISS ]] && (( ! VERBOSE )); then return; fi
    printf '[%s/%s] [%s] %s' "$index" "${#HOSTS[@]}" "$status" "$host"
    [[ $account == - ]] || { printf ' ('; safe_print "$account"; printf ')'; }
    if (( VERBOSE )); then
        [[ $path == - ]] || { printf ' '; safe_print "$path"; }
        printf ': '; safe_print "$message"
        ((count==0)) || printf ' (%s entries)' "$count"
        ((existing==0)) || printf ' [replacement already present: %s]' "$existing"
    else
        case $status in
            ERROR|SKIPPED|UNKNOWN)
                printf ': '
                case $message in 'Deletion refused: no unrestricted ordinary public key would remain.'*) printf 'Deletion refused: last usable key.';; *) safe_print "$message";; esac;;
            *) printf ' (%s entries)' "$count"
               case $message in *'including certificate-authority entries.'*) printf ' [includes CA]';; esac;;
        esac
    fi
    printf '\n'
}
scan_host() {
    local host=$1 index=$2 code marker status count existing account path msg
    local RESULT='' MESSAGE='' MATCHES=0 EXISTING=0 HOST_FAILED=0
    local records=0 done_count=-1 scope='' bad=0 hits=0 valid=0
    NONCE="${LOCAL_WORK##*/}.$index.$RANDOM.$RANDOM"
    : > "$LOCAL_WORK/stderr"; : > "$LOCAL_WORK/stdout"
    if ! wait_for_command timeout --kill-after=2s "${SSH_TIMEOUT}s" ssh -G -- "$host" > "$LOCAL_WORK/effective" 2> "$LOCAL_WORK/stderr"; then
        RESULT=ERROR; MESSAGE='Cannot evaluate SSH configuration.'
    else
        EXPECTED_USER=$(awk '$1=="user" {print $2; exit}' "$LOCAL_WORK/effective")
        if awk '$1=="remotecommand" && tolower($0)!="remotecommand none" {found=1} END {exit !found}' "$LOCAL_WORK/effective"; then
            RESULT=SKIPPED; MESSAGE='SSH alias has a configured RemoteCommand.'
        elif awk '($1=="sessiontype" && $2!="default") || (($1=="stdinnull" || $1=="forkafterauthentication") && $2=="yes") {found=1} END {exit !found}' "$LOCAL_WORK/effective"; then
            RESULT=SKIPPED; MESSAGE='SSH configuration disables command execution or stdin.'
        fi
    fi
    if [[ -z $RESULT ]]; then
        if ! remote_payload > "$LOCAL_WORK/payload"; then
            RESULT=ERROR; MESSAGE='Cannot generate remote script.'
        else
            # Explicit stdin redirection is necessary for an asynchronous SSH job.
            wait_for_command timeout --kill-after=5s "${SSH_TIMEOUT}s" ssh "${SSH_OPTS[@]}" -- "$host" '/bin/sh -s' < "$LOCAL_WORK/payload" > "$LOCAL_WORK/stdout" 2> "$LOCAL_WORK/stderr"
            code=$?
            while IFS=$'\t' read -r marker status count existing account path msg; do
                [[ $marker == "SCANSSH/3 $NONCE" ]] || continue
                if [[ ! $count =~ ^(0|[1-9][0-9]{0,8})$ || ! $existing =~ ^(0|[1-9][0-9]{0,8})$ || -z $account || -z $path || -z $msg || $done_count != -1 ]]; then bad=1; continue; fi
                if [[ $status == DONE ]]; then
                    case $msg in all|home|home-only|incomplete) done_count=$count; scope=$msg;; *) bad=1;; esac
                    continue
                fi
                valid=0
                case $status in
                    ERROR|SKIPPED|UNKNOWN|MISS) valid=1;;
                    FOUND) [[ $MODE == check ]] && valid=1;;
                    DELETED) [[ $MODE == delete && $DRY_RUN == 0 ]] && valid=1;;
                    REPLACED) [[ $MODE == replace && $DRY_RUN == 0 ]] && valid=1;;
                    WOULD_DELETE) [[ $MODE == delete && $DRY_RUN == 1 ]] && valid=1;;
                    WOULD_REPLACE) [[ $MODE == replace && $DRY_RUN == 1 ]] && valid=1;;
                esac
                if (( ! valid )); then bad=1; continue; fi
                ((records++))
                [[ $status == MISS ]] || ((hits++))
                print_result "$host" "$account" "$path" "$status" "$count" "$existing" "$msg"
            done < "$LOCAL_WORK/stdout"
            if [[ $code != 0 || $bad != 0 || $done_count != "$records" ]]; then
                report_transport "$code"
                if ((records)); then MESSAGE="${MESSAGE} Partial results shown."; fi
            elif [[ $scope == incomplete ]]; then
                HOST_FAILED=1
            else
                ((COMPLETE++))
                if ((hits==0)); then
                    ((HOST_MISSES++))
                    printf '[%s/%s] [MISS] %s' "$index" "${#HOSTS[@]}" "$host"
                    [[ $scope != home-only ]] || printf ' (HOME only)'
                    printf '\n'
                elif [[ $scope == home-only ]]; then
                    printf '  %s: HOME only (root scope not established).\n' "$host"
                fi
            fi
        fi
    fi
    if [[ -n $RESULT ]]; then print_result "$host" - - "$RESULT" 0 0 "$MESSAGE"; fi
    if ((VERBOSE)); then
        { printf '\n=== HOST: %s | %s | SSH exit: %s ===\n' "$host" "$(date)" "${code:-not connected}"; cat "$LOCAL_WORK/stdout" "$LOCAL_WORK/stderr"; } >> "$LOG_FILE" || { printf '[WARNING] Cannot append debug log.\n' >&2; LOG_FAILED=1; }
        if [[ -s $LOCAL_WORK/stderr ]]; then
            awk '!/^debug[0-9]+:/ && NF { print "  " substr($0,1,1000) }' "$LOCAL_WORK/stderr" | tr -d '\000-\010\013-\037\177' >&2
        fi
    fi
    ((PROCESSED++))
    if ((HOST_FAILED)); then ((FAILED++)); fi
    return 0
}
if [[ $MODE != check ]]; then
    if ((DRY_RUN)); then printf 'DRY RUN: %s (no key changes).\n' "$MODE"
    else printf 'WARNING: %s mode (no automatic backup).\n' "$MODE"; fi
fi
printf 'Scanning %d host(s).\n' "${#HOSTS[@]}"
index=0
for host in "${HOSTS[@]}"; do
    (( STOP_CODE == 0 )) || break
    ((index++))
    scan_host "$host" "$index"
done
printf 'Summary: %d/%d hosts processed | %d complete | %d with errors' "$PROCESSED" "${#HOSTS[@]}" "$COMPLETE" "$FAILED"
((HOST_MISSES == 0)) || printf ' | hosts without matches: %d' "$HOST_MISSES"
for status in FOUND DELETED REPLACED WOULD_DELETE WOULD_REPLACE MISS SKIPPED ERROR UNKNOWN; do
    total=${COUNTS[$status]:-0}
    ((total)) || continue
    printf ' | %s: %d' "$status" "$total"
done
(( ! DISCOVERY_FAILED )) || printf ' | incomplete discovery'
(( ! LOG_FAILED )) || printf ' | log error'
(( STOP_CODE == 0 )) || printf ' | interrupted; %d not started' "$(( ${#HOSTS[@]} - PROCESSED ))"
printf '\n'
if ((VERBOSE)); then
    for status in FOUND DELETED REPLACED WOULD_DELETE WOULD_REPLACE MISS SKIPPED ERROR UNKNOWN; do
        (( ${COUNTS[$status]:-0} )) || continue
        printf '  %-14s %5d file/result record(s), %d matching entries\n' "$status" "${COUNTS[$status]:-0}" "${ENTRIES[$status]:-0}"
    done
fi
(( STOP_CODE == 0 )) || exit "$STOP_CODE"
if (( DISCOVERY_FAILED || LOG_FAILED || FAILED )); then exit 1; fi
exit 0
