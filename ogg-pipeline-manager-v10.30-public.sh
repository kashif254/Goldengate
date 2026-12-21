#!/bin/ksh
# ==============================================================================
# Script Name : ogg-pipeline-manager.sh
# Version     : 10.30 (Anonymized Public Edition)
# Description : Interactive OGG Microservices Pipeline Manager
#               - Replicats & Extracts (List, Start, Stop, Drop, Recreate, Create)
#               - Distribution Paths (List, Start, Stop, Drop, Recreate, Create, Alter)
#               - DB Connections / Credential Store (List, Create/Update, Drop)
#               - PurgeExtTrails Tasks (19c CLI + Native AIX Perl REST Client)
#               - Lag Calculation w/ Log-Only ABEND Verdict, ASH-First Extended-Window SQL & prod_replicat_params.cfg Attribution
#               - Self-Handled Ctrl+C/Ctrl+X Break to Clean Prompt, Fast Step 2/3, Optional [y/n] ABEND/Restart Negative Impact Section & Zero-Truncation Dates/Rows
#               - Replicat ABEND Log Investigator (Report, Admin Server, ggserr.log + Export)
#               - Table Statistics Generator (DBMS_STATS, Heartbeat Tables Excluded Everywhere)
# OS / Shell  : AIX 7 (ksh88 compliant) | OGG 23c Server / 19c AdminClient
# ==============================================================================

SCRIPT_VERSION="10.30"
ADMINCLIENT="/u01/app/ogg/bin/adminclient"   # Override here or via ogg_config.cfg
CONFIG_FILE="ogg_config.cfg"

# ------------------------------------------------------------------------------
# TERMINAL / TTY SAFETY TRAP (Self-handles Ctrl+C & Ctrl+X -> Standard OS Prompt!)
# - Disables core dumps (ulimit -c 0) so Ctrl+X (SIGQUIT) exits cleanly with 0 core files
# - Saves ORIG_STTY and binds Ctrl+X (^X) as quit while script runs
# - Restores ORIG_STTY + explicit echo/icanon/sane line-editing on ANY exit/cancel
# ------------------------------------------------------------------------------
ulimit -c 0 2>/dev/null

ORIG_STTY=""
if [ -c /dev/tty ]; then
    ORIG_STTY=`stty -g < /dev/tty 2>/dev/null`
    stty quit '^X' < /dev/tty 2>/dev/null
fi

function restore_terminal_state {
    if [ -c /dev/tty ]; then
        if [ -n "${ORIG_STTY}" ]; then
            stty "${ORIG_STTY}" < /dev/tty 2>/dev/null
        else
            stty sane < /dev/tty 2>/dev/null
        fi
        # Force clean echo, canonical input, newline translation & flow control (fixes pre-broken TTY too!)
        stty echo icanon icrnl opost onlcr isig ixon < /dev/tty 2>/dev/null
        printf '\033[0m\033[?25h' > /dev/tty 2>/dev/null
    fi
}

trap 'restore_terminal_state' EXIT
trap 'restore_terminal_state; printf "\n>>> Script cancelled (Ctrl+C) -- terminal restored to standard prompt.\n" > /dev/tty 2>/dev/null; exit 130' INT
trap 'restore_terminal_state; printf "\n>>> Script cancelled (Ctrl+X) -- terminal restored to standard prompt.\n" > /dev/tty 2>/dev/null; exit 131' QUIT
trap 'restore_terminal_state; printf "\n>>> Script terminated -- terminal restored to standard prompt.\n" > /dev/tty 2>/dev/null; exit 143' TERM HUP

# ------------------------------------------------------------------------------
# DEFAULT CONNECTION SETTINGS (Values auto-loaded from local ogg_config.cfg)
# Reads OGG_URL, OGG_USER, OGG_PASS, LAG_DB_PASS (and optional LAG_DB_TNS,
# LAG_DB_USER, ALLOWED_HOST_PATTERN, WORK_BASE_DIR) from ogg_config.cfg.
# ------------------------------------------------------------------------------
DEFAULT_OGG_URL="https://ogg-nonprod.example.com:<PORT>"
DEFAULT_OGG_USER="oggadmin"

# Ensure AIX freeware paths are included if present
PATH=$PATH:/opt/freeware/bin:/usr/local/bin
export PATH

# ------------------------------------------------------------------------------
# 0. Script Directory & High-Visibility ANSI RED Alert/Warning Toolkit (AIX ksh88 Safe)
# ------------------------------------------------------------------------------
SCRIPT_DIR=`dirname "$0"`
[ -z "${SCRIPT_DIR}" ] && SCRIPT_DIR="."
PROD_DB_MEM_FILE="${SCRIPT_DIR}/prod_db_memory_params.cfg"
PROD_REP_PRM_FILE="${SCRIPT_DIR}/prod_replicat_params.cfg"

if [ "${NO_COLOR}" = "1" ]; then
    C_RST=""
    C_RED=""
    C_RED_BG=""
    C_YLW=""
    C_GRN=""
    C_CYN=""
    C_BLD=""
else
    _ESC=`printf '\033'`
    C_RST="${_ESC}[0m"
    C_RED="${_ESC}[1;31m"
    C_RED_BG="${_ESC}[1;37;41m"
    C_YLW="${_ESC}[1;33m"
    C_GRN="${_ESC}[1;32m"
    C_CYN="${_ESC}[1;36m"
    C_BLD="${_ESC}[1m"
fi

function print_alert_banner {
    _AB_TITLE="$1"
    printf '%s==========================================================================%s\n' "${C_RED}" "${C_RST}"
    printf '%s  %s  %s\n' "${C_RED_BG}" "${_AB_TITLE}" "${C_RST}"
    printf '%s==========================================================================%s\n' "${C_RED}" "${C_RST}"
}

function print_alert {
    printf '%s [!!! ALERT !!!] %s %s%s%s\n' "${C_RED_BG}" "${C_RST}" "${C_RED}" "$1" "${C_RST}"
}

function print_warn {
    printf '%s [WARNING] %s %s%s%s\n' "${C_RED_BG}" "${C_RST}" "${C_RED}" "$1" "${C_RST}"
}

function print_ok {
    printf '    %s[OK]%s %s\n' "${C_GRN}" "${C_RST}" "$1"
}

function print_bypass {
    printf '    %s[BYPASSED]%s %s\n' "${C_CYN}" "${C_RST}" "$1"
}

function print_section_ts {
    _SEC_LBL="$1"
    _NOW_TS=`date "+%a %d-%b-%Y %H:%M:%S %Z"`
    printf '%s>>> [%s] Current Date & Time: %s%s\n' "${C_CYN}" "${_SEC_LBL}" "${_NOW_TS}" "${C_RST}"
}

function ensure_prod_config_files {
    _CREATED_DB_MEM_CFG=0
    _CREATED_REP_PRM_CFG=0

    if [ ! -f "${PROD_DB_MEM_FILE}" ]; then
        cat << 'EOF_PROD_MEM_CFG' > "${PROD_DB_MEM_FILE}"
# ==============================================================================
# PRODUCTION PIPELINE DB MEMORY PARAMETERS (Baseline for Non-Prod Comparison)
# ==============================================================================
# INSTRUCTIONS:
#   Update the three sections below with ACTUAL memory parameter values from
#   your Production pipeline databases:
#     1) [PROD_SOURCE]  -> Production Source DB
#     2) [PROD_STAGING] -> Production Staging DB (e.g., *ST Replicats target)
#     3) [PROD_TARGET]  -> Production Target DB  (e.g., *TR Replicats target)
#
#   Accepted units: G / GB, M / MB, K / KB, or raw bytes / integer counts.
#   Leave blank to skip comparing a specific parameter.
#
# QUICK SQL TO EXTRACT THESE VALUES FROM EACH PROD DB:
#   SELECT name || '=' ||
#          CASE WHEN name IN ('processes','open_cursors','undo_retention') THEN value
#               WHEN TO_NUMBER(value) = 0 THEN '0'
#               WHEN TO_NUMBER(value) >= 1073741824 THEN ROUND(TO_NUMBER(value)/1073741824, 2) || 'G'
#               ELSE ROUND(TO_NUMBER(value)/1048576, 0) || 'M'
#          END
#   FROM v$parameter
#   WHERE name IN (
#     'sga_max_size','sga_target','streams_pool_size','db_cache_size',
#     'shared_pool_size','large_pool_size','pga_aggregate_target',
#     'pga_aggregate_limit','memory_target','memory_max_target',
#     'processes','open_cursors','undo_retention'
#   )
#   ORDER BY name;
# ==============================================================================

[PROD_SOURCE]
sga_max_size=
sga_target=
streams_pool_size=
db_cache_size=
shared_pool_size=
large_pool_size=
pga_aggregate_target=
pga_aggregate_limit=
memory_target=
memory_max_target=
processes=
open_cursors=
undo_retention=

[PROD_STAGING]
sga_max_size=
sga_target=
streams_pool_size=
db_cache_size=
shared_pool_size=
large_pool_size=
pga_aggregate_target=
pga_aggregate_limit=
memory_target=
memory_max_target=
processes=
open_cursors=
undo_retention=

[PROD_TARGET]
sga_max_size=
sga_target=
streams_pool_size=
db_cache_size=
shared_pool_size=
large_pool_size=
pga_aggregate_target=
pga_aggregate_limit=
memory_target=
memory_max_target=
processes=
open_cursors=
undo_retention=
EOF_PROD_MEM_CFG
        _CREATED_DB_MEM_CFG=1
    fi

    if [ ! -f "${PROD_REP_PRM_FILE}" ]; then
        cat << 'EOF_PROD_REP_CFG' > "${PROD_REP_PRM_FILE}"
# ==============================================================================
# PRODUCTION PIPELINE REPLICAT PARAMETERS (Baseline for Non-Prod Comparison)
# ==============================================================================
# INSTRUCTIONS:
#   Copy & paste ALL your Production Replicat parameter (.prm) contents below.
#   You can separate Replicats either by:
#     (A) Simply pasting raw OGG .prm text starting with "REPLICAT <NAME>", OR
#     (B) Using bracketed section headers like [REP01], [REP02], [RP_STAGE], etc.
#
# EXAMPLE FORMAT (delete or replace with your actual Prod Replicat .prm blocks):
#
# [REP01]
# REPLICAT REP01
# USERIDALIAS PDB_TGT1 DOMAIN OracleGoldenGate
# DBOPTIONS INTEGRATEDPARAMS(MAX_SGA_SIZE 4096, PARALLELISM 4, EAGER_SIZE 15100)
# BATCHSQL
# MAP_PARALLELISM 4
# APPLY_PARALLELISM 8
# SPLIT_TRANS_RECS 50000
# MAP APP_OWNER.APP_STAGING_TBL, TARGET APP_OWNER.APP_STAGING_TBL, KEYCOLS (COL_KEY1, COL_KEY2, COL_KEY3);
#
# [REP02]
# REPLICAT REP02
# ...
# ==============================================================================
EOF_PROD_REP_CFG
        _CREATED_REP_PRM_CFG=1
    fi
}

function detect_env_host {
    IS_NONPROD_HOST=0
    ENV_TAG="PRODUCTION / STANDARD"
    _U_CHK=`echo "${OGG_URL} ${DEP_SM_HOST} ${DEPLOYMENT}" | tr '[:upper:]' '[:lower:]'`
    case "${_U_CHK}" in
        *nonprod*|*dev*|*uat*|*qa*|*test*|*sit*|*staging*)
            IS_NONPROD_HOST=1
            ENV_TAG="NON-PROD (${DEPLOYMENT})"
            ;;
    esac
}

# ------------------------------------------------------------------------------
# 1. Load Configuration Safely (Literal Parser - Preserves $, #, @, !, &, \ in Passwords)
# ------------------------------------------------------------------------------
function load_config_safe {
    _CFG_FILE="$1"
    [ -f "${_CFG_FILE}" ] || return 0
    _TAB_CH=`printf '\t'`

    while IFS='' read -r _RAW_LINE || [ -n "${_RAW_LINE}" ]; do
        # Strip Windows CR (\r) safely without echo escape mangling
        _LINE=`printf '%s' "${_RAW_LINE}" | tr -d '\015'`

        # Trim leading spaces/tabs using pure ksh parameter expansion
        _TRIM="${_LINE}"
        while [ -n "${_TRIM}" ]; do
            case "${_TRIM}" in
                " "*)          _TRIM="${_TRIM# }" ;;
                "${_TAB_CH}"*) _TRIM="${_TRIM#${_TAB_CH}}" ;;
                *)             break ;;
            esac
        done

        # Skip blank lines and full-line comments
        case "${_TRIM}" in
            ""|\#*) continue ;;
        esac

        # Strip optional leading "export "
        case "${_TRIM}" in
            "export "*|"export${_TAB_CH}"*)
                _TRIM="${_TRIM#export}"
                while [ -n "${_TRIM}" ]; do
                    case "${_TRIM}" in
                        " "*)          _TRIM="${_TRIM# }" ;;
                        "${_TAB_CH}"*) _TRIM="${_TRIM#${_TAB_CH}}" ;;
                        *)             break ;;
                    esac
                done
                ;;
        esac

        # Line must contain '='
        case "${_TRIM}" in
            *=*) ;;
            *)   continue ;;
        esac

        # Split on FIRST '=' only (passwords may contain '=')
        _KEY="${_TRIM%%=*}"
        _VAL="${_TRIM#*=}"

        # Clean whitespace around key and validate identifier
        _KEY=`printf '%s' "${_KEY}" | tr -d ' \011'`
        printf '%s\n' "${_KEY}" | grep -E '^[A-Za-z_][A-Za-z0-9_]*$' >/dev/null 2>&1 || continue

        # Trim leading/trailing spaces/tabs around value wrapper
        while [ -n "${_VAL}" ]; do
            case "${_VAL}" in
                " "*)          _VAL="${_VAL# }" ;;
                "${_TAB_CH}"*) _VAL="${_VAL#${_TAB_CH}}" ;;
                *)             break ;;
            esac
        done
        while [ -n "${_VAL}" ]; do
            case "${_VAL}" in
                *" ")          _VAL="${_VAL% }" ;;
                *"${_TAB_CH}") _VAL="${_VAL%${_TAB_CH}}" ;;
                *)             break ;;
            esac
        done

        # Strip ONE matching outer quote pair ('...' or "...") WITHOUT expanding $, #, @, !, \
        case "${_VAL}" in
            \"*\")
                _VAL="${_VAL#\"}"
                _VAL="${_VAL%\"}"
                ;;
            \'*\')
                _VAL="${_VAL#\'}"
                _VAL="${_VAL%\'}"
                ;;
        esac

        # Escape embedded single quotes as '\'' and assign literally inside single quotes
        _ESC_VAL=$(printf '%s' "${_VAL}" | sed "s/'/'\\\\''/g")
        eval "${_KEY}='${_ESC_VAL}'"
    done < "${_CFG_FILE}"
}

# Locate ogg_config.cfg (current directory first, then script directory)
CFG_LOADED_FROM=""
if [ -f "${CONFIG_FILE}" ]; then
    CFG_LOADED_FROM="${CONFIG_FILE}"
    load_config_safe "${CONFIG_FILE}"
elif [ -f "${SCRIPT_DIR}/${CONFIG_FILE}" ]; then
    CONFIG_FILE="${SCRIPT_DIR}/${CONFIG_FILE}"
    CFG_LOADED_FROM="${CONFIG_FILE}"
    load_config_safe "${CONFIG_FILE}"
fi

# Apply defaults if OGG_URL / OGG_USER are not defined in ogg_config.cfg
[ -z "${OGG_URL}" ]  && OGG_URL="${DEFAULT_OGG_URL}"
[ -z "${OGG_USER}" ] && OGG_USER="${DEFAULT_OGG_USER}"

# Remember whether LAG_DB_PASS was pre-loaded from ogg_config.cfg
CFG_HAS_LAG_DB_PASS=0
if [ -n "${LAG_DB_PASS}" ]; then
    CFG_HAS_LAG_DB_PASS=1
    CFG_LAG_DB_PASS_SAVED="${LAG_DB_PASS}"
fi

# Ensure OGG_URL & OGG_PASS are configured (not left as placeholders)
_URL_IS_PLACEHOLDER=0
echo "${OGG_URL}" | grep -E 'example\.com|<PORT>|:PORT' >/dev/null 2>&1 && _URL_IS_PLACEHOLDER=1
if [ -z "${OGG_PASS}" ] || [ "${_URL_IS_PLACEHOLDER}" -eq 1 ]; then
    print_alert_banner "ACTION REQUIRED: CONFIGURE ogg_config.cfg"
    print_alert "Expected OGG_URL and OGG_PASS in local file: ${CONFIG_FILE}"
    print_alert "Create/update ${CONFIG_FILE} (chmod 600 ${CONFIG_FILE}) with:"
    echo '    OGG_URL="https://ogg-nonprod.example.com:<PORT>"'
    echo '    OGG_USER="oggadmin"'
    echo '    OGG_PASS="<your_ogg_password>"'
    echo '    LAG_DB_PASS="<your_target_db_password>"'
    echo '    # Optional safety lock (restricts connections to matching hostnames):'
    echo '    # ALLOWED_HOST_PATTERN="nonprod"'
    exit 1
fi

# Optional Host Safety Lock: set ALLOWED_HOST_PATTERN in ogg_config.cfg (e.g. "nonprod", "dev", "uat")
# to guard against accidental connections to Production Service Managers.
if [ -n "${ALLOWED_HOST_PATTERN}" ]; then
    _HOST_CHK=`echo "${OGG_URL}" | tr '[:upper:]' '[:lower:]'`
    _PAT_CHK=`echo "${ALLOWED_HOST_PATTERN}" | tr '[:upper:]' '[:lower:]'`
    case "${_HOST_CHK}" in
        *"${_PAT_CHK}"*) ;;
        *)
            print_alert_banner "ACCESS BLOCKED: HOST DOES NOT MATCH ALLOWED_HOST_PATTERN!"
            print_alert "Configured OGG_URL=[${OGG_URL}] does not match ALLOWED_HOST_PATTERN=[${ALLOWED_HOST_PATTERN}]. Aborting."
            exit 1
            ;;
    esac
fi

# ------------------------------------------------------------------------------
# 2. Setup Dynamic Working Directory (Inside work_dir Subfolder) & Helper Scripts
# ------------------------------------------------------------------------------
TIMESTAMP=`date +"%Y%m%d_%H%M%S"`
[ -z "${WORK_BASE_DIR}" ] && WORK_BASE_DIR="${SCRIPT_DIR}/work_dir"
WORKDIR="${WORK_BASE_DIR}/ogg_manager_${TIMESTAMP}"
PRM_BACKUP_DIR="${WORKDIR}/prm_backups"
PATH_BACKUP_DIR="${WORKDIR}/path_backups"
LAG_REPORT_DIR="${WORKDIR}/lag_reports"

mkdir -p "${PRM_BACKUP_DIR}" "${PATH_BACKUP_DIR}" "${LAG_REPORT_DIR}"
if [ $? -ne 0 ]; then
    echo "CRITICAL ERROR: Failed to create dynamic working directory ${WORKDIR}."
    exit 1
fi

# Native AIX Perl HTTP/REST Client (No curl or extra packages required)
cat << 'EOF_PERL' > "${WORKDIR}/ogg_rest.pl"
use strict;
use warnings;
use IO::Socket::INET;
use MIME::Base64;

my ($method, $url, $user, $pass, $payload) = @ARGV;
$payload = "" unless defined $payload;

if ($url =~ m|^http://([^/:]+):(\d+)(/.*)$|) {
    my ($host, $port, $path) = ($1, $2, $3);
    my $auth = encode_base64("$user:$pass", "");
    my $sock = IO::Socket::INET->new(
        PeerAddr => $host,
        PeerPort => $port,
        Proto    => 'tcp',
        Timeout  => 15
    );
    if (!$sock) {
        print "REST ERROR: Cannot connect to $host:$port ($!)\n";
        exit 1;
    }
    my $len = length($payload);
    print $sock "$method $path HTTP/1.0\r\n";
    print $sock "Host: $host:$port\r\n";
    print $sock "Authorization: Basic $auth\r\n";
    print $sock "Accept: application/json\r\n";
    if ($len > 0) {
        print $sock "Content-Type: application/json\r\n";
        print $sock "Content-Length: $len\r\n";
    }
    print $sock "Connection: close\r\n\r\n";
    print $sock $payload if $len > 0;

    my $in_body = 0;
    my $body = "";
    while (my $line = <$sock>) {
        if (!$in_body && $line =~ /^\r?\n$/) {
            $in_body = 1;
            next;
        }
        $body .= $line if $in_body;
    }
    close($sock);

    # Simple pretty-print for JSON output on terminal
    $body =~ s/,"/",\n  "/g;
    $body =~ s/\{/\{\n  /g;
    $body =~ s/\}/\n\}/g;
    print "$body\n";
} else {
    print "REST Notice: Native AIX socket requires http://host:port format (Current: $url)\n";
}
EOF_PERL

# Native AIX Perl Remote OGG REST Log & Rolled Report Fetcher (No local paths required)
# Fetches rolled Replicat reports (e.g. REP010.rpt, REP011.rpt) & deployment /messages (ggserr.log)
# Supports HTTP & HTTPS via curl (preferred, credentials via chmod-600 config) or Perl socket fallback
cat << 'EOF_PERL_FETCH' > "${WORKDIR}/ogg_fetch_logs.pl"
use strict;
use warnings;
use IO::Socket::INET;
use MIME::Base64;

my ($ogg_url, $deployment, $user, $pass, $rep_name, $out_dir) = @ARGV;
$ogg_url    ||= "";
$deployment ||= "";
$user       ||= "";
$pass       ||= "";
$rep_name   = uc($rep_name || "");
$out_dir    ||= ".";
$ogg_url    =~ s|/$||;

if ($ogg_url eq "" || $rep_name eq "") {
    print "REST_FETCH_NONE|0|0|\n";
    exit 0;
}

# Find curl binary if available on AIX
my $curl_bin = "";
for my $c ("/opt/freeware/bin/curl", "/usr/bin/curl", "/usr/local/bin/curl") {
    if (-x $c) { $curl_bin = $c; last; }
}

my $curl_cfg = "";
if ($curl_bin ne "") {
    $curl_cfg = "$out_dir/.curl_rest_$$.cfg";
    if (open(my $cfh, '>', $curl_cfg)) {
        chmod 0600, $curl_cfg;
        my $cu = $user; $cu =~ s/\\/\\\\/g; $cu =~ s/"/\\"/g;
        my $cp = $pass; $cp =~ s/\\/\\\\/g; $cp =~ s/"/\\"/g;
        print $cfh qq(user = "$cu:$cp"\n);
        close($cfh);
    } else {
        $curl_cfg = "";
    }
}

END {
    unlink $curl_cfg if defined($curl_cfg) && $curl_cfg ne "" && -f $curl_cfg;
}

sub http_get_raw {
    my ($full_url) = @_;
    if ($curl_bin ne "" && $curl_cfg ne "") {
        my $tmp_body = "$out_dir/.rest_body_$$.tmp";
        my $cmd = qq("$curl_bin" -s -k --max-time 15 -K "$curl_cfg" -H "Accept: application/json" -w "\\n__HTTP_CODE__%{http_code}" "$full_url" -o "$tmp_body" 2>/dev/null);
        my $rc = system($cmd);
        my $raw = "";
        if (open(my $bfh, '<', $tmp_body)) {
            local $/;
            $raw = <$bfh>;
            close($bfh);
        }
        unlink $tmp_body;
        return (0, "") if !defined($raw) || $raw eq "";
        my $code = 0;
        if ($raw =~ s/\r?\n__HTTP_CODE__(\d{3})\s*$//) {
            $code = $1 + 0;
        }
        return ($code, $raw);
    }

    # Pure Perl fallback (HTTP via IO::Socket::INET, HTTPS via IO::Socket::SSL if installed)
    if ($full_url =~ m|^(https?)://([^/:]+)(?::(\d+))?(/.*)$|i) {
        my ($scheme, $host, $port, $path) = (lc($1), $2, $3, $4);
        $port ||= ($scheme eq "https") ? 443 : 80;
        my $sock;
        if ($scheme eq "https") {
            eval {
                require IO::Socket::SSL;
                $sock = IO::Socket::SSL->new(
                    PeerAddr        => $host,
                    PeerPort        => $port,
                    Proto           => 'tcp',
                    Timeout         => 15,
                    SSL_verify_mode => 0,
                );
            };
        } else {
            $sock = IO::Socket::INET->new(
                PeerAddr => $host,
                PeerPort => $port,
                Proto    => 'tcp',
                Timeout  => 15,
            );
        }
        return (0, "") unless $sock;
        my $auth = encode_base64("$user:$pass", "");
        print $sock "GET $path HTTP/1.0\r\n";
        print $sock "Host: $host:$port\r\n";
        print $sock "Authorization: Basic $auth\r\n";
        print $sock "Accept: application/json\r\n";
        print $sock "Connection: close\r\n\r\n";
        local $/;
        my $resp = <$sock>;
        close($sock);
        return (0, "") unless defined $resp;
        my ($hdr, $body) = split(/\r?\n\r?\n/, $resp, 2);
        $body = "" unless defined $body;
        my $code = 0;
        $code = $1 + 0 if defined($hdr) && $hdr =~ m|^HTTP/\d+\.\d+\s+(\d{3})|i;
        return ($code, $body);
    }
    return (0, "");
}

sub json_unescape {
    my ($s) = @_;
    return "" unless defined $s;
    $s =~ s/\\u([0-9a-fA-F]{4})/chr(hex($1))/ge;
    $s =~ s/\\n/\n/g;
    $s =~ s/\\r//g;
    $s =~ s/\\t/\t/g;
    $s =~ s/\\\//\//g;
    $s =~ s/\\"/"/g;
    $s =~ s/\\\\/\\/g;
    return $s;
}

sub extract_json_strings_from_array {
    my ($arr_body) = @_;
    my @lines;
    while ($arr_body =~ /"((?:\\.|[^"\\])*)"/gs) {
        push @lines, json_unescape($1);
    }
    return @lines;
}

sub unwrap_ogg_report_body {
    my ($body) = @_;
    return "" unless defined($body) && $body ne "";
    if ($body =~ /"lines"\s*:\s*\[(.*)\]/s) {
        my $arr = $1;
        # Trim trailing closing brackets after the lines array ends if other keys follow
        my @lines;
        my $pos = 0;
        my $len = length($arr);
        while ($pos < $len) {
            my $ch = substr($arr, $pos, 1);
            if ($ch eq '"') {
                my $str = "";
                $pos++;
                while ($pos < $len) {
                    my $c = substr($arr, $pos, 1);
                    if ($c eq '\\' && $pos + 1 < $len) {
                        $str .= $c . substr($arr, $pos + 1, 1);
                        $pos += 2;
                    } elsif ($c eq '"') {
                        $pos++;
                        last;
                    } else {
                        $str .= $c;
                        $pos++;
                    }
                }
                push @lines, json_unescape($str);
            } elsif ($ch eq ']') {
                last;
            } else {
                $pos++;
            }
        }
        return join("\n", @lines) . "\n" if @lines;
    }
    if ($body =~ /"(?:report|text|content)"\s*:\s*"((?:\\.|[^"\\])*)"/s) {
        return json_unescape($1) . "\n";
    }
    return ($body =~ /^\s*\{/) ? "" : $body;
}

sub unwrap_ogg_messages_body {
    my ($body) = @_;
    return "" unless defined($body) && $body ne "";
    my @out;
    # Format 1: OGG 19c/21c/23ai/26ai JSON objects in response.items:
    #   {"severity":"ERROR","code":"OGG-01668","issued":"2026-12-08T08:12:45.123Z","message":"..."}
    while ($body =~ /\{([^{}]*"(?:issued|timestamp|time|message|text)"[^{}]*)\}/gs) {
        my $obj = $1;
        my ($ts, $sev, $code, $msg) = ("", "", "", "");
        $ts   = json_unescape($1) if $obj =~ /"(?:issued|timestamp|time)"\s*:\s*"((?:\\.|[^"\\])*)"/s;
        $sev  = json_unescape($1) if $obj =~ /"(?:severity|type|level)"\s*:\s*"((?:\\.|[^"\\])*)"/s;
        $code = json_unescape($1) if $obj =~ /"(?:code|id|name)"\s*:\s*"((?:\\.|[^"\\])*)"/s;
        $msg  = json_unescape($1) if $obj =~ /"(?:message|text|detail)"\s*:\s*"((?:\\.|[^"\\])*)"/s;
        next if $ts eq "" && $msg eq "";
        $msg =~ s/\r?\n/ /g;
        push @out, join("  ", grep { $_ ne "" } ($ts, $sev, $code, $msg));
    }
    return join("\n", @out) . "\n" if @out;
    # Format 2: lines array
    return unwrap_ogg_report_body($body);
}

# Candidate REST base paths: Service Manager proxy first, direct AdminServer second
my @bases;
push @bases, "/services/$deployment/adminsrvr/v2" if $deployment ne "";
push @bases, "/services/v2";

my @saved_files;
my $rpt_cnt = 0;
my $msg_ok  = 0;

# 1. Fetch rolled Replicat reports via REST API
my $active_base = "";
my @rpt_names;
for my $b (@bases) {
    my ($code, $body) = http_get_raw("$ogg_url$b/replicats/$rep_name/reports");
    if ($code == 200 && $body ne "") {
        $active_base = $b;
        my %seen;
        while ($body =~ /\b(\Q$rep_name\E\d*\.rpt)\b/gi) {
            my $rn = $1;
            next if $seen{uc($rn)}++;
            push @rpt_names, $rn;
        }
        last;
    }
}

# If list succeeded or failed, ensure rolled candidates REP010.rpt, REP011.rpt are checked
if (!@rpt_names) {
    @rpt_names = ("${rep_name}.rpt", "${rep_name}0.rpt", "${rep_name}1.rpt");
} else {
    # Prioritize rolled reports (0, 1, 2) and current report (up to 4 files total)
    my @prioritized = sort {
        my ($na) = ($a =~ /(\d+)\.rpt$/i); $na = -1 unless defined $na;
        my ($nb) = ($b =~ /(\d+)\.rpt$/i); $nb = -1 unless defined $nb;
        $na <=> $nb;
    } @rpt_names;
    @rpt_names = @prioritized[0 .. ($#prioritized > 3 ? 3 : $#prioritized)];
}

my @try_bases = ($active_base ne "") ? ($active_base) : @bases;
for my $rn (@rpt_names) {
    for my $b (@try_bases) {
        my ($code, $body) = http_get_raw("$ogg_url$b/replicats/$rep_name/reports/$rn");
        if ($code == 200 && $body ne "") {
            my $txt = unwrap_ogg_report_body($body);
            if ($txt ne "") {
                my $out_f = "$out_dir/rest_${rn}";
                if (open(my $ofh, '>', $out_f)) {
                    print $ofh $txt;
                    close($ofh);
                    push @saved_files, $out_f;
                    $rpt_cnt++;
                }
                $active_base = $b if $active_base eq "";
                last;
            }
        }
    }
}

# 2. Fetch deployment /messages (REST equivalent of ggserr.log) once per directory
my $msg_file = "$out_dir/rest_messages.log";
if (-s $msg_file) {
    $msg_ok = 1;
    push @saved_files, $msg_file;
} else {
    my @msg_bases = ($active_base ne "") ? ($active_base) : @bases;
    for my $b (@msg_bases) {
        for my $ep ("/messages", "/logs/ggserr.log") {
            my ($code, $body) = http_get_raw("$ogg_url$b$ep");
            if ($code == 200 && $body ne "") {
                my $txt = unwrap_ogg_messages_body($body);
                if ($txt ne "") {
                    if (open(my $mfh, '>', $msg_file)) {
                        print $mfh $txt;
                        close($mfh);
                        push @saved_files, $msg_file;
                        $msg_ok = 1;
                    }
                    last;
                }
            }
        }
        last if $msg_ok;
    }
}

print "REST_FETCH_OK|$rpt_cnt|$msg_ok|" . join(",", @saved_files) . "\n";
exit 0;
EOF_PERL_FETCH

# Native AIX Perl: Service Manager Deployment Detail Path Discovery
# Queries GET /services/v2/deployments/<DEPLOYMENT> (same API behind Service Manager Web UI Details)
# Falls back to parsing adminclient "info deployment <DEPLOYMENT>" output if provided
# Output: DEP_DETAIL_OK|<var_home>|<rpt_dir>|<log_dir>|<ggserr_path>|<ogg_home>|<sm_host>|<source>
cat << 'EOF_PERL_DEPDET' > "${WORKDIR}/ogg_deploy_detail.pl"
use strict;
use warnings;
use IO::Socket::INET;
use MIME::Base64;

my ($ogg_url, $deployment, $user, $pass, $out_dir, $info_dep_file) = @ARGV;
$ogg_url    ||= "";
$deployment ||= "";
$user       ||= "";
$pass       ||= "";
$out_dir    ||= ".";
$ogg_url    =~ s|/$||;

my $sm_host = "";
if ($ogg_url =~ m|^https?://([^/:]+)|i) {
    $sm_host = $1;
}

my $curl_bin = "";
for my $c ("/opt/freeware/bin/curl", "/usr/bin/curl", "/usr/local/bin/curl") {
    if (-x $c) { $curl_bin = $c; last; }
}

my $curl_cfg = "";
if ($curl_bin ne "" && $ogg_url ne "") {
    $curl_cfg = "$out_dir/.curl_dep_$$.cfg";
    if (open(my $cfh, '>', $curl_cfg)) {
        chmod 0600, $curl_cfg;
        my $cu = $user; $cu =~ s/\\/\\\\/g; $cu =~ s/"/\\"/g;
        my $cp = $pass; $cp =~ s/\\/\\\\/g; $cp =~ s/"/\\"/g;
        print $cfh qq(user = "$cu:$cp"\n);
        close($cfh);
    } else {
        $curl_cfg = "";
    }
}

END {
    unlink $curl_cfg if defined($curl_cfg) && $curl_cfg ne "" && -f $curl_cfg;
}

sub http_get_raw {
    my ($full_url) = @_;
    return (0, "") if $full_url eq "";
    if ($curl_bin ne "" && $curl_cfg ne "") {
        my $tmp_body = "$out_dir/.dep_body_$$.tmp";
        my $cmd = qq("$curl_bin" -s -k --max-time 12 -K "$curl_cfg" -H "Accept: application/json" -w "\\n__HTTP_CODE__%{http_code}" "$full_url" -o "$tmp_body" 2>/dev/null);
        system($cmd);
        my $raw = "";
        if (open(my $bfh, '<', $tmp_body)) {
            local $/;
            $raw = <$bfh>;
            close($bfh);
        }
        unlink $tmp_body;
        return (0, "") if !defined($raw) || $raw eq "";
        my $code = 0;
        $code = $1 + 0 if $raw =~ s/\r?\n__HTTP_CODE__(\d{3})\s*$//;
        return ($code, $raw);
    }

    if ($full_url =~ m|^(https?)://([^/:]+)(?::(\d+))?(/.*)$|i) {
        my ($scheme, $host, $port, $path) = (lc($1), $2, $3, $4);
        $port ||= ($scheme eq "https") ? 443 : 80;
        my $sock;
        if ($scheme eq "https") {
            eval {
                require IO::Socket::SSL;
                $sock = IO::Socket::SSL->new(
                    PeerAddr        => $host,
                    PeerPort        => $port,
                    Proto           => 'tcp',
                    Timeout         => 12,
                    SSL_verify_mode => 0,
                );
            };
        } else {
            $sock = IO::Socket::INET->new(
                PeerAddr => $host,
                PeerPort => $port,
                Proto    => 'tcp',
                Timeout  => 12,
            );
        }
        return (0, "") unless $sock;
        my $auth = encode_base64("$user:$pass", "");
        print $sock "GET $path HTTP/1.0\r\n";
        print $sock "Host: $host:$port\r\n";
        print $sock "Authorization: Basic $auth\r\n";
        print $sock "Accept: application/json\r\n";
        print $sock "Connection: close\r\n\r\n";
        local $/;
        my $resp = <$sock>;
        close($sock);
        return (0, "") unless defined $resp;
        my ($hdr, $body) = split(/\r?\n\r?\n/, $resp, 2);
        $body = "" unless defined $body;
        my $code = 0;
        $code = $1 + 0 if defined($hdr) && $hdr =~ m|^HTTP/\d+\.\d+\s+(\d{3})|i;
        return ($code, $body);
    }
    return (0, "");
}

sub clean_path {
    my ($p) = @_;
    return "" unless defined $p;
    $p =~ s/\\\//\//g;
    $p =~ s/^\s+//;
    $p =~ s/\s+$//;
    $p =~ s|/$||;
    return $p;
}

my ($var_home, $ogg_home, $etc_home, $data_home, $src) = ("", "", "", "", "NONE");

# 1. Primary: Query Service Manager REST API for Deployment Details
if ($ogg_url ne "" && $deployment ne "") {
    for my $ep ("/services/v2/deployments/$deployment", "/services/v2/deployments/$deployment/config") {
        my ($code, $body) = http_get_raw("$ogg_url$ep");
        next unless $code == 200 && $body ne "";

        # Direct JSON keys used across OGG 19c / 21c / 23ai / 26ai Service Manager
        $var_home  = clean_path($1) if $var_home  eq "" && $body =~ /"(?:oggVarHome|varHome|OGG_VAR_HOME)"\s*:\s*"([^"]+)"/i;
        $ogg_home  = clean_path($1) if $ogg_home  eq "" && $body =~ /"(?:oggHome|OGG_HOME)"\s*:\s*"([^"]+)"/i;
        $etc_home  = clean_path($1) if $etc_home  eq "" && $body =~ /"(?:oggEtcHome|etcHome|OGG_ETC_HOME)"\s*:\s*"([^"]+)"/i;
        $data_home = clean_path($1) if $data_home eq "" && $body =~ /"(?:oggDataHome|dataHome|OGG_DATA_HOME)"\s*:\s*"([^"]+)"/i;

        # Environment array shape: {"name":"OGG_VAR_HOME","value":"/u01/app/ogg/deployments/Deployment/var"}
        while ($body =~ /\{\s*"name"\s*:\s*"([^"]+)"\s*,\s*"value"\s*:\s*"([^"]+)"\s*\}/gsi) {
            my ($k, $v) = (uc($1), clean_path($2));
            $var_home  = $v if $k eq "OGG_VAR_HOME"  && $var_home  eq "";
            $ogg_home  = $v if $k eq "OGG_HOME"      && $ogg_home  eq "";
            $etc_home  = $v if $k eq "OGG_ETC_HOME"  && $etc_home  eq "";
            $data_home = $v if $k eq "OGG_DATA_HOME" && $data_home eq "";
        }
        while ($body =~ /\{\s*"value"\s*:\s*"([^"]+)"\s*,\s*"name"\s*:\s*"([^"]+)"\s*\}/gsi) {
            my ($v, $k) = (clean_path($1), uc($2));
            $var_home  = $v if $k eq "OGG_VAR_HOME"  && $var_home  eq "";
            $ogg_home  = $v if $k eq "OGG_HOME"      && $ogg_home  eq "";
            $etc_home  = $v if $k eq "OGG_ETC_HOME"  && $etc_home  eq "";
            $data_home = $v if $k eq "OGG_DATA_HOME" && $data_home eq "";
        }

        if ($var_home ne "" || $data_home ne "" || $etc_home ne "") {
            $src = "REST_SM";
            last;
        }
    }
}

# 2. Secondary Fallback: Parse AdminClient "info deployment <DEPLOYMENT>" text output
if ($var_home eq "" && defined($info_dep_file) && -s $info_dep_file) {
    if (open(my $ifh, '<', $info_dep_file)) {
        while (my $line = <$ifh>) {
            $line =~ s/\r?\n$//;
            if ($line =~ /(?:GoldenGate\s+Var\s+Home|OGG_VAR_HOME|Var\s+Home)\s*[:=]\s*(\/\S+)/i) {
                $var_home = clean_path($1);
                $src = "ADMINCLIENT";
            } elsif ($line =~ /(?:GoldenGate\s+Home|OGG_HOME)\s*[:=]\s*(\/\S+)/i && $ogg_home eq "") {
                $ogg_home = clean_path($1);
            } elsif ($line =~ /(?:GoldenGate\s+Data\s+Home|OGG_DATA_HOME)\s*[:=]\s*(\/\S+)/i && $data_home eq "") {
                $data_home = clean_path($1);
            } elsif ($line =~ /(?:GoldenGate\s+Etc\s+Home|OGG_ETC_HOME)\s*[:=]\s*(\/\S+)/i && $etc_home eq "") {
                $etc_home = clean_path($1);
            }
        }
        close($ifh);
    }
}

# Derive var_home from data_home (/var/lib/data -> /var) or etc_home (/etc -> /var) if needed
if ($var_home eq "" && $data_home ne "") {
    (my $derived = $data_home) =~ s|/lib/data$||;
    $var_home = $derived if $derived ne $data_home;
}
if ($var_home eq "" && $etc_home ne "") {
    (my $derived = $etc_home) =~ s|/etc$|/var|;
    $var_home = $derived if $derived ne $etc_home;
}

my $rpt_dir = ($var_home ne "") ? "$var_home/lib/report" : "";
my $log_dir = ($var_home ne "") ? "$var_home/log"        : "";
my $ggserr  = ($var_home ne "") ? "$var_home/log/ggserr.log" : "";

print join("|", "DEP_DETAIL_OK", $var_home, $rpt_dir, $log_dir, $ggserr, $ogg_home, $sm_host, $src) . "\n";
exit 0;
EOF_PERL_DEPDET

# Native AIX Perl: Single-Connection Remote OGG Log & Rolled Report Fetcher over OpenSSH
# - Works on IBM AIX 7 with zero third-party tools (no sshpass / expect required!)
# - Tries SSH key auth first; if password supplied, uses POSIX::setsid() + chmod-700 SSH_ASKPASS
# - Pulls rolled <REP>*.rpt, ggserr.log & adminsrvr*.log in ONE SSH session (safely truncating >5MB logs)
cat << 'EOF_PERL_SSHFETCH' > "${WORKDIR}/ogg_ssh_fetch.pl"
use strict;
use warnings;
use POSIX qw(setsid);

my ($host, $user, $pass_file, $remote_rpt_dir, $remote_log_dir, $rep_csv, $local_dir) = @ARGV;
$host           ||= "";
$user           ||= "ogguser";
$pass_file      ||= "";
$remote_rpt_dir ||= "";
$remote_log_dir ||= "";
$rep_csv        = uc($rep_csv || "");
$local_dir      ||= ".";

if ($host eq "" || ($remote_rpt_dir eq "" && $remote_log_dir eq "")) {
    print "SSH_FETCH_ERR|Missing remote host or remote log paths|\n";
    exit 1;
}

# Read password securely from chmod-600 temp file (never exposed in ps -ef)
my $pass = "";
if ($pass_file ne "" && -f $pass_file) {
    if (open(my $pfh, '<', $pass_file)) {
        local $/;
        $pass = <$pfh>;
        close($pfh);
        $pass = "" unless defined $pass;
        $pass =~ s/\r?\n$//;
    }
}

# Sanitize inputs strictly before building remote shell snippet
sub sh_q {
    my ($s) = @_;
    $s =~ s/'/'\\''/g;
    return "'$s'";
}

my @reps = grep { /^[A-Z0-9_\$#]+$/ } split(/,/, $rep_csv);
my $rep_regex = join("|", @reps);
$rep_regex = "." if $rep_regex eq "";

# Build a portable POSIX/sh single-pass collector for remote Linux or AIX OGG server
my $q_rpt = sh_q($remote_rpt_dir);
my $q_log = sh_q($remote_log_dir);
my $q_re  = sh_q($rep_regex);
my $q_rlist = sh_q(join(" ", @reps));

my $remote_cmd = <<'EOF_RCMD';
RPT_DIR=__RPT__
LOG_DIR=__LOG__
REP_LIST=__RLIST__
REP_RE=__RRE__
MAX_BYTES=5242880

emit_file() {
    _tag="$1"
    _path="$2"
    _mode="$3"
    [ -f "$_path" ] && [ -r "$_path" ] || return 0
    _base=`basename "$_path"`
    _sz=`wc -c < "$_path" 2>/dev/null | tr -d ' \t'`
    [ -z "$_sz" ] && _sz=0
    printf '___OGG_FILE_BEGIN___|%s|%s|%s\n' "$_tag" "$_base" "$_sz"
    if [ "$_sz" -le "$MAX_BYTES" ]; then
        cat "$_path" 2>/dev/null
    elif [ "$_mode" = "RPT" ]; then
        head -n 80 "$_path" 2>/dev/null
        echo "... [TRUNCATED MIDDLE OF LARGE REPORT > 5MB] ..."
        tail -n 8000 "$_path" 2>/dev/null
    else
        grep -E -i "$REP_RE" "$_path" 2>/dev/null | tail -n 5000
    fi
    printf '\n___OGG_FILE_END___\n'
}

if [ -n "$RPT_DIR" ] && [ -d "$RPT_DIR" ]; then
    for _r in $REP_LIST; do
        _rl=`echo "$_r" | tr '[:upper:]' '[:lower:]'`
        _cnt=0
        for _f in `ls -t "$RPT_DIR"/"${_r}"*.rpt "$RPT_DIR"/"${_rl}"*.rpt 2>/dev/null`; do
            [ -f "$_f" ] || continue
            emit_file "RPT" "$_f" "RPT"
            _cnt=`expr $_cnt + 1`
            [ "$_cnt" -ge 4 ] && break
        done
    done
fi

if [ -n "$LOG_DIR" ] && [ -d "$LOG_DIR" ]; then
    for _gf in "$LOG_DIR/ggserr.log" "$LOG_DIR/ggserr.log.1"; do
        [ -f "$_gf" ] && emit_file "GGSERR" "$_gf" "LOG"
    done
    _acnt=0
    for _af in `ls -t "$LOG_DIR"/adminsrvr*.log 2>/dev/null`; do
        [ -f "$_af" ] || continue
        emit_file "ADMIN" "$_af" "LOG"
        _acnt=`expr $_acnt + 1`
        [ "$_acnt" -ge 3 ] && break
    done
fi
EOF_RCMD

$remote_cmd =~ s/__RPT__/$q_rpt/g;
$remote_cmd =~ s/__LOG__/$q_log/g;
$remote_cmd =~ s/__RLIST__/$q_rlist/g;
$remote_cmd =~ s/__RRE__/$q_re/g;

my $askpass_script = "";
END {
    unlink $askpass_script if defined($askpass_script) && $askpass_script ne "" && -f $askpass_script;
}

sub run_ssh_capture {
    my ($use_pass) = @_;
    my $out_stream = "$local_dir/.ssh_stream_$$.tmp";
    my $err_stream = "$local_dir/.ssh_err_$$.tmp";

    my @cmd = (
        "ssh",
        "-o", "StrictHostKeyChecking=no",
        "-o", "ConnectTimeout=15",
        "-o", "LogLevel=ERROR",
    );
    if (!$use_pass) {
        push @cmd, "-o", "BatchMode=yes", "-o", "PasswordAuthentication=no";
    } else {
        push @cmd, "-o", "BatchMode=no", "-o", "NumberOfPasswordPrompts=1",
                   "-o", "PubkeyAuthentication=no",
                   "-o", "PreferredAuthentications=password,keyboard-interactive";
    }
    push @cmd, "${user}\@${host}", $remote_cmd;

    my $pid = fork();
    return (-1, "", "fork failed: $!") unless defined $pid;

    if ($pid == 0) {
        if ($use_pass) {
            eval { POSIX::setsid(); };
            $ENV{SSH_ASKPASS}         = $askpass_script;
            $ENV{SSH_ASKPASS_REQUIRE} = "force";
            $ENV{DISPLAY}             = "dummy:0";
        }
        open(STDIN,  '<', '/dev/null');
        open(STDOUT, '>', $out_stream);
        open(STDERR, '>', $err_stream);
        exec(@cmd) or exit 127;
    }

    waitpid($pid, 0);
    my $rc = $? >> 8;
    my ($out, $err) = ("", "");
    if (open(my $ofh, '<', $out_stream)) { local $/; $out = <$ofh>; close($ofh); }
    if (open(my $efh, '<', $err_stream)) { local $/; $err = <$efh>; close($efh); }
    unlink $out_stream, $err_stream;
    $out = "" unless defined $out;
    $err = "" unless defined $err;
    $err =~ s/\r?\n/ /g;
    return ($rc, $out, $err);
}

# Attempt 1: Non-interactive SSH key authentication first (fast, zero password needed if configured)
my ($rc, $stream, $err) = run_ssh_capture(0);

# Attempt 2: Password authentication via detached setsid() + chmod-700 SSH_ASKPASS helper
if ($rc != 0 && $pass ne "") {
    $askpass_script = "$local_dir/.askpass_$$.sh";
    if (open(my $afh, '>', $askpass_script)) {
        chmod 0700, $askpass_script;
        my $ep = $pass;
        $ep =~ s/'/'\\''/g;
        print $afh "#!/bin/sh\nprintf '%s\\n' '$ep'\n";
        close($afh);
        ($rc, $stream, $err) = run_ssh_capture(1);
    }
}

if ($rc != 0 && $stream !~ /___OGG_FILE_BEGIN___/) {
    $err =~ s/\|/ /g;
    print "SSH_FETCH_ERR|SSH to ${user}\@${host} failed (rc=$rc): $err|\n";
    exit 1;
}

# Unpack framed stream into $local_dir/rpt and $local_dir/log subdirectories
my $rpt_out = "$local_dir/rpt";
my $log_out = "$local_dir/log";
mkdir $rpt_out unless -d $rpt_out;
mkdir $log_out unless -d $log_out;

my (@saved_rpts, @saved_admins, @saved_ggserr);
my ($cur_fh, $cur_path, $cur_tag);

for my $line (split(/\n/, $stream)) {
    if ($line =~ /^___OGG_FILE_BEGIN___\|([^|]+)\|([^|]+)\|(\d+)$/) {
        close($cur_fh) if defined $cur_fh;
        $cur_fh = undef;
        my ($tag, $base) = ($1, $2);
        $base =~ s|[^A-Za-z0-9._-]|_|g;
        my $dst_dir = ($tag eq "RPT") ? $rpt_out : $log_out;
        $cur_path = "$dst_dir/$base";
        $cur_tag  = $tag;
        if (open(my $fh, '>', $cur_path)) {
            $cur_fh = $fh;
            if ($tag eq "RPT")       { push @saved_rpts,   $cur_path; }
            elsif ($tag eq "ADMIN")  { push @saved_admins, $cur_path; }
            elsif ($tag eq "GGSERR") { push @saved_ggserr, $cur_path; }
        }
        next;
    }
    if ($line =~ /^___OGG_FILE_END___$/) {
        close($cur_fh) if defined $cur_fh;
        $cur_fh = undef;
        next;
    }
    print $cur_fh "$line\n" if defined $cur_fh;
}
close($cur_fh) if defined $cur_fh;

my @all_saved = (@saved_rpts, @saved_ggserr, @saved_admins);
print join("|",
    "SSH_FETCH_OK",
    scalar(@saved_rpts),
    scalar(@saved_admins),
    scalar(@saved_ggserr),
    $rpt_out,
    $log_out,
    join(",", @all_saved)
) . "\n";
exit 0;
EOF_PERL_SSHFETCH

cat << 'EOF_AWK' > "${WORKDIR}/extract_prm.awk"
/^OGG .* 3> / { sub(/^OGG [^>]*> /, ""); in_prm=1; next }
/^view params / || /^OGG .* 4> / { in_prm=0 }
in_prm { print }
EOF_AWK

cat << 'EOF_AWK' > "${WORKDIR}/get_alias.awk"
!/^[[:space:]]*--/ && toupper($0) ~ /USERIDALIAS/ {
    for (i=1; i<=NF; i++) { if (toupper($i) == "USERIDALIAS") { nxt = i + 1; val = $nxt; gsub(/[,;]/, "", val); print val; exit } }
}
EOF_AWK

cat << 'EOF_AWK' > "${WORKDIR}/get_domain.awk"
!/^[[:space:]]*--/ && toupper($0) ~ /USERIDALIAS/ {
    for (i=1; i<=NF; i++) { if (toupper($i) == "DOMAIN") { nxt = i + 1; val = $nxt; gsub(/[,;]/, "", val); print val; exit } }
}
EOF_AWK

cat << 'EOF_AWK' > "${WORKDIR}/get_chkpt.awk"
/^Checkpoint table/ { val = $3; gsub(/\\n.*|[\42,]/, "", val); print val; exit }
EOF_AWK

cat << 'EOF_AWK' > "${WORKDIR}/get_exttrail.awk"
!/^[[:space:]]*--/ && toupper($1) == "EXTTRAIL" { val = $2; gsub(/[,;]/, "", val); print val; exit }
EOF_AWK

cat << 'EOF_AWK' > "${WORKDIR}/get_pdb.awk"
!/^[[:space:]]*--/ && toupper($1) == "SOURCECATALOG" { val = $2; gsub(/[,;]/, "", val); print val; exit }
EOF_AWK

cat << 'EOF_AWK' > "${WORKDIR}/parse_deps.awk"
BEGIN { in_table=0 }
/^[[:space:]]*-[[:space:]]+[A-Za-z0-9_]/ { print $2; next }
/^Deployment Name:[[:space:]]*/ { print $3; next }
/^Deployment/ { in_table=1; next }
/^-/ && in_table { next }
/^$/ || /^OGG / || /^====/ { in_table=0 }
in_table && NF > 0 && !/^Available/ { print $1 }
EOF_AWK

cat << 'EOF_AWK' > "${WORKDIR}/get_rep_trail.awk"
/Log Read Checkpoint.*File/ {
    for (i=1; i<=NF; i++) {
        if ($i == "File") {
            val = $(i+1);
            gsub(/[0-9]+$/, "", val);
            print val;
            exit;
        }
    }
}
EOF_AWK

cat << 'EOF_AWK' > "${WORKDIR}/get_mode.awk"
BEGIN { p = 0; i = 0; c = 0 }
NR <= 30 {
    line = toupper($0)
    if (line ~ /PARALLEL/) p = 1
    if (line ~ /INTEGRATED/) i = 1
    if (line ~ /COORDINATED/) c = 1
}
END { 
    if (p && i) print "PARALLEL INT"
    else if (p) print "PARALLEL"
    else if (i) print "INTEGRATED"
    else if (c) print "COORDINATED"
    else print "CLASSIC"
}
EOF_AWK

# --- Distribution Path Parsers (19c/23c Compatible) ---
cat << 'EOF_AWK' > "${WORKDIR}/parse_path_list.awk"
/^[[:space:]]*Path Name[[:space:]]*:/ {
    sub(/^[[:space:]]*Path Name[[:space:]]*:[[:space:]]*/, "")
    print $1
    next
}
/^[[:space:]]*(RUNNING|STOPPED|ABENDED)[[:space:]]+/ {
    print $2
    next
}
/^[[:space:]]*[A-Za-z0-9_-]+[[:space:]]+(RUNNING|STOPPED|ABENDED)[[:space:]]+/ {
    if ($1 != "EXTRACT" && $1 != "REPLICAT" && $1 != "Status" && $1 != "Program" && $1 != "Path") {
        print $1
    }
}
EOF_AWK

cat << 'EOF_AWK' > "${WORKDIR}/get_path_src.awk"
{
    for (i=1; i<=NF; i++) {
        if ($i ~ /^trail:\/\//) {
            val = $i
            gsub(/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]$/, "", val)
            print val
            exit
        }
    }
}
EOF_AWK

cat << 'EOF_AWK' > "${WORKDIR}/get_path_dst.awk"
{
    for (i=1; i<=NF; i++) {
        if ($i ~ /^(ws|wss|ogg|oggssl):\/\//) {
            val = $i
            gsub(/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]$/, "", val)
            print val
            exit
        }
    }
}
EOF_AWK

cat << 'EOF_AWK' > "${WORKDIR}/get_path_auth.awk"
toupper($0) ~ /AUTHENTICATION METHOD/ || toupper($0) ~ /USERIDALIAS/ {
    line = $0
    sub(/^.*:[[:space:]]*/, "", line)
    if (toupper(line) ~ /USERIDALIAS/) {
        print line
        exit
    }
}
EOF_AWK

cat << 'EOF_AWK' > "${WORKDIR}/get_path_enc.awk"
toupper($0) ~ /ENCRYPTION PROFILE/ || toupper($0) ~ /ENCRYPTION ALGORITHM/ {
    line = $0
    sub(/^.*:[[:space:]]*/, "", line)
    if (toupper(line) !~ /NONE/ && line != "") {
        print line
        exit
    }
}
EOF_AWK


# Native AIX Perl Formatted Excel (.xlsx) Exporter for Heartbeat Lag Analysis
# Generates 3 Tabs: [Lag Summary], [Lag Details], and [Lag Chart]
#   - True Root-Cause Stage & ABEND vs. Big-Txn Attribution in Lag Summary
#   - Exact-Timestamp XY Scatter Time-Series Graph (Pure Heartbeat Source_HB_Ts, ignoring ABEND/STOP):
#       * Blue Total Lag & Orange Extract Lag plotted directly at exact Source_HB_Ts timestamps
#       * Per-Episode Swinging Dotted Arrows via Chart UserShapes (xl/drawings/drawing2.xml):
#         Peak balloons at TOP (Red=Replicat, Orange=Extract, Teal=DataPump)
#         Start Lag (Green) & End Lag (Purple) balloons at BOTTOM
# Uses core IO::Compress::Zip & Time::Local (zero external packages), with zip CLI & SpreadsheetML fallbacks
cat << 'EOF_PERL_XLS' > "${WORKDIR}/lag_to_excel.pl"
use strict;
use warnings;
use Time::Local qw(timegm);

my ($input_tsv, $output_file, $deployment, $start_ts, $end_ts, $rep_filter, $threshold, $awr_tsv, $abend_tsv, $graph_mode, $all_reps_tsv, $base_series_tsv) = @ARGV;
$graph_mode = uc($graph_mode || "DETAILED");
$graph_mode = "SIMPLE" if $graph_mode eq "2" || $graph_mode eq "S";
$graph_mode = "DETAILED" unless $graph_mode eq "SIMPLE";
$deployment ||= "N/A";
$start_ts   ||= "";
$end_ts     ||= "";
$rep_filter ||= "ALL";
$threshold  = (defined $threshold && $threshold =~ /^[0-9.]+$/) ? $threshold + 0 : 1800;
my $chart_threshold = ($threshold > 3600) ? $threshold : 3600;
my $episode_gap_sec = 5400; # 90 min quiet gap separates distinct lag episodes

my %MON_NUM = (
    JAN => 1, FEB => 2, MAR => 3, APR => 4, MAY => 5, JUN => 6,
    JUL => 7, AUG => 8, SEP => 9, OCT => 10, NOV => 11, DEC => 12
);
my @MON_STR = ("", "JAN", "FEB", "MAR", "APR", "MAY", "JUN", "JUL", "AUG", "SEP", "OCT", "NOV", "DEC");

sub norm_num {
    my ($v) = @_;
    return "" unless defined $v;
    $v =~ s/^\s+//;
    $v =~ s/\s+$//;
    $v =~ s/^\./0./;
    $v =~ s/^-\./-0./;
    return $v;
}

sub pos_num {
    my ($v) = @_;
    return 0 unless defined $v && $v =~ /^-?[0-9]+(\.[0-9]+)?$/;
    my $n = $v + 0;
    return ($n > 0) ? $n : 0;
}

# Convert epoch seconds (wall-clock EST encoded via timegm) to exact Excel serial date/time
sub epoch_to_xl_date {
    my ($ep) = @_;
    return sprintf("%.8f", ($ep / 86400.0) + 25569.0);
}

sub epoch_to_disp_ts {
    my ($ep) = @_;
    my ($s, $mi, $h, $d, $m, $y) = gmtime($ep);
    return sprintf("%02d-%s %02d:%02d:%02d", $d, $MON_STR[$m + 1], $h, $mi, $s);
}

sub epoch_to_full_ts {
    my ($ep) = @_;
    my ($s, $mi, $h, $d, $m, $y) = gmtime($ep);
    return sprintf("%04d-%02d-%02d %02d:%02d:%02d", $y + 1900, $m + 1, $d, $h, $mi, $s);
}

sub classify_cause {
    my ($ext_name, $ext_lag, $dp_name, $dp_lag, $rep_name, $rep_lag) = @_;
    my $e = ($ext_lag > 0) ? $ext_lag : 0;
    my $d = ($dp_lag  > 0) ? $dp_lag  : 0;
    my $r = ($rep_lag > 0) ? $rep_lag : 0;
    my $sum = $e + $d + $r;

    $ext_name = "(UNKNOWN_EXT)" if !defined($ext_name) || $ext_name eq "";
    $dp_name  = "(UNKNOWN_DP)"  if !defined($dp_name)  || $dp_name  eq "";
    $rep_name = "(UNKNOWN_REP)" if !defined($rep_name) || $rep_name eq "";

    if ($e >= $d && $e >= $r && $e > 0) {
        my $pct = ($sum > 0) ? sprintf("%.1f", ($e / $sum) * 100) : "100.0";
        return ("EXTRACT", $ext_name, "Extract: $ext_name", $pct);
    } elsif ($d >= $e && $d >= $r && $d > 0) {
        my $pct = ($sum > 0) ? sprintf("%.1f", ($d / $sum) * 100) : "100.0";
        return ("DATAPUMP", $dp_name, "DataPump: $dp_name", $pct);
    } else {
        my $pct = ($sum > 0) ? sprintf("%.1f", ($r / $sum) * 100) : "0.0";
        return ("REPLICAT", $rep_name, "Replicat: $rep_name", $pct);
    }
}

sub parse_ts_to_epoch_sec {
    my ($ts) = @_;
    return undef unless defined $ts;
    $ts =~ s/^\s+//;
    $ts =~ s/\s+$//;
    if ($ts =~ /^(\d{4})-(\d{2})-(\d{2})(?:[ T](\d{2}):(\d{2})(?::(\d{2}))?)?/) {
        my ($y, $m, $d, $h, $mi, $s) = ($1, $2, $3, defined($4)?$4:0, defined($5)?$5:0, defined($6)?$6:0);
        my $ep = eval { timegm($s, $mi, $h, $d, $m - 1, $y) };
        return $ep if defined $ep;
    }
    if ($ts =~ /^(\d{1,2})-([A-Za-z]{3})-(\d{2,4})(?:[ T](\d{2}):(\d{2})(?::(\d{2}))?)?/) {
        my ($d, $mon_s, $y, $h, $mi, $s) = ($1, uc($2), $3, defined($4)?$4:0, defined($5)?$5:0, defined($6)?$6:0);
        my $m = $MON_NUM{$mon_s};
        return undef unless defined $m;
        $y += 2000 if length($y) == 2;
        my $ep = eval { timegm($s, $mi, $h, $d, $m - 1, $y) };
        return $ep if defined $ep;
    }
    return undef;
}

sub short_ts {
    my ($ts) = @_;
    return "N/A" unless defined($ts) && $ts ne "";
    (my $s = $ts) =~ s/\.\d+$//;
    return $s;
}

sub compact_ts {
    my ($ts) = @_;
    my $s = short_ts($ts);
    $s =~ s/^(\d{1,2}-[A-Za-z]{3})-\d{2,4}(\s+\d{2}:\d{2}:\d{2})/$1$2/;
    return $s;
}

sub fmt_commas {
    my ($n) = @_;
    $n = 0 unless defined $n;
    my $s = sprintf("%d", int($n + 0.5));
    while ($s =~ s/^(-?\d+)(\d{3})/$1,$2/) {}
    return $s;
}

sub fmt_hms {
    my ($sec) = @_;
    $sec = 0 if !defined($sec) || $sec < 0;
    my $s = int($sec + 0.5);
    my $h = int($s / 3600);
    my $m = int(($s % 3600) / 60);
    my $r = $s % 60;
    return sprintf("%02d:%02d:%02d", $h, $m, $r);
}

sub fmt_hms_words {
    my ($sec) = @_;
    $sec = 0 if !defined($sec) || $sec < 0;
    my $s = int($sec + 0.5);
    my $h = int($s / 3600);
    my $m = int(($s % 3600) / 60);
    my $r = $s % 60;
    return sprintf("%02dh %02dm %02ds", $h, $m, $r);
}

my @rows;
if (defined($input_tsv) && $input_tsv ne "" && -f $input_tsv) {
    open(my $fh, '<', $input_tsv) or die "Cannot open input file $input_tsv: $!\n";
    while (my $line = <$fh>) {
        $line =~ s/\r?\n$//;
        next if $line =~ /^\s*$/;
        my @cols = split(/\|/, $line, -1);
        next if scalar(@cols) < 10;
        for my $i (0..9) {
            $cols[$i] = "" unless defined $cols[$i];
            $cols[$i] =~ s/^\s+//;
            $cols[$i] =~ s/\s+$//;
            if ($i == 2 || $i == 4 || $i == 6 || $i == 7 || $i == 8 || $i == 9) {
                $cols[$i] = norm_num($cols[$i]);
            }
        }
        push @rows, [@cols[0..9]];
    }
    close($fh);
}

my $total_rows = scalar(@rows);

# Load complete window-wide inventory of ALL Replicats (including healthy ones below threshold)
# Format: Replicat|Total_HB_Rows|Exceed_Rows|Avg_Total_Lag|Max_Total_Lag|Max_Ext_Lag|Max_DP_Lag|Max_Rep_Lag|Peak_TS_EST
my @all_reps_inv;
my %all_reps_map;
if (defined($all_reps_tsv) && $all_reps_tsv ne "" && -s $all_reps_tsv && open(my $irfh, '<', $all_reps_tsv)) {
    while (my $line = <$irfh>) {
        $line =~ s/\r?\n$//;
        next if $line =~ /^\s*$/ || $line =~ /^(ORA-|SP2-)/;
        my @c = split(/\|/, $line, -1);
        next if scalar(@c) < 9;
        for my $i (0..8) {
            $c[$i] = "" unless defined $c[$i];
            $c[$i] =~ s/^\s+//;
            $c[$i] =~ s/\s+$//;
            $c[$i] = norm_num($c[$i]) if $i >= 1 && $i <= 7;
        }
        my $rk = uc($c[0]);
        next if $rk eq "";
        my $rec = {
            rep      => $rk,
            tot_hb   => pos_num($c[1]),
            exc_rows => pos_num($c[2]),
            avg_tot  => pos_num($c[3]),
            max_tot  => pos_num($c[4]),
            max_ext  => pos_num($c[5]),
            max_dp   => pos_num($c[6]),
            max_rep  => pos_num($c[7]),
            peak_ts  => ($c[8] ne "" ? $c[8] : "N/A"),
        };
        push @all_reps_inv, $rec;
        $all_reps_map{$rk} = $rec;
    }
    close($irfh);
}

# Load lightweight hourly baseline series for ALL Replicats (so healthy replicats show real lag curves!)
# Format: Hour_EST_ISO|Replicat|Max_Total_Lag|Max_Rep_Lag|Max_Ext_Lag|Max_DP_Lag|Max_Read_Lag|Max_Apply_Lag|Sample_Cnt
my %base_by_rep;
if (defined($base_series_tsv) && $base_series_tsv ne "" && -s $base_series_tsv && open(my $bsfh, '<', $base_series_tsv)) {
    while (my $line = <$bsfh>) {
        $line =~ s/\r?\n$//;
        next if $line =~ /^\s*$/ || $line =~ /^(ORA-|SP2-)/;
        my @c = split(/\|/, $line, -1);
        next if scalar(@c) < 9;
        for my $i (0..8) {
            $c[$i] = "" unless defined $c[$i];
            $c[$i] =~ s/^\s+//;
            $c[$i] =~ s/\s+$//;
            $c[$i] = norm_num($c[$i]) if $i >= 2 && $i <= 8;
        }
        my $ep = parse_ts_to_epoch_sec($c[0]);
        my $rk = uc($c[1]);
        next if !defined($ep) || $rk eq "";
        push @{ $base_by_rep{$rk} }, {
            ep      => $ep,
            ts      => $c[0],
            max_tot => pos_num($c[2]),
            max_lag => pos_num($c[3]),
            max_ext => pos_num($c[4]),
            max_dp  => pos_num($c[5]),
            max_rd  => pos_num($c[6]),
            max_ap  => pos_num($c[7]),
            cnt     => pos_num($c[8]),
        };
    }
    close($bsfh);
}

sub extract_table_from_sql {
    my ($sql) = @_;
    return "" unless defined $sql;
    my $s = $sql;
    $s =~ s|/\*.*?\*/| |gs;
    $s =~ s/\s+/ /g;
    if ($s =~ /\bUPDATE\s+(?:ONLY\s*\(\s*)?("?[A-Za-z0-9_\$#]+"?(?:\s*\.\s*"?[A-Za-z0-9_\$#]+"?)?)/i) {
        my $t = $1;
        $t =~ s/["\s]//g;
        return uc($t);
    }
    if ($s =~ /\bDELETE\s+(?:FROM\s+)?(?:ONLY\s*\(\s*)?("?[A-Za-z0-9_\$#]+"?(?:\s*\.\s*"?[A-Za-z0-9_\$#]+"?)?)/i) {
        my $t = $1;
        $t =~ s/["\s]//g;
        return uc($t);
    }
    return "";
}

my %awr_by_ep;
my %awr_ep_note;
my $awr_note = "";
if (defined($awr_tsv) && $awr_tsv ne "" && -s $awr_tsv) {
    if (open(my $afh, '<', $awr_tsv)) {
        while (my $line = <$afh>) {
            $line =~ s/\r?\n$//;
            next if $line =~ /^\s*$/;
            if ($line =~ /^AWR_NOTE\|(.*)$/) {
                $awr_note = $1;
                next;
            }
            if ($line =~ /^EP_NOTE\|([^|]+)\|(.*)$/) {
                $awr_ep_note{$1} = $2;
                next;
            }
            my @c = split(/\|/, $line, -1);
            next if scalar(@c) < 11;
            for my $i (0..12) {
                $c[$i] = "" unless defined $c[$i];
                $c[$i] =~ s/^\s+//;
                $c[$i] =~ s/\s+$//;
                if ($i == 1 || $i == 5 || $i == 6 || $i == 7 || $i == 8) {
                    $c[$i] = norm_num($c[$i]);
                }
            }
            $c[11] = "AWR" if $c[11] eq "";
            $c[12] = "N/A" if $c[12] eq "";
            if ($c[4] eq "" || $c[4] eq "." || $c[4] eq "N/A") {
                my $parsed_tbl = extract_table_from_sql($c[10]);
                $c[4] = ($parsed_tbl ne "") ? $parsed_tbl : "(Check SQL Text)";
            }
            my $ep_lbl = $c[0];
            push @{ $awr_by_ep{$ep_lbl} }, [@c[0..12]];
        }
        close($afh);
    }
}

sub nth_sunday_day {
    my ($year, $mon, $nth) = @_;
    my $ep1 = timegm(0, 0, 12, 1, $mon - 1, $year);
    my $wday = (gmtime($ep1))[6];
    my $first_sun = ($wday == 0) ? 1 : (8 - $wday);
    return $first_sun + 7 * ($nth - 1);
}

sub eastern_offset_sec_for_utc {
    my ($utc_ep) = @_;
    my ($y) = (gmtime($utc_ep))[5];
    $y += 1900;
    my $dst_start_utc = timegm(0, 0, 7, nth_sunday_day($y, 3, 2), 2, $y);
    my $dst_end_utc   = timegm(0, 0, 6, nth_sunday_day($y, 11, 1), 10, $y);
    return ($utc_ep >= $dst_start_utc && $utc_ep < $dst_end_utc) ? -14400 : -18000;
}

my @abend_events;
if (defined($abend_tsv) && $abend_tsv ne "" && -s $abend_tsv) {
    if (open(my $abfh, '<', $abend_tsv)) {
        while (my $line = <$abfh>) {
            $line =~ s/\r?\n$//;
            next if $line =~ /^\s*$/;
            my @c = split(/\|/, $line, -1);
            next if scalar(@c) < 8;
            my $down_ep = parse_ts_to_epoch_sec($c[2]);
            my $up_ep   = ($c[3] ne "" && $c[3] ne "STILL_DOWN") ? parse_ts_to_epoch_sec($c[3]) : undef;
            next unless defined $down_ep;
            my $tzk = (defined($c[8]) && $c[8] ne "") ? $c[8] : "NAIVE";
            push @abend_events, {
                rep      => uc($c[0]),
                ev_type  => $c[1],
                down_iso => $c[2],
                up_iso   => $c[3],
                down_ep  => $down_ep,
                up_ep    => $up_ep,
                down_sec => ($c[4] =~ /^[0-9.]+$/) ? $c[4] + 0 : 0,
                down_hms => $c[5],
                err_code => $c[6],
                err_msg  => $c[7],
                tz_known => $tzk,
            };
        }
        close($abfh);
    }
}

my %comp_stats;
my $min_data_ep;
my $max_data_ep;
my $global_peak_lag   = -1;
my $global_peak_ts    = "N/A";
my $global_peak_cause = "N/A";
my @timed_records;

for my $r (@rows) {
    my $ts       = $r->[0];
    my $ext_name = ($r->[1] ne '') ? $r->[1] : '(UNKNOWN_EXT)';
    my $ext_lag  = pos_num($r->[2]);
    my $dp_name  = ($r->[3] ne '') ? $r->[3] : '(UNKNOWN_DP)';
    my $dp_lag   = pos_num($r->[4]);
    my $rep_name = ($r->[5] ne '') ? $r->[5] : '(UNKNOWN_REP)';
    my $read_lag = pos_num($r->[6]);
    my $app_lag  = pos_num($r->[7]);
    my $rep_lag  = $read_lag + $app_lag;
    my $tot_lag  = pos_num($r->[8]);

    my ($stage, $cname, $clabel, $cpct) = classify_cause($ext_name, $ext_lag, $dp_name, $dp_lag, $rep_name, $rep_lag);
    $r->[10] = $clabel;

    if (!exists $comp_stats{$clabel}) {
        $comp_stats{$clabel} = {
            stage    => $stage,
            name     => $cname,
            count    => 0,
            sum_tot  => 0,
            min_tot  => $tot_lag,
            max_tot  => $tot_lag,
            max_ext  => $ext_lag,
            max_dp   => $dp_lag,
            max_rep  => $rep_lag,
            first_ts => $ts,
            last_ts  => $ts,
            peak_ts  => $ts,
        };
    }
    my $s = $comp_stats{$clabel};
    $s->{count}++;
    $s->{sum_tot} += $tot_lag;
    $s->{min_tot}  = $tot_lag if $tot_lag < $s->{min_tot};
    if ($tot_lag > $s->{max_tot}) {
        $s->{max_tot} = $tot_lag;
        $s->{peak_ts} = $ts;
    }
    $s->{max_ext} = $ext_lag if $ext_lag > $s->{max_ext};
    $s->{max_dp}  = $dp_lag  if $dp_lag  > $s->{max_dp};
    $s->{max_rep} = $rep_lag if $rep_lag > $s->{max_rep};
    $s->{last_ts} = $ts;

    my $ep_sec = parse_ts_to_epoch_sec($ts);
    if (defined $ep_sec) {
        $min_data_ep = $ep_sec if !defined($min_data_ep) || $ep_sec < $min_data_ep;
        $max_data_ep = $ep_sec if !defined($max_data_ep) || $ep_sec > $max_data_ep;

        if ($tot_lag > $global_peak_lag) {
            $global_peak_lag   = $tot_lag;
            $global_peak_ts    = $ts;
            $global_peak_cause = $clabel;
        }
        push @timed_records, {
            ep_sec   => $ep_sec,
            ts       => $ts,
            lag      => $tot_lag,
            ext_name => $ext_name,
            ext_lag  => $ext_lag,
            dp_name  => $dp_name,
            dp_lag   => $dp_lag,
            rep_name => $rep_name,
            read_lag => $read_lag,
            app_lag  => $app_lag,
            rep_lag  => $rep_lag,
            clabel   => $clabel,
        };
    }
}

# ==============================================================================
# DETECT INDIVIDUAL LAG EPISODES (PER-REPLICAT) & SEPARATE ABEND vs. PROCESSING LAG
# ==============================================================================
sub xls_build_ep {
    my ($recs_ref) = @_;
    my @rs = sort { $a->{ep_sec} <=> $b->{ep_sec} } @$recs_ref;
    my $first = $rs[0];
    my $ep = {
        ep_num         => 0,
        count          => 0,
        recs           => \@rs,
        start_ep       => $first->{ep_sec},
        start_ts       => $first->{ts},
        start_lag      => $first->{lag},
        start_ext_lag  => $first->{ext_lag},
        start_dp_lag   => $first->{dp_lag},
        start_read_lag => $first->{read_lag},
        start_app_lag  => $first->{app_lag},
        end_ep         => $first->{ep_sec},
        end_ts         => $first->{ts},
        end_lag        => $first->{lag},
        peak_ep        => $first->{ep_sec},
        peak_ts        => $first->{ts},
        peak_lag       => $first->{lag},
        peak_ext_nm    => $first->{ext_name},
        peak_dp_nm     => $first->{dp_name},
        peak_rep_nm    => $first->{rep_name},
        sum_ext_lag    => 0,
        sum_dp_lag     => 0,
        sum_read_lag   => 0,
        sum_app_lag    => 0,
        sum_rep_lag    => 0,
        max_ext_lag    => 0,
        max_dp_lag     => 0,
        max_rep_lag    => 0,
        has_abend      => 0,
        ab_confirmed   => 0,
        ab_start_ep    => undef,
        ab_end_ep      => undef,
        ab_dur_sec     => 0,
        ab_err_code    => "",
        ab_err_msg     => "",
        ab_tz_shifted  => 0,
        plot_start_ep  => $first->{ep_sec},
        plot_peak_ep   => $first->{ep_sec},
        plot_end_ep    => $first->{ep_sec},
    };
    for my $rec (@rs) {
        $rec->{recv_ep} = int($rec->{ep_sec} + $rec->{lag} + 0.5);
        $rec->{read_ep} = int($rec->{ep_sec} + $rec->{ext_lag} + $rec->{dp_lag} + $rec->{read_lag} + 0.5);
        $ep->{count}++;
        $ep->{end_ep}  = $rec->{ep_sec};
        $ep->{end_ts}  = $rec->{ts};
        $ep->{end_lag} = $rec->{lag};
        $ep->{sum_ext_lag}  += $rec->{ext_lag};
        $ep->{sum_dp_lag}   += $rec->{dp_lag};
        $ep->{sum_read_lag} += $rec->{read_lag};
        $ep->{sum_app_lag}  += $rec->{app_lag};
        $ep->{sum_rep_lag}  += $rec->{rep_lag};
        if ($rec->{ext_lag} > $ep->{max_ext_lag}) { $ep->{max_ext_lag} = $rec->{ext_lag}; $ep->{peak_ext_nm} = $rec->{ext_name}; }
        if ($rec->{dp_lag}  > $ep->{max_dp_lag})  { $ep->{max_dp_lag}  = $rec->{dp_lag};  $ep->{peak_dp_nm}  = $rec->{dp_name};  }
        if ($rec->{rep_lag} > $ep->{max_rep_lag}) { $ep->{max_rep_lag} = $rec->{rep_lag}; $ep->{peak_rep_nm} = $rec->{rep_name}; }
        if ($rec->{lag} > $ep->{peak_lag}) {
            $ep->{peak_ep}  = $rec->{ep_sec};
            $ep->{peak_ts}  = $rec->{ts};
            $ep->{peak_lag} = $rec->{lag};
        }
    }
    return $ep;
}

sub xls_match_abend {
    my ($ep, $nm) = @_;
    my @recs = @{ $ep->{recs} };
    my $apply_end_ep = $recs[-1]{recv_ep};

    for my $pass (0, 1) {
        my $best_rst;
        for my $ab (@abend_events) {
            next if $ab->{rep} ne "" && $ab->{rep} ne uc($nm);
            next if $pass == 1 && $ab->{tz_known} eq "EXPLICIT_EST";

            my $sh   = ($pass == 1) ? eastern_offset_sec_for_utc($ab->{down_ep}) : 0;
            my $d_ep = $ab->{down_ep} + $sh;
            my $u_ep = defined($ab->{up_ep}) ? ($ab->{up_ep} + $sh) : undef;

            if ($ab->{ev_type} eq "ABEND" || $ab->{ev_type} eq "STOP") {
                my $ab_end = defined($u_ep) ? $u_ep : ($apply_end_ep + 3600);
                my @aff = grep {
                    ($_->{ep_sec} <= $ab_end + 900 && $_->{recv_ep} >= $d_ep - 300)
                    && (!defined($u_ep) || $_->{recv_ep} >= $u_ep - 300 || $_->{ep_sec} >= $d_ep - 300)
                } @recs;
                if (@aff) {
                    my $sidx = 0;
                    for my $i (0 .. $#recs) {
                        if ($recs[$i]{recv_ep} >= $d_ep - 120 && (!defined($u_ep) || $recs[$i]{recv_ep} >= $u_ep - 300)) {
                            $sidx = $i;
                            last;
                        }
                    }
                    return ("ABEND", {
                        ab => $ab, down_ep => $d_ep, up_ep => $u_ep, shifted => $pass,
                        split_idx => ($sidx > 0 && $recs[$sidx - 1]{recv_ep} < $d_ep - 300) ? $sidx : undef,
                    });
                }
            } elsif ($ab->{ev_type} eq "RESTART" && defined($u_ep)) {
                my $first_aff;
                for my $i (0 .. $#recs) {
                    my $r = $recs[$i];
                    if ($r->{ep_sec} < ($u_ep - 60) && $r->{recv_ep} >= ($u_ep - 300) && $r->{lag} >= 1800) {
                        $first_aff = $i;
                        last;
                    }
                }
                if (defined $first_aff) {
                    $best_rst = {
                        ab => $ab, up_ep => $u_ep, shifted => $pass,
                        split_idx => ($first_aff > 0 && $recs[$first_aff - 1]{recv_ep} < ($u_ep - 1800)) ? $first_aff : undef,
                    };
                    return ("RESTART", $best_rst) if $pass == 0;
                }
            }
        }
        return ("RESTART", $best_rst) if defined $best_rst;
    }
    return ("NONE", undef);
}

sub xls_find_mid_jump {
    my ($ep) = @_;
    my @recs = @{ $ep->{recs} };
    for my $i (1 .. $#recs) {
        my $gap_recv = $recs[$i]{recv_ep} - $recs[$i - 1]{recv_ep};
        my $r_pct = ($recs[$i]{lag} > 0) ? (($recs[$i]{read_lag} / $recs[$i]{lag}) * 100) : 0;
        if ($gap_recv >= 1800 && $recs[$i]{read_lag} >= 1800 && $r_pct >= 50) {
            return $i;
        }
    }
    return undef;
}

# Group records PER REPLICAT before 90-minute clustering
my %xls_by_rep;
for my $rec (@timed_records) {
    push @{ $xls_by_rep{ uc($rec->{rep_name}) } }, $rec;
}

my @raw_episodes;
for my $rk (sort keys %xls_by_rep) {
    my @rs = sort { $a->{ep_sec} <=> $b->{ep_sec} } @{ $xls_by_rep{$rk} };
    my @chunk;
    for my $r (@rs) {
        if (@chunk && ($r->{ep_sec} - $chunk[-1]{ep_sec}) > $episode_gap_sec) {
            push @raw_episodes, xls_build_ep(\@chunk);
            @chunk = ();
        }
        push @chunk, $r;
    }
    push @raw_episodes, xls_build_ep(\@chunk) if @chunk;
}

# Split any episode with pre-ABEND active lag followed by a mid-episode ABEND
my @episodes;
for my $ep (@raw_episodes) {
    if ($ep->{sum_rep_lag} > $ep->{sum_ext_lag} && $ep->{sum_rep_lag} > $ep->{sum_dp_lag}) {
        my ($mk, $md) = xls_match_abend($ep, $ep->{peak_rep_nm});
        my $sidx = (defined($md) && defined($md->{split_idx})) ? $md->{split_idx} : undef;
        if (defined($sidx) && $sidx > 0 && $sidx < scalar(@{ $ep->{recs} })) {
            my @pre  = @{ $ep->{recs} }[0 .. $sidx - 1];
            my @post = @{ $ep->{recs} }[$sidx .. $#{ $ep->{recs} }];
            push @episodes, xls_build_ep(\@pre), xls_build_ep(\@post);
            next;
        }
    }
    push @episodes, $ep;
}

@episodes = sort { ($a->{start_ep} <=> $b->{start_ep}) || (uc($a->{peak_rep_nm}) cmp uc($b->{peak_rep_nm})) } @episodes;

for my $ep (@episodes) {
    my ($st, $nm, $lbl, $pct) = classify_cause(
        $ep->{peak_ext_nm}, $ep->{sum_ext_lag},
        $ep->{peak_dp_nm},  $ep->{sum_dp_lag},
        $ep->{peak_rep_nm}, $ep->{sum_rep_lag}
    );
    $ep->{cause_stage} = $st;
    $ep->{cause_name}  = $nm;
    $ep->{cause_label} = ($st eq "REPLICAT") ? "Big Txn / Heavy DML: $nm" : $lbl;
    $ep->{cause_pct}   = $pct;
    $ep->{abend_note}  = "";

    # Default plot coordinates (for active non-ABEND lag episodes)
    $ep->{plot_start_ep} = $ep->{start_ep};
    $ep->{plot_peak_ep}  = $ep->{peak_ep};
    $ep->{plot_end_ep}   = $ep->{end_ep};
    for my $rec (@{ $ep->{recs} }) {
        $rec->{plot_ep} = $rec->{ep_sec};
    }

    if ($st eq "REPLICAT") {
        my $first_read_ep  = $ep->{recs}[0]{read_ep};
        my $apply_start_ep = $ep->{recs}[0]{recv_ep};
        my $read_pct       = ($ep->{sum_rep_lag} > 0) ? (($ep->{sum_read_lag} / $ep->{sum_rep_lag}) * 100) : 0;
        my $first_read_pct = ($ep->{start_lag} > 0) ? (($ep->{start_read_lag} / $ep->{start_lag}) * 100) : 0;

        my ($mkind, $mdata) = xls_match_abend($ep, $nm);

        if ($mkind eq "ABEND") {
            my $ab   = $mdata->{ab};
            my $d_ep = $mdata->{down_ep};
            my $u_ep = defined($mdata->{up_ep}) ? $mdata->{up_ep} : $first_read_ep;
            $u_ep = $d_ep + 60 if $u_ep <= $d_ep;
            my $tz_tag = $mdata->{shifted} ? " [UTC->EST]" : "";
            $ep->{cause_stage}   = "REPLICAT_ABEND";
            $ep->{cause_label}   = "ABEND/Outage: $nm";
            $ep->{has_abend}     = 1;
            $ep->{ab_confirmed}  = 1;
            $ep->{ab_start_ep}   = $d_ep;
            $ep->{ab_end_ep}     = $u_ep;
            $ep->{ab_dur_sec}    = $u_ep - $d_ep;
            $ep->{ab_err_code}   = $ab->{err_code} || $ab->{ev_type};
            $ep->{ab_err_msg}    = $ab->{err_msg}  || "";
            $ep->{ab_tz_shifted} = $mdata->{shifted};
            my $err_txt = ($ab->{err_code} ne "") ? " [$ab->{err_code}: $ab->{err_msg}]" : "";
            $ep->{abend_note} = "RED FLAG - REPLICAT ABEND/OUTAGE (NOT a big transaction): $nm ABEND " . epoch_to_full_ts($d_ep) . " -> Started " . (defined($mdata->{up_ep}) ? epoch_to_full_ts($u_ep) : "STILL_DOWN") . "$tz_tag (Downtime: " . fmt_hms($ep->{ab_dur_sec}) . ")$err_txt. (Note: Lag Chart plots raw Heartbeat Source_HB_Ts without ABEND/STOP adjustments.)";
        } elsif ($mkind eq "RESTART") {
            my $u_ep = $mdata->{up_ep};
            my $d_ep = $ep->{start_ep};
            $u_ep = $d_ep + 60 if $u_ep <= $d_ep;
            my $tz_tag = $mdata->{shifted} ? " [UTC->EST]" : "";
            $ep->{cause_stage}   = "REPLICAT_ABEND";
            $ep->{cause_label}   = "ABEND/Restart: $nm";
            $ep->{has_abend}     = 1;
            $ep->{ab_confirmed}  = 1;
            $ep->{ab_start_ep}   = $d_ep;
            $ep->{ab_end_ep}     = $u_ep;
            $ep->{ab_dur_sec}    = $u_ep - $d_ep;
            $ep->{ab_err_code}   = "RESTART";
            $ep->{ab_err_msg}    = $mdata->{ab}{err_msg} || "";
            $ep->{ab_tz_shifted} = $mdata->{shifted};
            $ep->{abend_note} = "RED FLAG - REPLICAT ABEND/RESTART (NOT a big transaction): $nm down ~" . epoch_to_full_ts($d_ep) . " -> Started " . epoch_to_full_ts($u_ep) . "$tz_tag (Downtime: ~" . fmt_hms($ep->{ab_dur_sec}) . "). (Note: Lag Chart plots raw Heartbeat Source_HB_Ts without ABEND/STOP adjustments.)";
        }
        # Strict log-only ABEND policy (v10.26): NEVER guess PROBABLE ABEND from Replicat_Read_Lag!
        # High Replicat_Read_Lag occurs normally when a large active transaction blocks serial trail reads.

        # CRITICAL: For ABEND episodes, plot lag at ACTUAL WALL-CLOCK PROCESSING TIME (Source_HB_Ts + Total_Lag >= ABEND End!)
        #           so ABEND downtime [ab_start_ep .. ab_end_ep] is NEVER plotted as lag!
        if ($ep->{has_abend}) {
            my $min_proc = $ep->{ab_end_ep} + 5;
            my ($p_st, $p_en, $p_pk, $p_pk_lag) = (undef, undef, undef, -1);
            my $seq_i = 0;
            for my $rec (@{ $ep->{recs} }) {
                my $raw_proc = int($rec->{ep_sec} + $rec->{lag} + 0.5);
                my $proc_ep  = ($raw_proc < $min_proc) ? ($min_proc + $seq_i * 5) : $raw_proc;
                $rec->{plot_ep} = $proc_ep;
                $p_st = $proc_ep if !defined($p_st) || $proc_ep < $p_st;
                $p_en = $proc_ep if !defined($p_en) || $proc_ep > $p_en;
                if ($rec->{lag} > $p_pk_lag) {
                    $p_pk_lag = $rec->{lag};
                    $p_pk     = $proc_ep;
                }
                $seq_i++;
            }
            $ep->{plot_start_ep} = defined($p_st) ? $p_st : $min_proc;
            $ep->{plot_peak_ep}  = defined($p_pk) ? $p_pk : $min_proc;
            $ep->{plot_end_ep}   = defined($p_en) ? $p_en : $min_proc;
        }
    }
}

# Merge any episodes for the same Replicat that belong to the SAME ABEND/RESTART outage window
# (matches on Replicat + same ABEND End/Restart within 30 min, even across sparse heartbeats or interleaved Replicats!)
my @merged_eps;
my %xls_ab_idx;
for my $ep (@episodes) {
    if ($ep->{has_abend}) {
        my $ak = uc($ep->{cause_name}) . "|" . int(($ep->{ab_end_ep} || 0) / 1800);
        if (exists $xls_ab_idx{$ak}) {
            my $prev = $merged_eps[ $xls_ab_idx{$ak} ];
            push @{ $prev->{recs} }, @{ $ep->{recs} };
            $prev->{count}        += $ep->{count};
            $prev->{end_ep}        = $ep->{end_ep}  if $ep->{end_ep} > $prev->{end_ep};
            $prev->{end_ts}        = $ep->{end_ts}  if $ep->{end_ep} >= $prev->{end_ep};
            $prev->{end_lag}       = $ep->{end_lag} if $ep->{end_ep} >= $prev->{end_ep};
            $prev->{sum_ext_lag}  += $ep->{sum_ext_lag};
            $prev->{sum_dp_lag}   += $ep->{sum_dp_lag};
            $prev->{sum_read_lag} += $ep->{sum_read_lag};
            $prev->{sum_app_lag}  += $ep->{sum_app_lag};
            $prev->{sum_rep_lag}  += $ep->{sum_rep_lag};
            $prev->{max_ext_lag}   = $ep->{max_ext_lag} if $ep->{max_ext_lag} > $prev->{max_ext_lag};
            $prev->{max_dp_lag}    = $ep->{max_dp_lag}  if $ep->{max_dp_lag}  > $prev->{max_dp_lag};
            $prev->{max_rep_lag}   = $ep->{max_rep_lag} if $ep->{max_rep_lag} > $prev->{max_rep_lag};
            if ($ep->{peak_lag} > $prev->{peak_lag}) {
                $prev->{peak_lag}     = $ep->{peak_lag};
                $prev->{peak_ep}      = $ep->{peak_ep};
                $prev->{peak_ts}      = $ep->{peak_ts};
                $prev->{plot_peak_ep} = $ep->{plot_peak_ep};
            }
            $prev->{plot_start_ep} = $ep->{plot_start_ep} if $ep->{plot_start_ep} < $prev->{plot_start_ep};
            $prev->{plot_end_ep}   = $ep->{plot_end_ep}   if $ep->{plot_end_ep}   > $prev->{plot_end_ep};
            next;
        }
        $xls_ab_idx{$ak} = scalar(@merged_eps);
    }
    push @merged_eps, $ep;
}
@episodes = @merged_eps;
for my $i (0 .. $#episodes) { $episodes[$i]{ep_num} = $i + 1; }

# ==============================================================================
# SHARED TIMELINE WINDOW & HELPER FUNCTIONS FOR PER-REPLICAT CHARTS
# (Each Replicat gets its own Chart Tab; Extract Lag is STRICTLY EXCLUDED!)
# ==============================================================================
my $win_start_ep = parse_ts_to_epoch_sec($start_ts);
my $win_end_ep   = parse_ts_to_epoch_sec($end_ts);
$win_start_ep = $min_data_ep if !defined($win_start_ep);
$win_end_ep   = $max_data_ep if !defined($win_end_ep);

for my $rec (@timed_records) {
    $win_start_ep = $rec->{ep_sec} if !defined($win_start_ep) || $rec->{ep_sec} < $win_start_ep;
    $win_end_ep   = $rec->{ep_sec} + 300 if !defined($win_end_ep) || ($rec->{ep_sec} + 300) > $win_end_ep;
}
for my $rk (keys %base_by_rep) {
    for my $bp (@{ $base_by_rep{$rk} }) {
        $win_start_ep = $bp->{ep} if !defined($win_start_ep) || $bp->{ep} < $win_start_ep;
        $win_end_ep   = $bp->{ep} + 3600 if !defined($win_end_ep) || ($bp->{ep} + 3600) > $win_end_ep;
    }
}

my ($x_min_ep, $x_max_ep) = (0, 0);
if (defined($win_start_ep) && defined($win_end_ep)) {
    $x_min_ep = int($win_start_ep / 3600) * 3600;
    my $rem   = $win_end_ep % 3600;
    $x_max_ep = ($rem > 0) ? (int($win_end_ep / 3600) + 1) * 3600 : $win_end_ep;
    $x_max_ep = $x_min_ep + 3600 if $x_max_ep <= $x_min_ep;
    my $cap_end = $x_min_ep + (2160 * 3600);
    $x_max_ep = $cap_end if $x_max_ep > $cap_end;
}
my $x_span_sec = ($x_max_ep > $x_min_ep) ? ($x_max_ep - $x_min_ep) : 3600;
my $x_span_hrs = $x_span_sec / 3600.0;
my $x_min_xl   = epoch_to_xl_date($x_min_ep);
my $x_max_xl   = epoch_to_xl_date($x_max_ep);

my $x_unit_hrs = 1;
if ($x_span_hrs > 360)    { $x_unit_hrs = 24; }
elsif ($x_span_hrs > 168) { $x_unit_hrs = 12; }
elsif ($x_span_hrs > 96)  { $x_unit_hrs = 6;  }
elsif ($x_span_hrs > 48)  { $x_unit_hrs = 4;  }
elsif ($x_span_hrs > 24)  { $x_unit_hrs = 2;  }
my $x_major_unit = sprintf("%.10f", $x_unit_hrs / 24.0);

# Chart inner plot area geometry (normalized 0..1 inside ChartSpace)
my $plot_x = 0.075;
my $plot_y = 0.220;
my $plot_w = 0.895;
my $plot_h = 0.380;

sub ep_to_plot_x {
    my ($t_ep) = @_;
    my $frac = ($x_span_sec > 0) ? (($t_ep - $x_min_ep) / $x_span_sec) : 0.5;
    $frac = 0.0 if $frac < 0.0;
    $frac = 1.0 if $frac > 1.0;
    return $plot_x + ($plot_w * $frac);
}

sub layout_balloon_row {
    my ($list, $y_top, $box_w, $box_h, $gap) = @_;
    my $n = scalar(@$list);
    return if $n == 0;
    my $min_x = 0.015;
    my $max_x = 0.985 - $box_w;
    my $step  = $box_w + $gap;
    if ($n > 1 && ($step * ($n - 1)) > ($max_x - $min_x)) {
        $box_w = (($max_x + $box_w - $min_x) - ($gap * ($n - 1))) / $n;
        $max_x = 0.985 - $box_w;
        $step  = $box_w + $gap;
    }
    for my $b (@$list) {
        my $x = $b->{x_pt} - ($box_w / 2.0);
        if ($b->{kind} eq 'start') { $x -= 0.045; }
        elsif ($b->{kind} eq 'end') { $x += 0.045; }
        $x = $min_x if $x < $min_x;
        $x = $max_x if $x > $max_x;
        $b->{bx} = $x;
        $b->{by} = $y_top;
        $b->{bw} = $box_w;
        $b->{bh} = $box_h;
    }
    for my $i (1 .. $n - 1) {
        if ($list->[$i]{bx} < $list->[$i - 1]{bx} + $step) {
            $list->[$i]{bx} = $list->[$i - 1]{bx} + $step;
        }
    }
    if ($list->[$n - 1]{bx} > $max_x) {
        $list->[$n - 1]{bx} = $max_x;
        for (my $i = $n - 2; $i >= 0; $i--) {
            if ($list->[$i]{bx} > $list->[$i + 1]{bx} - $step) {
                $list->[$i]{bx} = $list->[$i + 1]{bx} - $step;
            }
        }
        if ($list->[0]{bx} < $min_x) {
            $list->[0]{bx} = $min_x;
            for my $i (1 .. $n - 1) {
                $list->[$i]{bx} = $list->[$i - 1]{bx} + $step if $list->[$i]{bx} < $list->[$i - 1]{bx} + $step;
            }
        }
    }
}



sub xml_esc {
    my ($v) = @_;
    $v = "" unless defined $v;
    $v =~ s/&/&amp;/g;
    $v =~ s/</&lt;/g;
    $v =~ s/>/&gt;/g;
    $v =~ s/"/&quot;/g;
    $v =~ s/'/&apos;/g;
    return $v;
}

sub clamp01 {
    my ($v) = @_;
    return 0.005 if $v < 0.005;
    return 0.995 if $v > 0.995;
    return $v;
}

sub col_letter {
    my ($idx) = @_;
    my $str = "";
    $idx++;
    while ($idx > 0) {
        my $rem = ($idx - 1) % 26;
        $str = chr(65 + $rem) . $str;
        $idx = int(($idx - 1) / 26);
    }
    return $str;
}

sub cell_str {
    my ($col, $row, $val, $style) = @_;
    my $ref = col_letter($col) . $row;
    return qq(<c r="$ref" t="inlineStr" s="$style"><is><t>) . xml_esc($val) . qq(</t></is></c>);
}

sub cell_num {
    my ($col, $row, $val, $style) = @_;
    my $ref = col_letter($col) . $row;
    if (defined($val) && $val =~ /^-?[0-9]+(\.[0-9]+)?$/) {
        return qq(<c r="$ref" t="n" s="$style"><v>$val</v></c>);
    }
    return qq(<c r="$ref" t="inlineStr" s="$style"><is><t>) . xml_esc($val) . qq(</t></is></c>);
}

sub cell_blank {
    my ($col, $row, $style) = @_;
    my $ref = col_letter($col) . $row;
    return qq(<c r="$ref" s="$style"/>);
}

sub cell_formula {
    my ($col, $row, $formula, $style) = @_;
    my $ref = col_letter($col) . $row;
    return qq(<c r="$ref" s="$style"><f>) . xml_esc($formula) . qq(</f></c>);
}

sub build_user_shapes_xml {
    my ($bands_ref, $top_ref, $bot_ref) = @_;
    my @anchors;
    my $sid = 10;

    # 1. Emit Shaded ABEND Downtime Bands FIRST (so they sit cleanly behind arrows & balloons)
    for my $ab (@$bands_ref) {
        my $bx1 = clamp01($ab->{x1});
        my $bx2 = clamp01($ab->{x2});
        $bx2 = clamp01($bx1 + 0.008) if ($bx2 - $bx1) < 0.008;
        my $by1 = clamp01($ab->{y1});
        my $by2 = clamp01($ab->{y2});
        my $band_w = $bx2 - $bx1;
        my $band_id = $sid++;

        my $txt_body = "";
        if ($band_w >= 0.14) {
            my ($e1, $e2, $e3) = (xml_esc($ab->{line1}), xml_esc($ab->{line2}), xml_esc($ab->{line3}));
            $txt_body = qq(
      <cdr:txBody>
        <a:bodyPr wrap="square" lIns="45720" tIns="45720" rIns="45720" bIns="45720" anchor="ctr"/>
        <a:lstStyle/>
        <a:p><a:pPr algn="ctr"/><a:r><a:rPr lang="en-US" sz="950" b="1"><a:solidFill><a:srgbClr val="991B1B"/></a:solidFill><a:latin typeface="Calibri"/><a:cs typeface="Calibri"/></a:rPr><a:t>$e1</a:t></a:r></a:p>
        <a:p><a:pPr algn="ctr"/><a:r><a:rPr lang="en-US" sz="850" b="1"><a:solidFill><a:srgbClr val="7F1D1D"/></a:solidFill><a:latin typeface="Calibri"/><a:cs typeface="Calibri"/></a:rPr><a:t>$e2</a:t></a:r></a:p>
        <a:p><a:pPr algn="ctr"/><a:r><a:rPr lang="en-US" sz="800" b="0"><a:solidFill><a:srgbClr val="7F1D1D"/></a:solidFill><a:latin typeface="Calibri"/><a:cs typeface="Calibri"/></a:rPr><a:t>$e3</a:t></a:r></a:p>
      </cdr:txBody>);
        }

        push @anchors, sprintf(qq(  <cdr:relSizeAnchor>
    <cdr:from><cdr:x>%.4f</cdr:x><cdr:y>%.4f</cdr:y></cdr:from>
    <cdr:to><cdr:x>%.4f</cdr:x><cdr:y>%.4f</cdr:y></cdr:to>
    <cdr:sp macro="" textlink="">
      <cdr:nvSpPr>
        <cdr:cNvPr id="%d" name="ABEND Zone %d"/>
        <cdr:cNvSpPr/>
      </cdr:nvSpPr>
      <cdr:spPr>
        <a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/></a:xfrm>
        <a:prstGeom prst="rect"><a:avLst/></a:prstGeom>
        <a:solidFill><a:srgbClr val="FECACA"><a:alpha val="42000"/></a:srgbClr></a:solidFill>
        <a:ln w="15875"><a:solidFill><a:srgbClr val="DC2626"/></a:solidFill><a:prstDash val="dash"/></a:ln>
      </cdr:spPr>%s
    </cdr:sp>
  </cdr:relSizeAnchor>),
            $bx1, $by1, $bx2, $by2, $band_id, $band_id, $txt_body
        );
    }

    # 2. Emit Swinging Dotted Arrows + Callout Balloons
    my @combined = (
        map({ { %$_, zone => 'top' } } @$top_ref),
        map({ { %$_, zone => 'bot' } } @$bot_ref),
    );

    for my $b (@combined) {
        my $x1 = clamp01($b->{bx});
        my $y1 = clamp01($b->{by});
        my $x2 = clamp01($b->{bx} + $b->{bw});
        my $y2 = clamp01($b->{by} + $b->{bh});

        my $cx_start = $x1 + ($x2 - $x1) / 2.0;
        my $cy_start = ($b->{zone} eq 'top') ? $y2 : $y1;
        my $cx_end   = clamp01($b->{x_pt});
        my $cy_end   = ($b->{zone} eq 'top') ? clamp01($b->{y_pt} - 0.014) : clamp01($b->{y_pt} + 0.014);

        if (abs($cx_end - $cx_start) < 0.032) {
            my $nudge = ($b->{kind} eq 'start') ? -0.042 : (($b->{kind} eq 'end') ? 0.042 : (($cx_start <= 0.5) ? -0.042 : 0.042));
            my $cand = $cx_start + $nudge;
            $cand = $x1 + 0.015 if $cand < $x1 + 0.015;
            $cand = $x2 - 0.015 if $cand > $x2 - 0.015;
            $cx_start = $cand;
        }

        my $flip_h = ($cx_end < $cx_start) ? 1 : 0;
        my $flip_v = ($cy_end < $cy_start) ? 1 : 0;

        my $fx = clamp01($cx_start < $cx_end ? $cx_start : $cx_end);
        my $tx = clamp01($cx_start > $cx_end ? $cx_start : $cx_end);
        my $fy = clamp01($cy_start < $cy_end ? $cy_start : $cy_end);
        my $ty = clamp01($cy_start > $cy_end ? $cy_start : $cy_end);

        if (($tx - $fx) < 0.008) { $tx = clamp01($fx + 0.008); }
        if (($ty - $fy) < 0.008) { $ty = clamp01($fy + 0.008); }

        my $xfrm_attrs = "";
        $xfrm_attrs .= qq( flipH="1") if $flip_h;
        $xfrm_attrs .= qq( flipV="1") if $flip_v;

        my $conn_id = $sid++;
        my $box_id  = $sid++;
        my ($e1, $e2, $e3) = (xml_esc($b->{line1}), xml_esc($b->{line2}), xml_esc($b->{line3}));

        push @anchors, sprintf(qq(  <cdr:relSizeAnchor>
    <cdr:from><cdr:x>%.4f</cdr:x><cdr:y>%.4f</cdr:y></cdr:from>
    <cdr:to><cdr:x>%.4f</cdr:x><cdr:y>%.4f</cdr:y></cdr:to>
    <cdr:cxnSp macro="">
      <cdr:nvCxnSpPr>
        <cdr:cNvPr id="%d" name="Pointer %d"/>
        <cdr:cNvCxnSpPr/>
      </cdr:nvCxnSpPr>
      <cdr:spPr>
        <a:xfrm%s><a:off x="0" y="0"/><a:ext cx="0" cy="0"/></a:xfrm>
        <a:prstGeom prst="curvedConnector3"><a:avLst/></a:prstGeom>
        <a:ln w="19050" cap="rnd">
          <a:solidFill><a:srgbClr val="%s"/></a:solidFill>
          <a:prstDash val="dot"/>
          <a:tailEnd type="triangle" w="med" len="med"/>
        </a:ln>
      </cdr:spPr>
    </cdr:cxnSp>
  </cdr:relSizeAnchor>),
            $fx, $fy, $tx, $ty, $conn_id, $conn_id, $xfrm_attrs, $b->{border}
        );

        push @anchors, sprintf(qq(  <cdr:relSizeAnchor>
    <cdr:from><cdr:x>%.4f</cdr:x><cdr:y>%.4f</cdr:y></cdr:from>
    <cdr:to><cdr:x>%.4f</cdr:x><cdr:y>%.4f</cdr:y></cdr:to>
    <cdr:sp macro="" textlink="">
      <cdr:nvSpPr>
        <cdr:cNvPr id="%d" name="Balloon %d"/>
        <cdr:cNvSpPr/>
      </cdr:nvSpPr>
      <cdr:spPr>
        <a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/></a:xfrm>
        <a:prstGeom prst="roundRect"><a:avLst/></a:prstGeom>
        <a:solidFill><a:srgbClr val="%s"/></a:solidFill>
        <a:ln w="15875"><a:solidFill><a:srgbClr val="%s"/></a:solidFill></a:ln>
      </cdr:spPr>
      <cdr:txBody>
        <a:bodyPr wrap="square" lIns="45720" tIns="22860" rIns="45720" bIns="22860" anchor="ctr"/>
        <a:lstStyle/>
        <a:p><a:pPr algn="l"/><a:r><a:rPr lang="en-US" sz="850" b="1"><a:solidFill><a:srgbClr val="%s"/></a:solidFill><a:latin typeface="Calibri"/><a:cs typeface="Calibri"/></a:rPr><a:t>%s</a:t></a:r></a:p>
        <a:p><a:pPr algn="l"/><a:r><a:rPr lang="en-US" sz="850" b="1"><a:solidFill><a:srgbClr val="%s"/></a:solidFill><a:latin typeface="Calibri"/><a:cs typeface="Calibri"/></a:rPr><a:t>%s</a:t></a:r></a:p>
        <a:p><a:pPr algn="l"/><a:r><a:rPr lang="en-US" sz="750" b="0"><a:solidFill><a:srgbClr val="%s"/></a:solidFill><a:latin typeface="Calibri"/><a:cs typeface="Calibri"/></a:rPr><a:t>%s</a:t></a:r></a:p>
      </cdr:txBody>
    </cdr:sp>
  </cdr:relSizeAnchor>),
            $x1, $y1, $x2, $y2, $box_id, $box_id,
            $b->{fill}, $b->{border},
            $b->{tcolor}, $e1, $b->{bcolor}, $e2, $b->{bcolor}, $e3
        );
    }

    return qq(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<c:userShapes xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart" xmlns:cdr="http://schemas.openxmlformats.org/drawingml/2006/chartDrawing" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">
) . join("\n", @anchors) . qq(
</c:userShapes>);
}

my $styles_xml = <<'EOF_STYLES';
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <numFmts count="3">
    <numFmt numFmtId="164" formatCode="#,##0.00"/>
    <numFmt numFmtId="165" formatCode="#,##0"/>
    <numFmt numFmtId="166" formatCode="dd-mmm hh:mm:ss"/>
  </numFmts>
  <fonts count="7">
    <font><sz val="10"/><color rgb="FF1F2933"/><name val="Calibri"/></font>
    <font><b/><sz val="14"/><color rgb="FFFFFFFF"/><name val="Calibri"/></font>
    <font><b/><sz val="11"/><color rgb="FFFFFFFF"/><name val="Calibri"/></font>
    <font><b/><sz val="10"/><color rgb="FFFFFFFF"/><name val="Calibri"/></font>
    <font><b/><sz val="10"/><color rgb="FF8A5300"/><name val="Calibri"/></font>
    <font><b/><sz val="10"/><color rgb="FF9B1C1C"/><name val="Calibri"/></font>
    <font><b/><sz val="10"/><color rgb="FF065F46"/><name val="Calibri"/></font>
  </fonts>
  <fills count="9">
    <fill><patternFill patternType="none"/></fill>
    <fill><patternFill patternType="gray125"/></fill>
    <fill><patternFill patternType="solid"><fgColor rgb="FF1B365D"/></patternFill></fill>
    <fill><patternFill patternType="solid"><fgColor rgb="FF2C5282"/></patternFill></fill>
    <fill><patternFill patternType="solid"><fgColor rgb="FFF4F7FA"/></patternFill></fill>
    <fill><patternFill patternType="solid"><fgColor rgb="FFFFF3CD"/></patternFill></fill>
    <fill><patternFill patternType="solid"><fgColor rgb="FFF8D7DA"/></patternFill></fill>
    <fill><patternFill patternType="solid"><fgColor rgb="FFD9E2EC"/></patternFill></fill>
    <fill><patternFill patternType="solid"><fgColor rgb="FFECFDF5"/></patternFill></fill>
  </fills>
  <borders count="2">
    <border><left/><right/><top/><bottom/><diagonal/></border>
    <border>
      <left style="thin"><color rgb="FFD0D7DE"/></left>
      <right style="thin"><color rgb="FFD0D7DE"/></right>
      <top style="thin"><color rgb="FFD0D7DE"/></top>
      <bottom style="thin"><color rgb="FFD0D7DE"/></bottom>
      <diagonal/>
    </border>
  </borders>
  <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
  <cellXfs count="20">
    <xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>
    <xf numFmtId="0" fontId="1" fillId="2" borderId="0" xfId="0" applyFont="1" applyFill="1" applyAlignment="1"><alignment horizontal="left" vertical="center"/></xf>
    <xf numFmtId="0" fontId="2" fillId="3" borderId="0" xfId="0" applyFont="1" applyFill="1" applyAlignment="1"><alignment horizontal="left" vertical="center"/></xf>
    <xf numFmtId="0" fontId="3" fillId="2" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="center" vertical="center" wrapText="1"/></xf>
    <xf numFmtId="0" fontId="0" fillId="0" borderId="1" xfId="0" applyFont="1" applyBorder="1" applyAlignment="1"><alignment horizontal="left" vertical="center"/></xf>
    <xf numFmtId="0" fontId="0" fillId="4" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="left" vertical="center"/></xf>
    <xf numFmtId="164" fontId="0" fillId="0" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>
    <xf numFmtId="164" fontId="0" fillId="4" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>
    <xf numFmtId="164" fontId="4" fillId="5" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>
    <xf numFmtId="164" fontId="5" fillId="6" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>
    <xf numFmtId="0" fontId="0" fillId="7" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="left" vertical="center"/></xf>
    <xf numFmtId="165" fontId="0" fillId="0" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>
    <xf numFmtId="165" fontId="0" fillId="4" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>
    <xf numFmtId="0" fontId="0" fillId="7" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="left" vertical="center"/></xf>
    <xf numFmtId="164" fontId="0" fillId="7" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>
    <xf numFmtId="0" fontId="4" fillId="5" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="left" vertical="center"/></xf>
    <xf numFmtId="166" fontId="0" fillId="0" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyBorder="1" applyAlignment="1"><alignment horizontal="left" vertical="center"/></xf>
    <xf numFmtId="166" fontId="0" fillId="4" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="left" vertical="center"/></xf>
    <xf numFmtId="0" fontId="6" fillId="8" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="left" vertical="center"/></xf>
    <xf numFmtId="0" fontId="5" fillId="6" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="left" vertical="center"/></xf>
  </cellXfs>
  <cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>
</styleSheet>
EOF_STYLES

# SHEET 1: Lag Summary
my @sum_rows_xml;
my $gen_time = scalar(localtime());
push @sum_rows_xml, qq(<row r="1" ht="28" customHeight="1">)
    . cell_str(0, 1, "Oracle GoldenGate Heartbeat Lag Analysis Report", 1)
    . join("", map { cell_str($_, 1, "", 1) } (1..12)) . qq(</row>);

my $inv_rep_cnt = scalar(@all_reps_inv) > 0 ? scalar(@all_reps_inv) : scalar(keys %xls_by_rep);
my @meta = (
    ["Deployment", $deployment],
    ["Window Start (US/Eastern)", $start_ts || "N/A"],
    ["Window End (US/Eastern)", $end_ts || "N/A"],
    ["Pipeline / Replicat Filter", $rep_filter],
    ["Replicats Found in Window", $inv_rep_cnt],
    ["Lag Threshold (Seconds)", $threshold],
    ["Detected Lag Episodes", scalar(@episodes)],
    ["Total Exceeding Records", $total_rows],
    ["Report Generated", $gen_time],
);

my $sr = 3;
for my $m (@meta) {
    my $val_cell = ($m->[0] =~ /Threshold|Records|Episodes|Replicats Found/) ? cell_num(1, $sr, $m->[1], 11) : cell_str(1, $sr, $m->[1], 4);
    push @sum_rows_xml, qq(<row r="$sr" ht="20" customHeight="1">) . cell_str(0, $sr, $m->[0], 10) . $val_cell . qq(</row>);
    $sr++;
}

$sr++;
my @s1_rf_merges;

# Complete All-Replicats Overview Table (includes BOTH exceeding AND healthy replicats in date window!)
if (scalar(@all_reps_inv) > 0) {
    push @sum_rows_xml, qq(<row r="$sr" ht="22" customHeight="1">)
        . cell_str(0, $sr, "ALL REPLICATS IN DATE WINDOW (COMPLETE INVENTORY - EXCEEDING & HEALTHY)", 2)
        . join("", map { cell_str($_, $sr, "", 2) } (1..10)) . qq(</row>);
    push @s1_rf_merges, "A${sr}:K${sr}";
    $sr++;

    my @inv_hdrs = (
        "Replicat", "Status", "Total HB Rows", "Spikes > ${threshold}s",
        "Avg Total Lag (s)", "Max Total Lag (s)", "Max Lag (HH:MM:SS)",
        "Max Extract Lag (s)", "Max DataPump Lag (s)", "Max Replicat Lag (s)",
        "Peak Timestamp (US/Eastern)"
    );
    my $ih_xml = qq(<row r="$sr" ht="24" customHeight="1">);
    for my $i (0..$#inv_hdrs) { $ih_xml .= cell_str($i, $sr, $inv_hdrs[$i], 3); }
    $ih_xml .= qq(</row>);
    push @sum_rows_xml, $ih_xml;
    $sr++;

    my $inv_crit = ($threshold * 2 > $chart_threshold) ? $threshold * 2 : $chart_threshold;
    my $ii = 0;
    for my $ir (@all_reps_inv) {
        my $zebra  = ($ii % 2 == 1);
        my $st_txt = $zebra ? 5 : 4;
        my $st_num = $zebra ? 7 : 6;
        my $st_int = $zebra ? 12 : 11;
        my $exc    = $ir->{exc_rows};
        my $st_sts = ($exc > 0) ? (($ir->{max_tot} >= $inv_crit) ? 19 : 15) : 18;
        my $st_lbl = ($exc > 0) ? "EXCEEDED (>${threshold}s)" : "HEALTHY (<=${threshold}s)";
        my $st_max = ($ir->{max_tot} >= $inv_crit) ? 9 : (($ir->{max_tot} > $threshold) ? 8 : $st_num);

        my $rxml = qq(<row r="$sr" ht="19" customHeight="1">);
        $rxml .= cell_str(0, $sr, $ir->{rep}, $st_txt);
        $rxml .= cell_str(1, $sr, $st_lbl, $st_sts);
        $rxml .= cell_num(2, $sr, sprintf("%.0f", $ir->{tot_hb}), $st_int);
        $rxml .= cell_num(3, $sr, sprintf("%.0f", $exc), $st_int);
        $rxml .= cell_num(4, $sr, sprintf("%.2f", $ir->{avg_tot}), $st_num);
        $rxml .= cell_num(5, $sr, sprintf("%.2f", $ir->{max_tot}), $st_max);
        $rxml .= cell_str(6, $sr, fmt_hms($ir->{max_tot}), $st_txt);
        $rxml .= cell_num(7, $sr, sprintf("%.2f", $ir->{max_ext}), $st_num);
        $rxml .= cell_num(8, $sr, sprintf("%.2f", $ir->{max_dp}),  $st_num);
        $rxml .= cell_num(9, $sr, sprintf("%.2f", $ir->{max_rep}), $st_num);
        $rxml .= cell_str(10, $sr, $ir->{peak_ts}, $st_txt);
        $rxml .= qq(</row>);
        push @sum_rows_xml, $rxml;
        $sr++;
        $ii++;
    }
    $sr++;
}
push @sum_rows_xml, qq(<row r="$sr" ht="22" customHeight="1">)
    . cell_str(0, $sr, "RED FLAG - LAG ROOT CAUSE VERDICT (ABEND / OUTAGE vs. BIG TRANSACTION vs. EXTRACT)", 2)
    . join("", map { cell_str($_, $sr, "", 2) } (1..12)) . qq(</row>);
push @s1_rf_merges, "A${sr}:M${sr}";
$sr++;

my @rf_headers = ("Event", "Classification Verdict", "Responsible Component", "ABEND / Processing Window (EST)", "Peak Lag", "Root Cause Explanation");
my $rf_h = qq(<row r="$sr" ht="22" customHeight="1">)
    . cell_str(0, $sr, $rf_headers[0], 3)
    . cell_str(1, $sr, $rf_headers[1], 3)
    . cell_str(2, $sr, $rf_headers[2], 3)
    . cell_str(3, $sr, $rf_headers[3], 3)
    . cell_str(4, $sr, $rf_headers[4], 3)
    . cell_str(5, $sr, $rf_headers[5], 3)
    . join("", map { cell_str($_, $sr, "", 3) } (6..12)) . qq(</row>);
push @sum_rows_xml, $rf_h;
push @s1_rf_merges, "F${sr}:M${sr}";
$sr++;

for my $ep (@episodes) {
    my $elbl = "L$ep->{ep_num}";
    my $ewin = $ep->{has_abend}
        ? ("ABEND " . epoch_to_disp_ts($ep->{ab_start_ep}) . "->" . epoch_to_disp_ts($ep->{ab_end_ep}) . " | Proc->" . epoch_to_disp_ts($ep->{plot_end_ep}))
        : (compact_ts($ep->{start_ts}) . " -> " . compact_ts($ep->{end_ts}));
    my $epk  = fmt_hms_words($ep->{peak_lag}) . " (" . fmt_commas($ep->{peak_lag}) . "s)";
    my ($vtag, $vst, $vexp);
    if ($ep->{cause_stage} eq "REPLICAT_ABEND") {
        $vtag = "RED FLAG: REPLICAT ABEND / OUTAGE";
        $vst  = 9;
        $vexp = $ep->{abend_note};
    } elsif ($ep->{cause_stage} eq "REPLICAT_ABEND_SUSPECT") {
        $vtag = "RED FLAG: PROBABLE ABEND / OUTAGE";
        $vst  = 8;
        $vexp = $ep->{abend_note};
    } elsif ($ep->{cause_stage} eq "EXTRACT") {
        $vtag = "RED FLAG: SOURCE EXTRACT LAG";
        $vst  = 15;
        $vexp = "Originated on Source Extract $ep->{cause_name} ($ep->{cause_pct}% of Total Lag). Target Replicat NOT responsible.";
    } elsif ($ep->{cause_stage} eq "DATAPUMP") {
        $vtag = "RED FLAG: DATAPUMP / ROUTING LAG";
        $vst  = 15;
        $vexp = "Originated on DataPump $ep->{cause_name} ($ep->{cause_pct}% of Total Lag). Target Replicat NOT responsible.";
    } else {
        $vtag = "RED FLAG: BIG TRANSACTION / HEAVY DML";
        $vst  = 9;
        $vexp = "Active DML/big transaction on Replicat $ep->{cause_name} ($ep->{cause_pct}% of Total Lag; no ABEND/restart found). Check Target AWR Top-3 SQL below.";
    }
    my $rxml = qq(<row r="$sr" ht="21" customHeight="1">)
        . cell_str(0, $sr, $elbl, 10)
        . cell_str(1, $sr, $vtag, $vst)
        . cell_str(2, $sr, $ep->{cause_label}, 4)
        . cell_str(3, $sr, $ewin, 4)
        . cell_str(4, $sr, $epk, 4)
        . cell_str(5, $sr, $vexp, $vst)
        . join("", map { cell_str($_, $sr, "", $vst) } (6..12)) . qq(</row>);
    push @sum_rows_xml, $rxml;
    push @s1_rf_merges, "F${sr}:M${sr}";
    $sr++;
}

# Dedicated ABEND / Outage Downtime Table on Tab 1 (Lag Summary) whenever any ABEND/outage is detected
my @ab_summary_rows;
for my $ep (@episodes) {
    next unless $ep->{has_abend};
    push @ab_summary_rows, [
        "L$ep->{ep_num}",
        $ep->{cause_name},
        ($ep->{ab_confirmed} ? "CONFIRMED ABEND / RESTART" : "INFERRED ABEND / OUTAGE"),
        epoch_to_full_ts($ep->{ab_start_ep}),
        epoch_to_full_ts($ep->{ab_end_ep}),
        fmt_hms($ep->{ab_dur_sec}) . " (NOT LAG)",
        epoch_to_full_ts($ep->{plot_start_ep}) . " -> " . epoch_to_full_ts($ep->{plot_end_ep}),
        ($ep->{ab_err_code} || "ABEND") . ($ep->{ab_err_msg} ? ": $ep->{ab_err_msg}" : ""),
    ];
}
if (@ab_summary_rows) {
    $sr++;
    push @sum_rows_xml, qq(<row r="$sr" ht="22" customHeight="1">)
        . cell_str(0, $sr, "REPLICAT ABEND / OUTAGE DOWNTIME SUMMARY (NOT LAG - PROCESSING LAG STARTS AFTER RESTART)", 2)
        . join("", map { cell_str($_, $sr, "", 2) } (1..12)) . qq(</row>);
    push @s1_rf_merges, "A${sr}:M${sr}";
    $sr++;

    my @ab_hdrs = ("Event", "Replicat", "Detection Status", "ABEND Start (EST)", "ABEND End / Started (EST)", "Downtime (NOT LAG)", "Post-Restart Processing Window (EST)", "Error / Diagnostic Detail");
    my $ab_hrow = qq(<row r="$sr" ht="24" customHeight="1">)
        . cell_str(0, $sr, $ab_hdrs[0], 3)
        . cell_str(1, $sr, $ab_hdrs[1], 3)
        . cell_str(2, $sr, $ab_hdrs[2], 3)
        . cell_str(3, $sr, $ab_hdrs[3], 3)
        . cell_str(4, $sr, $ab_hdrs[4], 3)
        . cell_str(5, $sr, $ab_hdrs[5], 3)
        . cell_str(6, $sr, $ab_hdrs[6], 3)
        . cell_str(7, $sr, $ab_hdrs[7], 3)
        . join("", map { cell_str($_, $sr, "", 3) } (8..12)) . qq(</row>);
    push @sum_rows_xml, $ab_hrow;
    push @s1_rf_merges, "H${sr}:M${sr}";
    $sr++;

    for my $ar (@ab_summary_rows) {
        my $st_ab = ($ar->[2] =~ /^CONFIRMED/) ? 9 : 8;
        my $rxml = qq(<row r="$sr" ht="21" customHeight="1">)
            . cell_str(0, $sr, $ar->[0], 10)
            . cell_str(1, $sr, $ar->[1], $st_ab)
            . cell_str(2, $sr, $ar->[2], $st_ab)
            . cell_str(3, $sr, $ar->[3], $st_ab)
            . cell_str(4, $sr, $ar->[4], $st_ab)
            . cell_str(5, $sr, $ar->[5], $st_ab)
            . cell_str(6, $sr, $ar->[6], 4)
            . cell_str(7, $sr, $ar->[7], 4)
            . join("", map { cell_str($_, $sr, "", 4) } (8..12)) . qq(</row>);
        push @sum_rows_xml, $rxml;
        push @s1_rf_merges, "H${sr}:M${sr}";
        $sr++;
    }
}

$sr++;
my $s1_sec_row = $sr;
push @sum_rows_xml, qq(<row r="$sr" ht="22" customHeight="1">)
    . cell_str(0, $sr, "Lag Summary by Responsible Component (Major Contributor to Total Lag)", 2)
    . join("", map { cell_str($_, $sr, "", 2) } (1..10)) . qq(</row>);
$sr++;

my @sum_headers = (
    "Responsible Component", "Stage", "Spike Count", "Min Total Lag (s)", "Avg Total Lag (s)",
    "Max Total Lag (s)", "Max Lag (HH:MM:SS)", "Max Extract Lag (s)", "Max DataPump Lag (s)",
    "Max Replicat Lag (s)", "Peak Timestamp (US/Eastern)"
);
my $sh_row = qq(<row r="$sr" ht="24" customHeight="1">);
for my $i (0..$#sum_headers) {
    $sh_row .= cell_str($i, $sr, $sum_headers[$i], 3);
}
$sh_row .= qq(</row>);
push @sum_rows_xml, $sh_row;
$sr++;

my $crit_thresh = ($threshold * 2 > $chart_threshold) ? $threshold * 2 : $chart_threshold;
my $idx = 0;
for my $clbl (sort { $comp_stats{$b}{max_tot} <=> $comp_stats{$a}{max_tot} } keys %comp_stats) {
    my $s = $comp_stats{$clbl};
    my $avg = $s->{count} ? sprintf("%.2f", $s->{sum_tot} / $s->{count}) : 0;
    my $zebra = ($idx % 2 == 1);
    my $st_txt = $zebra ? 5 : 4;
    my $st_num = $zebra ? 7 : 6;
    my $st_int = $zebra ? 12 : 11;
    my $st_max = ($s->{max_tot} >= $crit_thresh) ? 9 : (($s->{max_tot} > $threshold) ? 8 : $st_num);
    my $st_lbl = ($s->{stage} eq "EXTRACT" || $s->{stage} eq "DATAPUMP") ? 15 : $st_txt;

    my $rxml = qq(<row r="$sr" ht="19" customHeight="1">);
    $rxml .= cell_str(0, $sr, $clbl, $st_lbl);
    $rxml .= cell_str(1, $sr, $s->{stage}, $st_lbl);
    $rxml .= cell_num(2, $sr, $s->{count}, $st_int);
    $rxml .= cell_num(3, $sr, sprintf("%.2f", $s->{min_tot}), $st_num);
    $rxml .= cell_num(4, $sr, $avg, $st_num);
    $rxml .= cell_num(5, $sr, sprintf("%.2f", $s->{max_tot}), $st_max);
    $rxml .= cell_str(6, $sr, fmt_hms($s->{max_tot}), $st_txt);
    $rxml .= cell_num(7, $sr, sprintf("%.2f", $s->{max_ext}), $st_num);
    $rxml .= cell_num(8, $sr, sprintf("%.2f", $s->{max_dp}),  $st_num);
    $rxml .= cell_num(9, $sr, sprintf("%.2f", $s->{max_rep}), $st_num);
    $rxml .= cell_str(10, $sr, $s->{peak_ts}, $st_txt);
    $rxml .= qq(</row>);
    push @sum_rows_xml, $rxml;
    $sr++;
    $idx++;
}

$sr++;
my $s1_awr_sec_row = $sr;
push @sum_rows_xml, qq(<row r="$sr" ht="22" customHeight="1">)
    . cell_str(0, $sr, "Per-Lag-Event Root Cause & Top 3 Lag-Causing SQL (ASH-First / AWR Fallback - DELETE & UPDATE Only)", 2)
    . join("", map { cell_str($_, $sr, "", 2) } (1..14)) . qq(</row>);
$sr++;

my @awr_headers = (
    "Lag Event", "Responsible Component", "Event Window (EST)", "Rank", "SQL_ID", "Operation",
    "Table Involved", "Mapped Replicat(s)", "Match Source", "Elapsed Time (s)", "Elapsed (HH:MM:SS)",
    "Executions", "Avg ms / Exec", "Rows Processed", "SQL Text Snippet"
);
my $ah_row = qq(<row r="$sr" ht="24" customHeight="1">);
for my $i (0..$#awr_headers) {
    $ah_row .= cell_str($i, $sr, $awr_headers[$i], 3);
}
$ah_row .= qq(</row>);
push @sum_rows_xml, $ah_row;
$sr++;

my @s1_merges = (
    "A1:M1",
    @s1_rf_merges,
    "A${s1_sec_row}:K${s1_sec_row}",
    "A${s1_awr_sec_row}:O${s1_awr_sec_row}",
);

if ($awr_note ne "") {
    push @sum_rows_xml, qq(<row r="$sr" ht="20" customHeight="1">)
        . cell_str(0, $sr, $awr_note, 4)
        . join("", map { cell_str($_, $sr, "", 4) } (1..14)) . qq(</row>);
    push @s1_merges, "A${sr}:O${sr}";
    $sr++;
} elsif (scalar(@episodes) > 0) {
    my $ai = 0;
    for my $ep (@episodes) {
        my $ep_lbl   = "L$ep->{ep_num}";
        my $ep_cause = "$ep->{cause_label} ($ep->{cause_pct}%)";
        my $ep_win   = compact_ts($ep->{start_ts}) . " -> " . compact_ts($ep->{end_ts});
        my $ep_list  = $awr_by_ep{$ep_lbl};
        my $st_cause = ($ep->{cause_stage} ne "REPLICAT") ? 15 : 10;

        if ($ep->{cause_stage} eq "EXTRACT" || $ep->{cause_stage} eq "DATAPUMP" || $ep->{cause_stage} eq "REPLICAT_ABEND") {
            my $note = exists($awr_ep_note{$ep_lbl}) ? $awr_ep_note{$ep_lbl}
                : ($ep->{cause_stage} eq "REPLICAT_ABEND"
                    ? $ep->{abend_note}
                    : ($ep->{cause_stage} eq "EXTRACT"
                        ? "Caused by Source Extract ($ep->{cause_name}) - $ep->{cause_pct}% of Total Lag (Max Extract: " . fmt_commas($ep->{max_ext_lag}) . "s vs Max Replicat: " . fmt_commas($ep->{max_rep_lag}) . "s). Target Replicat was NOT responsible; check Source DB AWR / Extract report."
                        : "Caused by Data Pump / Routing ($ep->{cause_name}) - $ep->{cause_pct}% of Total Lag. Target Replicat was NOT responsible; check Distribution Service / network."));
            my $rxml = qq(<row r="$sr" ht="21" customHeight="1">);
            $rxml .= cell_str(0, $sr, $ep_lbl, 10);
            $rxml .= cell_str(1, $sr, $ep_cause, 15);
            $rxml .= cell_str(2, $sr, $ep_win, 4);
            $rxml .= cell_str(3, $sr, $note, 15);
            $rxml .= join("", map { cell_str($_, $sr, "", 15) } (4..14)) . qq(</row>);
            push @sum_rows_xml, $rxml;
            push @s1_merges, "D${sr}:O${sr}";
            $sr++;
            $ai++;
        } elsif (defined($ep_list) && scalar(@$ep_list) > 0) {
            for my $a (@$ep_list) {
                my $zebra  = ($ai % 2 == 1);
                my $st_txt = $zebra ? 5 : 4;
                my $st_num = $zebra ? 7 : 6;
                my $st_int = $zebra ? 12 : 11;
                my $el_s   = ($a->[5] =~ /^-?[0-9]+(\.[0-9]+)?$/) ? $a->[5] + 0 : 0;
                my $st_el  = ($el_s >= $chart_threshold) ? 9 : (($el_s >= $threshold) ? 8 : $st_num);
                my $m_src  = defined($a->[11]) && $a->[11] ne "" ? $a->[11] : "AWR";
                my $m_rep  = defined($a->[12]) && $a->[12] ne "" ? $a->[12] : "N/A";
                my $st_mr  = ($m_rep =~ /UNMAPPED/i) ? 15 : $st_txt;

                my $rxml = qq(<row r="$sr" ht="20" customHeight="1">);
                $rxml .= cell_str(0, $sr, $ep_lbl, 10);
                $rxml .= cell_str(1, $sr, $ep_cause, $st_cause);
                $rxml .= cell_str(2, $sr, $ep_win, $st_txt);
                $rxml .= cell_num(3, $sr, $a->[1], $st_int);
                $rxml .= cell_str(4, $sr, $a->[2], $st_txt);
                $rxml .= cell_str(5, $sr, $a->[3], $st_txt);
                $rxml .= cell_str(6, $sr, $a->[4], $st_txt);
                $rxml .= cell_str(7, $sr, $m_rep, $st_mr);
                $rxml .= cell_str(8, $sr, $m_src, $st_txt);
                $rxml .= cell_num(9, $sr, sprintf("%.2f", $el_s), $st_el);
                $rxml .= cell_str(10, $sr, fmt_hms($el_s), $st_txt);
                $rxml .= cell_num(11, $sr, $a->[6], $st_int);
                $rxml .= cell_num(12, $sr, $a->[7], $st_num);
                $rxml .= cell_num(13, $sr, $a->[8], $st_int);
                $rxml .= cell_str(14, $sr, $a->[10], $st_txt);
                $rxml .= qq(</row>);
                push @sum_rows_xml, $rxml;
                $sr++;
                $ai++;
            }
        } else {
            my $rxml = qq(<row r="$sr" ht="19" customHeight="1">);
            $rxml .= cell_str(0, $sr, $ep_lbl, 10);
            $rxml .= cell_str(1, $sr, $ep_cause, $st_cause);
            $rxml .= cell_str(2, $sr, $ep_win, 4);
            $rxml .= cell_str(3, $sr, "No DELETE/UPDATE SQL found in Target ASH or AWR for $ep_lbl window.", 4);
            $rxml .= join("", map { cell_str($_, $sr, "", 4) } (4..14)) . qq(</row>);
            push @sum_rows_xml, $rxml;
            push @s1_merges, "D${sr}:O${sr}";
            $sr++;
            $ai++;
        }
    }
} else {
    push @sum_rows_xml, qq(<row r="$sr" ht="20" customHeight="1">)
        . cell_str(0, $sr, "No lag episodes detected for ASH/AWR analysis.", 4)
        . join("", map { cell_str($_, $sr, "", 4) } (1..14)) . qq(</row>);
    push @s1_merges, "A${sr}:O${sr}";
    $sr++;
}

my $s1_merge_xml = qq(<mergeCells count=") . scalar(@s1_merges) . qq(">\n)
    . join("\n", map { qq(    <mergeCell ref="$_"/>) } @s1_merges)
    . qq(\n  </mergeCells>);

my $sheet1_xml = qq(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <sheetViews><sheetView tabSelected="1" workbookViewId="0"/></sheetViews>
  <cols>
    <col min="1" max="1" width="26" customWidth="1"/>
    <col min="2" max="2" width="32" customWidth="1"/>
    <col min="3" max="3" width="32" customWidth="1"/>
    <col min="4" max="4" width="36" customWidth="1"/>
    <col min="5" max="5" width="22" customWidth="1"/>
    <col min="6" max="6" width="16" customWidth="1"/>
    <col min="7" max="7" width="32" customWidth="1"/>
    <col min="8" max="8" width="18" customWidth="1"/>
    <col min="9" max="9" width="20" customWidth="1"/>
    <col min="10" max="10" width="20" customWidth="1"/>
    <col min="11" max="11" width="20" customWidth="1"/>
    <col min="12" max="12" width="16" customWidth="1"/>
    <col min="13" max="13" width="16" customWidth="1"/>
    <col min="14" max="14" width="18" customWidth="1"/>
    <col min="15" max="15" width="60" customWidth="1"/>
  </cols>
  <sheetData>) . join("\n", @sum_rows_xml) . qq(</sheetData>
  $s1_merge_xml
</worksheet>);

# SHEET 2: Lag Details
my @det_headers = (
    "Source_HB_Ts (US/Eastern)", "Extract", "Extract_Lag (s)",
    "Data_Pump", "Data_Pump_Read_Lag (s)", "Replicat",
    "Replicat_Read_Lag (s)", "Replicat_Apply_Lag (s)",
    "Total_Lag (s)", "System_Lag (s)", "Replicat Lag (s)", "Major Lag Contributor"
);
my @det_rows_xml;
my $dh = qq(<row r="1" ht="24" customHeight="1">);
for my $i (0..$#det_headers) {
    $dh .= cell_str($i, 1, $det_headers[$i], 3);
}
$dh .= qq(</row>);
push @det_rows_xml, $dh;

my $dr = 2;
for my $r (@rows) {
    my $zebra  = (($dr % 2) == 1);
    my $st_txt = $zebra ? 5 : 4;
    my $st_num = $zebra ? 7 : 6;
    my $tot_v  = pos_num($r->[8]);
    my $st_tot = ($tot_v >= $crit_thresh) ? 9 : (($tot_v > $threshold) ? 8 : $st_num);
    my $clbl   = defined($r->[10]) ? $r->[10] : "";
    my $st_cls = ($clbl =~ /^(Extract|DataPump):/) ? 15 : $st_txt;

    my $rxml = qq(<row r="$dr" ht="18" customHeight="1">);
    $rxml .= cell_str(0, $dr, $r->[0], $st_txt);
    $rxml .= cell_str(1, $dr, $r->[1], $st_txt);
    $rxml .= cell_num(2, $dr, $r->[2], $st_num);
    $rxml .= cell_str(3, $dr, $r->[3], $st_txt);
    $rxml .= cell_num(4, $dr, $r->[4], $st_num);
    $rxml .= cell_str(5, $dr, $r->[5], $st_txt);
    $rxml .= cell_num(6, $dr, $r->[6], $st_num);
    $rxml .= cell_num(7, $dr, $r->[7], $st_num);
    my $non_ext_v = pos_num($r->[4]) + pos_num($r->[6]) + pos_num($r->[7]);
    my $st_nex    = ($non_ext_v >= $crit_thresh) ? 9 : (($non_ext_v > $threshold) ? 8 : $st_num);
    $rxml .= cell_num(8, $dr, $r->[8], $st_tot);
    $rxml .= cell_num(9, $dr, $r->[9], $st_num);
    $rxml .= cell_num(10, $dr, sprintf("%.2f", $non_ext_v), $st_nex);
    $rxml .= cell_str(11, $dr, $clbl, $st_cls);
    $rxml .= qq(</row>);
    push @det_rows_xml, $rxml;
    $dr++;
}

my $last_data_row = $dr - 1;
if ($total_rows > 0) {
    my $avg_row = $dr;
    my $max_row = $dr + 1;
    my $ar = qq(<row r="$avg_row" ht="20" customHeight="1">)
           . cell_str(0, $avg_row, "AVERAGE", 13) . cell_str(1, $avg_row, "", 13)
           . cell_formula(2, $avg_row, "AVERAGE(C2:C$last_data_row)", 14) . cell_str(3, $avg_row, "", 13)
           . cell_formula(4, $avg_row, "AVERAGE(E2:E$last_data_row)", 14) . cell_str(5, $avg_row, "", 13)
           . cell_formula(6, $avg_row, "AVERAGE(G2:G$last_data_row)", 14)
           . cell_formula(7, $avg_row, "AVERAGE(H2:H$last_data_row)", 14)
           . cell_formula(8, $avg_row, "AVERAGE(I2:I$last_data_row)", 14)
           . cell_formula(9, $avg_row, "AVERAGE(J2:J$last_data_row)", 14)
           . cell_formula(10, $avg_row, "AVERAGE(K2:K$last_data_row)", 14)
           . cell_str(11, $avg_row, "", 13) . qq(</row>);
    my $mr = qq(<row r="$max_row" ht="20" customHeight="1">)
           . cell_str(0, $max_row, "MAXIMUM", 13) . cell_str(1, $max_row, "", 13)
           . cell_formula(2, $max_row, "MAX(C2:C$last_data_row)", 14) . cell_str(3, $max_row, "", 13)
           . cell_formula(4, $max_row, "MAX(E2:E$last_data_row)", 14) . cell_str(5, $max_row, "", 13)
           . cell_formula(6, $max_row, "MAX(G2:G$last_data_row)", 14)
           . cell_formula(7, $max_row, "MAX(H2:H$last_data_row)", 14)
           . cell_formula(8, $max_row, "MAX(I2:I$last_data_row)", 14)
           . cell_formula(9, $max_row, "MAX(J2:J$last_data_row)", 14)
           . cell_formula(10, $max_row, "MAX(K2:K$last_data_row)", 14)
           . cell_str(11, $max_row, "", 13) . qq(</row>);
    push @det_rows_xml, $ar, $mr;
}

my $af_ref = ($last_data_row >= 1) ? "A1:L$last_data_row" : "A1:L1";
my $sheet2_xml = qq(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <sheetViews>
    <sheetView workbookViewId="0">
      <pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/>
    </sheetView>
  </sheetViews>
  <cols>
    <col min="1" max="1" width="28" customWidth="1"/>
    <col min="2" max="2" width="16" customWidth="1"/>
    <col min="3" max="3" width="16" customWidth="1"/>
    <col min="4" max="4" width="22" customWidth="1"/>
    <col min="5" max="5" width="22" customWidth="1"/>
    <col min="6" max="6" width="16" customWidth="1"/>
    <col min="7" max="7" width="20" customWidth="1"/>
    <col min="8" max="8" width="20" customWidth="1"/>
    <col min="9" max="9" width="18" customWidth="1"/>
    <col min="10" max="10" width="18" customWidth="1"/>
    <col min="11" max="11" width="22" customWidth="1"/>
    <col min="12" max="12" width="24" customWidth="1"/>
  </cols>
  <sheetData>) . join("\n", @det_rows_xml) . qq(</sheetData>
  <autoFilter ref="$af_ref"/>
</worksheet>);

# ==============================================================================
# PER-REPLICAT CHARTS BUILDER (DETAILED vs. SIMPLE MODE)
#   - Computes per-Replicat lag strictly from Data_Pump_Read_Lag + Replicat_Read_Lag
#     + Replicat_Apply_Lag (Extract_Lag is silently omitted from all graph plots)
#   - DETAILED mode: [Lag Summary] + [Lag Details] + 1 tab per Replicat ("Chart - <REP>")
#                    with episode summary table and time-series source table
#   - SIMPLE mode  : 1 single visible tab ("Lag Graphs") with all Replicat graphs
#                    stacked vertically and NO tabular data visible
# ==============================================================================
sub mk_x_cache {
    my ($pts_ref) = @_;
    my $cnt = scalar(@$pts_ref);
    return qq(<c:numCache><c:formatCode>dd-mmm hh:mm</c:formatCode><c:ptCount val="$cnt"/>) . join("", @$pts_ref) . qq(</c:numCache>);
}
sub mk_y_cache {
    my ($pts_ref, $fmt) = @_;
    $fmt ||= "#,##0.00";
    my $cnt = scalar(@$pts_ref);
    return qq(<c:numCache><c:formatCode>$fmt</c:formatCode><c:ptCount val="$cnt"/>) . join("", @$pts_ref) . qq(</c:numCache>);
}

my %used_tab_names = ( "LAG SUMMARY" => 1, "LAG DETAILS" => 1, "LAG GRAPHS" => 1, "_CHARTDATA" => 1 );
sub make_unique_tab_name {
    my ($raw_rep) = @_;
    my $clean = defined($raw_rep) ? $raw_rep : "REPLICAT";
    $clean =~ s/[:\\\/\?\*\[\]']/_/g;
    $clean =~ s/^\s+|\s+$//g;
    $clean = "REPLICAT" if $clean eq "";
    my $base = "Chart - $clean";
    $base = substr($base, 0, 31) if length($base) > 31;
    my $cand = $base;
    my $n = 2;
    while ($used_tab_names{uc($cand)}) {
        my $sfx = "_$n";
        $cand = substr($base, 0, 31 - length($sfx)) . $sfx;
        $n++;
    }
    $used_tab_names{uc($cand)} = 1;
    return $cand;
}

# Build episodes for ONE Replicat using its own pipeline lag (dp_lag + read_lag + app_lag)
sub build_rep_ep {
    my ($recs_ref) = @_;
    my @rs = sort { $a->{ep_sec} <=> $b->{ep_sec} } @$recs_ref;
    my $first = $rs[0];
    my $ep = {
        ep_num      => 0,
        count       => 0,
        recs        => \@rs,
        start_ep    => $first->{ep_sec},
        start_ts    => $first->{ts},
        start_lag   => $first->{plot_lag},
        end_ep      => $first->{ep_sec},
        end_ts      => $first->{ts},
        end_lag     => $first->{plot_lag},
        peak_ep     => $first->{ep_sec},
        peak_ts     => $first->{ts},
        peak_lag    => $first->{plot_lag},
        max_dp_lag  => 0,
        max_rd_lag  => 0,
        max_ap_lag  => 0,
        max_rep_lag => 0,
        sum_dp_lag  => 0,
        sum_rep_lag => 0,
        dp_name     => $first->{dp_name},
        rep_name    => $first->{rep_name},
    };
    for my $r (@rs) {
        $ep->{count}++;
        $ep->{end_ep}  = $r->{ep_sec};
        $ep->{end_ts}  = $r->{ts};
        $ep->{end_lag} = $r->{plot_lag};
        $ep->{sum_dp_lag}  += $r->{dp_lag};
        $ep->{sum_rep_lag} += $r->{rep_lag};
        $ep->{max_dp_lag}  = $r->{dp_lag}   if $r->{dp_lag}   > $ep->{max_dp_lag};
        $ep->{max_rd_lag}  = $r->{read_lag} if $r->{read_lag} > $ep->{max_rd_lag};
        $ep->{max_ap_lag}  = $r->{app_lag}  if $r->{app_lag}  > $ep->{max_ap_lag};
        $ep->{max_rep_lag} = $r->{rep_lag}  if $r->{rep_lag}  > $ep->{max_rep_lag};
        if ($r->{plot_lag} > $ep->{peak_lag}) {
            $ep->{peak_ep}  = $r->{ep_sec};
            $ep->{peak_ts}  = $r->{ts};
            $ep->{peak_lag} = $r->{plot_lag};
        }
    }
    return $ep;
}

# Build chart XML for one Replicat given prepared series caches & cell references
sub build_rep_chart_xml {
    my (%arg) = @_;
    my $rk          = $arg{rep_name};
    my $c_idx       = $arg{chart_idx};
    my $sh_ref_pfx  = $arg{sh_ref_pfx};
    my $tbl_hdr_row = $arg{tbl_hdr_row};
    my $tbl_st_row  = $arg{tbl_start_row};
    my $tbl_en_row  = $arg{tbl_end_row};
    my $num_pts     = $arg{num_pts};
    my $y_axis_max  = $arg{y_axis_max};
    my $has_shapes  = $arg{has_shapes};
    my $plot_vis    = $arg{plot_vis_only};
    my $cx_pts      = $arg{cx_pts};
    my $cy_lag      = $arg{cy_lag};
    my $cy_thr      = $arg{cy_thr};
    my $m_start     = $arg{m_start};
    my $m_peak      = $arg{m_peak};
    my $m_end       = $arg{m_end};
    my $cx_st       = $arg{cx_st};
    my $cy_st       = $arg{cy_st};
    my $cx_pk       = $arg{cx_pk};
    my $cy_pk       = $arg{cy_pk};
    my $cx_en       = $arg{cx_en};
    my $cy_en       = $arg{cy_en};

    my $thr_lbl = "Threshold (" . fmt_commas($chart_threshold) . "s)";
    my $ser0_marker_xml = ($num_pts <= 60)
        ? qq(<c:marker><c:symbol val="circle"/><c:size val="4"/><c:spPr><a:solidFill><a:srgbClr val="1D4ED8"/></a:solidFill><a:ln w="9525"><a:solidFill><a:srgbClr val="FFFFFF"/></a:solidFill></a:ln></c:spPr></c:marker>)
        : qq(<c:marker><c:symbol val="none"/></c:marker>);

    my $esc_t1 = xml_esc("Replicat $rk Lag Timeline - Deployment: $deployment");
    my $esc_t2 = xml_esc("Blue Line = Replicat Lag (s)  |  Red Dashed = $thr_lbl");

    my $main_x_ref = "${sh_ref_pfx}\$A\$${tbl_st_row}:\$A\$${tbl_en_row}";
    my $main_x_c   = mk_x_cache($cx_pts);

    my @series_xml;
    my $sidx = 0;

    # Series 0: Replicat Lag (Blue Solid Line)
    push @series_xml, qq(        <c:ser>
          <c:idx val="$sidx"/><c:order val="$sidx"/>
          <c:tx><c:strRef><c:f>${sh_ref_pfx}\$B\$${tbl_hdr_row}</c:f><c:strCache><c:ptCount val="1"/><c:pt idx="0"><c:v>Replicat Lag (s)</c:v></c:pt></c:strCache></c:strRef></c:tx>
          <c:spPr><a:ln w="22225"><a:solidFill><a:srgbClr val="1D4ED8"/></a:solidFill></a:ln></c:spPr>
          $ser0_marker_xml
          <c:xVal><c:numRef><c:f>$main_x_ref</c:f>$main_x_c</c:numRef></c:xVal>
          <c:yVal><c:numRef><c:f>${sh_ref_pfx}\$B\$${tbl_st_row}:\$B\$${tbl_en_row}</c:f>) . mk_y_cache($cy_lag) . qq(</c:numRef></c:yVal>
          <c:smooth val="0"/>
        </c:ser>);
    $sidx++;

    # Series 1: Threshold (Red Dashed Line)
    my $ethr = xml_esc($thr_lbl);
    push @series_xml, qq(        <c:ser>
          <c:idx val="$sidx"/><c:order val="$sidx"/>
          <c:tx><c:strRef><c:f>${sh_ref_pfx}\$C\$${tbl_hdr_row}</c:f><c:strCache><c:ptCount val="1"/><c:pt idx="0"><c:v>$ethr</c:v></c:pt></c:strCache></c:strRef></c:tx>
          <c:spPr><a:ln w="19050"><a:solidFill><a:srgbClr val="DC2626"/></a:solidFill><a:prstDash val="dash"/></a:ln></c:spPr>
          <c:marker><c:symbol val="none"/></c:marker>
          <c:xVal><c:numRef><c:f>$main_x_ref</c:f>$main_x_c</c:numRef></c:xVal>
          <c:yVal><c:numRef><c:f>${sh_ref_pfx}\$C\$${tbl_st_row}:\$C\$${tbl_en_row}</c:f>) . mk_y_cache($cy_thr, "#,##0") . qq(</c:numRef></c:yVal>
          <c:smooth val="0"/>
        </c:ser>);
    $sidx++;

    my @marker_defs = (
        [$m_start, "G", "H", "Start Lag",     "circle",  9,  "059669", $cx_st, $cy_st],
        [$m_peak,  "I", "J", "Peak Lag",      "diamond", 10, "DC2626", $cx_pk, $cy_pk],
        [$m_end,   "K", "L", "End / Cleared", "square",  9,  "7C3AED", $cx_en, $cy_en],
    );
    for my $md (@marker_defs) {
        my ($arr, $cx_col, $cy_col, $lbl, $sym, $sz, $clr, $cx_ref, $cy_ref) = @$md;
        next unless scalar(@$arr) > 0;
        my $er   = $tbl_st_row + scalar(@$arr) - 1;
        my $elbl = xml_esc($lbl);
        push @series_xml, qq(        <c:ser>
          <c:idx val="$sidx"/><c:order val="$sidx"/>
          <c:tx><c:strRef><c:f>${sh_ref_pfx}\$${cy_col}\$${tbl_hdr_row}</c:f><c:strCache><c:ptCount val="1"/><c:pt idx="0"><c:v>$elbl</c:v></c:pt></c:strCache></c:strRef></c:tx>
          <c:spPr><a:ln><a:noFill/></a:ln></c:spPr>
          <c:marker><c:symbol val="$sym"/><c:size val="$sz"/><c:spPr><a:solidFill><a:srgbClr val="$clr"/></a:solidFill><a:ln w="12700"><a:solidFill><a:srgbClr val="FFFFFF"/></a:solidFill></a:ln></c:spPr></c:marker>
          <c:xVal><c:numRef><c:f>${sh_ref_pfx}\$${cx_col}\$${tbl_st_row}:\$${cx_col}\$${er}</c:f>) . mk_x_cache($cx_ref) . qq(</c:numRef></c:xVal>
          <c:yVal><c:numRef><c:f>${sh_ref_pfx}\$${cy_col}\$${tbl_st_row}:\$${cy_col}\$${er}</c:f>) . mk_y_cache($cy_ref) . qq(</c:numRef></c:yVal>
          <c:smooth val="0"/>
        </c:ser>);
        $sidx++;
    }

    my $all_series_xml  = join("\n", @series_xml);
    my $user_shapes_tag = $has_shapes ? qq(  <c:userShapes r:id="rId1"/>\n) : "";
    my $ax_x_id = 50010000 + ($c_idx * 10) + 1;
    my $ax_y_id = 50010000 + ($c_idx * 10) + 2;

    return qq(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<c:chartSpace xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <c:lang val="en-US"/>
  <c:roundedCorners val="0"/>
  <c:chart>
    <c:title>
      <c:tx>
        <c:rich>
          <a:bodyPr/>
          <a:lstStyle/>
          <a:p>
            <a:pPr><a:defRPr sz="1300" b="1" baseline="0"><a:solidFill><a:srgbClr val="1B365D"/></a:solidFill><a:latin typeface="Calibri"/></a:defRPr></a:pPr>
            <a:r><a:rPr lang="en-US" sz="1300" b="1" baseline="0"><a:solidFill><a:srgbClr val="1B365D"/></a:solidFill><a:latin typeface="Calibri"/></a:rPr><a:t>$esc_t1</a:t></a:r>
          </a:p>
          <a:p>
            <a:pPr><a:defRPr sz="950" b="0" baseline="0"><a:solidFill><a:srgbClr val="4A5568"/></a:solidFill><a:latin typeface="Calibri"/></a:defRPr></a:pPr>
            <a:r><a:rPr lang="en-US" sz="950" b="0" baseline="0"><a:solidFill><a:srgbClr val="4A5568"/></a:solidFill><a:latin typeface="Calibri"/></a:rPr><a:t>$esc_t2</a:t></a:r>
          </a:p>
        </c:rich>
      </c:tx>
      <c:layout/>
      <c:overlay val="0"/>
    </c:title>
    <c:autoTitleDeleted val="0"/>
    <c:plotArea>
      <c:layout>
        <c:manualLayout>
          <c:layoutTarget val="inner"/>
          <c:xMode val="edge"/>
          <c:yMode val="edge"/>
          <c:x val="$plot_x"/>
          <c:y val="$plot_y"/>
          <c:w val="$plot_w"/>
          <c:h val="$plot_h"/>
        </c:manualLayout>
      </c:layout>
      <c:scatterChart>
        <c:scatterStyle val="lineMarker"/>
        <c:varyColors val="0"/>
$all_series_xml
        <c:axId val="$ax_x_id"/>
        <c:axId val="$ax_y_id"/>
      </c:scatterChart>
      <c:valAx>
        <c:axId val="$ax_x_id"/>
        <c:scaling><c:orientation val="minMax"/><c:max val="$x_max_xl"/><c:min val="$x_min_xl"/></c:scaling>
        <c:delete val="0"/>
        <c:axPos val="b"/>
        <c:majorGridlines>
          <c:spPr><a:ln w="6350"><a:solidFill><a:srgbClr val="E2E8F0"/></a:solidFill></a:ln></c:spPr>
        </c:majorGridlines>
        <c:title>
          <c:tx><c:rich><a:bodyPr/><a:lstStyle/><a:p><a:pPr><a:defRPr sz="950" b="1" baseline="0"><a:solidFill><a:srgbClr val="334155"/></a:solidFill><a:latin typeface="Calibri"/></a:defRPr></a:pPr><a:r><a:rPr lang="en-US" sz="950" b="1" baseline="0"><a:solidFill><a:srgbClr val="334155"/></a:solidFill><a:latin typeface="Calibri"/></a:rPr><a:t>Time (US/Eastern - Continuous Wall-Clock Scale)</a:t></a:r></a:p></c:rich></c:tx>
          <c:layout/>
          <c:overlay val="0"/>
        </c:title>
        <c:numFmt formatCode="dd-mmm hh:mm" sourceLinked="0"/>
        <c:majorTickMark val="out"/>
        <c:minorTickMark val="none"/>
        <c:tickLblPos val="low"/>
        <c:spPr><a:ln w="9525"><a:solidFill><a:srgbClr val="334155"/></a:solidFill></a:ln></c:spPr>
        <c:txPr>
          <a:bodyPr rot="-2700000" vert="horz"/>
          <a:lstStyle/>
          <a:p><a:pPr><a:defRPr sz="800" baseline="0"><a:solidFill><a:srgbClr val="334155"/></a:solidFill><a:latin typeface="Calibri"/></a:defRPr></a:pPr><a:endParaRPr lang="en-US"/></a:p>
        </c:txPr>
        <c:crossAx val="$ax_y_id"/>
        <c:crosses val="min"/>
        <c:crossBetween val="midCat"/>
        <c:majorUnit val="$x_major_unit"/>
      </c:valAx>
      <c:valAx>
        <c:axId val="$ax_y_id"/>
        <c:scaling><c:orientation val="minMax"/><c:max val="$y_axis_max"/><c:min val="0"/></c:scaling>
        <c:delete val="0"/>
        <c:axPos val="l"/>
        <c:majorGridlines>
          <c:spPr><a:ln w="6350"><a:solidFill><a:srgbClr val="CBD5E1"/></a:solidFill></a:ln></c:spPr>
        </c:majorGridlines>
        <c:title>
          <c:tx><c:rich><a:bodyPr rot="-5400000" vert="horz"/><a:lstStyle/><a:p><a:pPr><a:defRPr sz="1000" b="1" baseline="0"><a:solidFill><a:srgbClr val="334155"/></a:solidFill><a:latin typeface="Calibri"/></a:defRPr></a:pPr><a:r><a:rPr lang="en-US" sz="1000" b="1" baseline="0"><a:solidFill><a:srgbClr val="334155"/></a:solidFill><a:latin typeface="Calibri"/></a:rPr><a:t>Replicat Lag (Seconds)</a:t></a:r></a:p></c:rich></c:tx>
          <c:layout/>
          <c:overlay val="0"/>
        </c:title>
        <c:numFmt formatCode="#,##0" sourceLinked="0"/>
        <c:majorTickMark val="out"/>
        <c:minorTickMark val="none"/>
        <c:tickLblPos val="nextTo"/>
        <c:spPr><a:ln w="9525"><a:solidFill><a:srgbClr val="334155"/></a:solidFill></a:ln></c:spPr>
        <c:txPr>
          <a:bodyPr/>
          <a:lstStyle/>
          <a:p><a:pPr><a:defRPr sz="900" baseline="0"><a:solidFill><a:srgbClr val="334155"/></a:solidFill><a:latin typeface="Calibri"/></a:defRPr></a:pPr><a:endParaRPr lang="en-US"/></a:p>
        </c:txPr>
        <c:crossAx val="$ax_x_id"/>
        <c:crosses val="autoZero"/>
        <c:crossBetween val="midCat"/>
      </c:valAx>
      <c:spPr>
        <a:solidFill><a:srgbClr val="FFFFFF"/></a:solidFill>
        <a:ln w="9525"><a:solidFill><a:srgbClr val="CBD5E1"/></a:solidFill></a:ln>
      </c:spPr>
    </c:plotArea>
    <c:legend>
      <c:legendPos val="b"/>
      <c:layout>
        <c:manualLayout>
          <c:xMode val="edge"/>
          <c:yMode val="edge"/>
          <c:x val="0.04"/>
          <c:y val="0.945"/>
          <c:w val="0.92"/>
          <c:h val="0.045"/>
        </c:manualLayout>
      </c:layout>
      <c:overlay val="0"/>
      <c:txPr>
        <a:bodyPr/>
        <a:lstStyle/>
        <a:p><a:pPr><a:defRPr sz="850" baseline="0"><a:solidFill><a:srgbClr val="1F2933"/></a:solidFill><a:latin typeface="Calibri"/></a:defRPr></a:pPr><a:endParaRPr lang="en-US"/></a:p>
      </c:txPr>
    </c:legend>
    <c:plotVisOnly val="$plot_vis"/>
    <c:dispBlanksAs val="gap"/>
  </c:chart>
  <c:spPr>
    <a:solidFill><a:srgbClr val="FFFFFF"/></a:solidFill>
    <a:ln w="12700"><a:solidFill><a:srgbClr val="94A3B8"/></a:solidFill></a:ln>
  </c:spPr>
  <c:printSettings>
    <c:headerFooter/>
    <c:pageMargins b="0.75" l="0.7" r="0.7" t="0.75" header="0.3" footer="0.3"/>
    <c:pageSetup/>
  </c:printSettings>
$user_shapes_tag</c:chartSpace>);
}

# Pre-compute per-Replicat datasets, episodes, plot points, markers & callout balloons
# Merge ALL replicats from exceeding rows + complete window inventory + hourly baseline series
my %all_rk_set = map { $_ => 1 } (keys %xls_by_rep, keys %all_reps_map, keys %base_by_rep);
my @rep_keys = sort keys %all_rk_set;
my @rep_models;
my $total_chart_pts = 0;

for my $rk (@rep_keys) {
    my @rep_recs;
    my $rep_peak_lag = 0;
    my $rep_peak_ts  = "N/A";
    my $inv_max_rep  = exists($all_reps_map{$rk}) ? $all_reps_map{$rk}{max_rep} : 0;
    my $inv_peak_ts  = exists($all_reps_map{$rk}) ? $all_reps_map{$rk}{peak_ts} : "N/A";
    for my $orig (@{ $xls_by_rep{$rk} || [] }) {
        my $pl = $orig->{dp_lag} + $orig->{read_lag} + $orig->{app_lag};
        $pl = 0 if $pl < 0;
        my $copy = { %$orig, plot_lag => $pl };
        push @rep_recs, $copy;
        if ($pl > $threshold && $pl > $rep_peak_lag) {
            $rep_peak_lag = $pl;
            $rep_peak_ts  = $orig->{ts};
        }
    }

    my @qual_recs = sort { $a->{ep_sec} <=> $b->{ep_sec} } grep { $_->{plot_lag} > $threshold } @rep_recs;
    my @rep_eps;
    my @chunk;
    for my $r (@qual_recs) {
        if (@chunk && ($r->{ep_sec} - $chunk[-1]{ep_sec}) > $episode_gap_sec) {
            push @rep_eps, build_rep_ep(\@chunk);
            @chunk = ();
        }
        push @chunk, $r;
    }
    push @rep_eps, build_rep_ep(\@chunk) if @chunk;
    for my $i (0 .. $#rep_eps) { $rep_eps[$i]{ep_num} = $i + 1; }

    # Index lightweight hourly baseline points for this replicat
    my %base_hr_map;
    for my $bp (@{ $base_by_rep{$rk} || [] }) {
        $base_hr_map{$bp->{ep}} = $bp;
        if ($bp->{max_lag} > $inv_max_rep) {
            $inv_max_rep = $bp->{max_lag};
            $inv_peak_ts = $bp->{ts};
        }
    }

    my %pt_map;
    if ($x_max_ep > $x_min_ep) {
        $pt_map{$x_min_ep} = { ep => $x_min_ep, max_lag => 0, max_rd => 0, max_ap => 0, max_dp => 0, cnt => 0 };
        $pt_map{$x_max_ep} = { ep => $x_max_ep, max_lag => 0, max_rd => 0, max_ap => 0, max_dp => 0, cnt => 0 };

        my $step_s = ($x_span_hrs > 168) ? ($x_unit_hrs * 3600) : 3600;
        for (my $t = $x_min_ep; $t <= $x_max_ep; $t += $step_s) {
            my $in_ep = 0;
            for my $ep (@rep_eps) {
                if ($t >= ($ep->{start_ep} - 60) && $t <= ($ep->{end_ep} + 60)) {
                    $in_ep = 1;
                    last;
                }
            }
            if (!$in_ep) {
                if (exists $base_hr_map{$t}) {
                    my $bp = $base_hr_map{$t};
                    $pt_map{$t} = {
                        ep => $t, max_lag => $bp->{max_lag}, max_rd => $bp->{max_rd},
                        max_ap => $bp->{max_ap}, max_dp => $bp->{max_dp}, cnt => $bp->{cnt},
                    };
                } else {
                    $pt_map{$t} = { ep => $t, max_lag => 0, max_rd => 0, max_ap => 0, max_dp => 0, cnt => 0 };
                }
            }
        }
        # Include any hourly baseline points outside grid step (when span > 7 days)
        for my $bt (keys %base_hr_map) {
            next if $bt < $x_min_ep || $bt > $x_max_ep;
            my $in_ep = 0;
            for my $ep (@rep_eps) {
                if ($bt >= ($ep->{start_ep} - 60) && $bt <= ($ep->{end_ep} + 60)) { $in_ep = 1; last; }
            }
            next if $in_ep;
            my $bp = $base_hr_map{$bt};
            if (!exists $pt_map{$bt} || $bp->{max_lag} > $pt_map{$bt}{max_lag}) {
                $pt_map{$bt} = {
                    ep => $bt, max_lag => $bp->{max_lag}, max_rd => $bp->{max_rd},
                    max_ap => $bp->{max_ap}, max_dp => $bp->{max_dp}, cnt => $bp->{cnt},
                };
            }
        }

        for my $ep (@rep_eps) {
            my $pre_t  = $ep->{start_ep} - 60;
            my $post_t = $ep->{end_ep}   + 60;
            if ($pre_t > $x_min_ep) {
                my $clashes = 0;
                for my $o (@rep_eps) { $clashes = 1 if $pre_t >= $o->{start_ep} && $pre_t <= $o->{end_ep}; }
                $pt_map{$pre_t} ||= { ep => $pre_t, max_lag => 0, max_rd => 0, max_ap => 0, max_dp => 0, cnt => 0 } unless $clashes;
            }
            if ($post_t < $x_max_ep) {
                my $clashes = 0;
                for my $o (@rep_eps) { $clashes = 1 if $post_t >= $o->{start_ep} && $post_t <= $o->{end_ep}; }
                $pt_map{$post_t} ||= { ep => $post_t, max_lag => 0, max_rd => 0, max_ap => 0, max_dp => 0, cnt => 0 } unless $clashes;
            }
        }

        my %key_ep;
        for my $ep (@rep_eps) {
            $key_ep{$ep->{start_ep}} = 1;
            $key_ep{$ep->{peak_ep}}  = 1;
            $key_ep{$ep->{end_ep}}   = 1;
        }

        my $bucket_s = 1;
        if (scalar(@qual_recs) > 2500)    { $bucket_s = 900; }
        elsif (scalar(@qual_recs) > 600)  { $bucket_s = 300; }

        for my $rec (@qual_recs) {
            my $raw_t = $rec->{ep_sec};
            my $t = $key_ep{$raw_t} ? $raw_t : (int($raw_t / $bucket_s) * $bucket_s);
            $t = $x_min_ep if $t < $x_min_ep;
            $t = $x_max_ep if $t > $x_max_ep;
            if (!exists $pt_map{$t} || $pt_map{$t}{cnt} == 0) {
                $pt_map{$t} = {
                    ep      => $t,
                    max_lag => $rec->{plot_lag},
                    max_rd  => $rec->{read_lag},
                    max_ap  => $rec->{app_lag},
                    max_dp  => $rec->{dp_lag},
                    cnt     => 1,
                };
            } else {
                $pt_map{$t}{cnt}++;
                $pt_map{$t}{max_lag} = $rec->{plot_lag} if $rec->{plot_lag} > $pt_map{$t}{max_lag};
                $pt_map{$t}{max_rd}  = $rec->{read_lag} if $rec->{read_lag} > $pt_map{$t}{max_rd};
                $pt_map{$t}{max_ap}  = $rec->{app_lag}  if $rec->{app_lag}  > $pt_map{$t}{max_ap};
                $pt_map{$t}{max_dp}  = $rec->{dp_lag}   if $rec->{dp_lag}   > $pt_map{$t}{max_dp};
            }
        }
    }

    my @plot_points;
    my $pidx = 0;
    for my $t (sort { $a <=> $b } keys %pt_map) {
        my $p = $pt_map{$t};
        push @plot_points, {
            idx     => $pidx++,
            ep      => $t,
            xl_date => epoch_to_xl_date($t),
            label   => epoch_to_disp_ts($t),
            max_lag => sprintf("%.2f", $p->{max_lag}),
            max_rd  => sprintf("%.2f", $p->{max_rd}),
            max_ap  => sprintf("%.2f", $p->{max_ap}),
            max_dp  => sprintf("%.2f", $p->{max_dp}),
            cnt     => $p->{cnt},
        };
    }
    my $num_pts = scalar(@plot_points);
    $total_chart_pts += $num_pts;

    my $raw_max_y  = ($rep_peak_lag > $chart_threshold) ? $rep_peak_lag : $chart_threshold;
    my $target_y   = $raw_max_y * 1.15;
    my $y_step     = ($target_y <= 5000) ? 500 : (($target_y <= 15000) ? 1000 : (($target_y <= 40000) ? 2000 : 5000));
    my $y_axis_max = (int($target_y / $y_step) + 1) * $y_step;

    my @chart_eps;
    if (scalar(@rep_eps) <= 4) {
        @chart_eps = @rep_eps;
    } else {
        my @top4 = (sort { $b->{peak_lag} <=> $a->{peak_lag} } @rep_eps)[0..3];
        @chart_eps = sort { $a->{start_ep} <=> $b->{start_ep} } @top4;
    }

    my (@m_start, @m_peak, @m_end);
    my (@rep_top_b, @rep_bot_b);
    for my $ep (@chart_eps) {
        my $pfx       = "L$ep->{ep_num} ";
        my $span_sec  = $ep->{end_ep} - $ep->{start_ep};
        my $single_pt = ($ep->{start_ep} == $ep->{end_ep}) ? 1 : 0;

        my $yval = $ep->{peak_lag} + 0;
        my $x_pt = ep_to_plot_x($ep->{peak_ep});
        my $y_pt = $plot_y + $plot_h * (1.0 - ($yval / $y_axis_max));
        my $x_xl = epoch_to_xl_date($ep->{peak_ep});
        push @m_peak, { x => $x_xl, y => sprintf("%.2f", $yval) };

        push @rep_top_b, {
            kind   => 'peak',
            ep_num => $ep->{ep_num},
            x_pt   => $x_pt,
            y_pt   => $y_pt,
            fill   => 'FEF2F2',
            border => 'DC2626',
            tcolor => 'B91C1C',
            bcolor => '7F1D1D',
            line1  => "${pfx}Peak | Replicat: $rk",
            line2  => fmt_hms_words($ep->{peak_lag}) . " (" . fmt_commas($ep->{peak_lag}) . "s)",
            line3  => compact_ts($ep->{peak_ts}),
        };

        my $x_st = ep_to_plot_x($ep->{start_ep});
        push @m_start, { x => epoch_to_xl_date($ep->{start_ep}), y => "0.00" };
        push @rep_bot_b, {
            kind   => 'start',
            order  => 1,
            ep_num => $ep->{ep_num},
            x_pt   => $x_st,
            y_pt   => $plot_y + $plot_h,
            fill   => 'ECFDF5',
            border => '059669',
            tcolor => '047857',
            bcolor => '064E3B',
            line1  => $single_pt ? "${pfx}Start / End ($rk)" : "${pfx}Start Lag ($rk)",
            line2  => compact_ts($ep->{start_ts}),
            line3  => ($single_pt ? "Lag: " : "Init: ") . fmt_hms_words($ep->{start_lag}) . " (" . fmt_commas($ep->{start_lag}) . "s)",
        };

        if (!$single_pt) {
            my $x_en = ep_to_plot_x($ep->{end_ep});
            push @m_end, { x => epoch_to_xl_date($ep->{end_ep}), y => "0.00" };
            push @rep_bot_b, {
                kind   => 'end',
                order  => 2,
                ep_num => $ep->{ep_num},
                x_pt   => $x_en,
                y_pt   => $plot_y + $plot_h,
                fill   => 'F5F3FF',
                border => '7C3AED',
                tcolor => '6D28D9',
                bcolor => '4C1D95',
                line1  => "${pfx}End Lag ($rk)",
                line2  => compact_ts($ep->{end_ts}),
                line3  => "Span: " . fmt_hms_words($span_sec),
            };
        }
    }

    @rep_top_b = sort { $a->{x_pt} <=> $b->{x_pt} } @rep_top_b;
    layout_balloon_row(\@rep_top_b, 0.095, 0.245, 0.092, 0.012);

    @rep_bot_b = sort { ($a->{x_pt} <=> $b->{x_pt}) || ($a->{order} <=> $b->{order}) } @rep_bot_b;
    if (scalar(@rep_bot_b) <= 4) {
        layout_balloon_row(\@rep_bot_b, 0.785, 0.220, 0.092, 0.014);
    } else {
        my (@rb1, @rb2);
        for my $i (0 .. $#rep_bot_b) {
            if ($i % 2 == 0) { push @rb1, $rep_bot_b[$i]; }
            else             { push @rb2, $rep_bot_b[$i]; }
        }
        layout_balloon_row(\@rb1, 0.750, 0.215, 0.082, 0.012);
        layout_balloon_row(\@rb2, 0.845, 0.215, 0.082, 0.012);
    }

    push @rep_models, {
        rep_name    => $rk,
        rep_eps     => \@rep_eps,
        peak_lag    => $rep_peak_lag,
        peak_ts     => $rep_peak_ts,
        inv_max_rep => $inv_max_rep,
        inv_peak_ts => $inv_peak_ts,
        plot_points => \@plot_points,
        num_pts     => $num_pts,
        y_axis_max  => $y_axis_max,
        m_start     => \@m_start,
        m_peak      => \@m_peak,
        m_end       => \@m_end,
        top_b       => \@rep_top_b,
        bot_b       => \@rep_bot_b,
    };
}

my %entries;
my $ct_dynamic    = "";
my $wb_sheets_xml = "";
my $wb_rels_body  = "";
my @chart_tab_names;
my $chart_count_out = 0;

my $root_rels = <<'EOF_RR';
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
</Relationships>
EOF_RR

if ($graph_mode eq "SIMPLE") {
    # ==========================================================================
    # SIMPLE MODE: 1 Single Visible Tab ("Lag Graphs") + No Tabular Data!
    # All Replicat graphs stacked cleanly vertically; numeric chart source data
    # lives in a state="veryHidden" backing sheet (_ChartData) so Excel renders
    # every XY scatter chart with zero repair warnings and zero visible tables.
    # ==========================================================================
    my $banner_sub = "Window (EST): " . epoch_to_disp_ts($x_min_ep) . " to " . epoch_to_disp_ts($x_max_ep)
                   . "  |  Filter: $rep_filter  |  Replicats Plotted: " . scalar(@rep_models);
    my @g_rows;
    push @g_rows, qq(<row r="1" ht="28" customHeight="1">)
        . cell_str(0, 1, "Oracle GoldenGate Replicat Lag Graphs - Deployment: $deployment", 1)
        . join("", map { cell_str($_, 1, "", 1) } (1..13)) . qq(</row>);
    push @g_rows, qq(<row r="2" ht="22" customHeight="1">)
        . cell_str(0, 2, $banner_sub, 2)
        . join("", map { cell_str($_, 2, "", 2) } (1..13)) . qq(</row>);

    my @cd_rows;
    my $cd_r = 1;
    my @draw_anchors;
    my @draw_rels_lines;
    my $c_idx = 0;

    for my $rm (@rep_models) {
        my $rk      = $rm->{rep_name};
        my $pts     = $rm->{plot_points};
        my $num_pts = $rm->{num_pts};
        next if $num_pts == 0;
        $c_idx++;
        $chart_count_out++;

        my $m_start = $rm->{m_start};
        my $m_peak  = $rm->{m_peak};
        my $m_end   = $rm->{m_end};

        my $hdr_row   = $cd_r;
        my $start_row = $cd_r + 1;
        my @hd = (
            "Timestamp", "Replicat Lag (s)", "Threshold (" . fmt_commas($chart_threshold) . "s)",
            "Samples", "Rep Read", "Rep Apply",
            "Start X", "Start Lag", "Peak X", "Peak Lag", "End X", "End / Cleared"
        );
        my $hxml = qq(<row r="$hdr_row">);
        for my $i (0..$#hd) { $hxml .= cell_str($i, $hdr_row, $hd[$i], 0); }
        $hxml .= qq(</row>);
        push @cd_rows, $hxml;
        $cd_r++;

        my $max_m = 0;
        for my $arr ($m_start, $m_peak, $m_end) { $max_m = scalar(@$arr) if scalar(@$arr) > $max_m; }
        my $blk_rows = ($num_pts > $max_m) ? $num_pts : $max_m;

        my (@cx_pts, @cy_lag, @cy_thr);
        my (@cx_st, @cy_st, @cx_pk, @cy_pk, @cx_en, @cy_en);

        for my $ri (0 .. $blk_rows - 1) {
            my $rxml = qq(<row r="$cd_r">);
            if ($ri < $num_pts) {
                my $p = $pts->[$ri];
                $rxml .= cell_num(0, $cd_r, $p->{xl_date}, 0);
                $rxml .= cell_num(1, $cd_r, $p->{max_lag}, 0);
                $rxml .= cell_num(2, $cd_r, $chart_threshold, 0);
                push @cx_pts, qq(<c:pt idx="$ri"><c:v>$p->{xl_date}</c:v></c:pt>);
                push @cy_lag, qq(<c:pt idx="$ri"><c:v>$p->{max_lag}</c:v></c:pt>);
                push @cy_thr, qq(<c:pt idx="$ri"><c:v>$chart_threshold</c:v></c:pt>);
            }
            my @m_specs = (
                [$m_start, 6,  \@cx_st, \@cy_st],
                [$m_peak,  8,  \@cx_pk, \@cy_pk],
                [$m_end,   10, \@cx_en, \@cy_en],
            );
            for my $ms (@m_specs) {
                my ($arr, $colx, $cx_ref, $cy_ref) = @$ms;
                if ($ri < scalar(@$arr)) {
                    $rxml .= cell_num($colx,     $cd_r, $arr->[$ri]{x}, 0);
                    $rxml .= cell_num($colx + 1, $cd_r, $arr->[$ri]{y}, 0);
                    push @$cx_ref, qq(<c:pt idx="$ri"><c:v>$arr->[$ri]{x}</c:v></c:pt>);
                    push @$cy_ref, qq(<c:pt idx="$ri"><c:v>$arr->[$ri]{y}</c:v></c:pt>);
                }
            }
            $rxml .= qq(</row>);
            push @cd_rows, $rxml;
            $cd_r++;
        }
        my $end_row = $start_row + $num_pts - 1;
        $cd_r++; # spacer row in hidden backing sheet

        my $has_shapes = ((scalar(@{$rm->{top_b}}) + scalar(@{$rm->{bot_b}})) > 0) ? 1 : 0;
        my $ch_xml = build_rep_chart_xml(
            rep_name      => $rk,
            chart_idx     => $c_idx,
            sh_ref_pfx    => "'_ChartData'!",
            tbl_hdr_row   => $hdr_row,
            tbl_start_row => $start_row,
            tbl_end_row   => $end_row,
            num_pts       => $num_pts,
            y_axis_max    => $rm->{y_axis_max},
            has_shapes    => $has_shapes,
            plot_vis_only => 0,
            cx_pts        => \@cx_pts,
            cy_lag        => \@cy_lag,
            cy_thr        => \@cy_thr,
            m_start       => $m_start,
            m_peak        => $m_peak,
            m_end         => $m_end,
            cx_st         => \@cx_st,
            cy_st         => \@cy_st,
            cx_pk         => \@cx_pk,
            cy_pk         => \@cy_pk,
            cx_en         => \@cx_en,
            cy_en         => \@cy_en,
        );

        $ct_dynamic .= qq(  <Override PartName="/xl/charts/chart${c_idx}.xml" ContentType="application/vnd.openxmlformats-officedocument.drawingml.chart+xml"/>\n);
        $entries{"xl/charts/chart${c_idx}.xml"} = $ch_xml;

        if ($has_shapes) {
            my $shp_xml = build_user_shapes_xml([], $rm->{top_b}, $rm->{bot_b});
            my $ch_rels = qq(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/chartUserShapes" Target="../drawings/chartshapes${c_idx}.xml"/>
</Relationships>);
            $ct_dynamic .= qq(  <Override PartName="/xl/drawings/chartshapes${c_idx}.xml" ContentType="application/vnd.openxmlformats-officedocument.drawingml.chartshapes+xml"/>\n);
            $entries{"xl/charts/_rels/chart${c_idx}.xml.rels"} = $ch_rels;
            $entries{"xl/drawings/chartshapes${c_idx}.xml"}    = $shp_xml;
        }

        my $r_from  = 3 + (($c_idx - 1) * 42);
        my $r_to    = $r_from + 40;
        my $cnv_id  = $c_idx + 1;
        my $esc_rep = xml_esc($rk);

        push @draw_anchors, qq(  <xdr:twoCellAnchor>
    <xdr:from>
      <xdr:col>0</xdr:col><xdr:colOff>0</xdr:colOff>
      <xdr:row>$r_from</xdr:row><xdr:rowOff>0</xdr:rowOff>
    </xdr:from>
    <xdr:to>
      <xdr:col>14</xdr:col><xdr:colOff>0</xdr:colOff>
      <xdr:row>$r_to</xdr:row><xdr:rowOff>0</xdr:rowOff>
    </xdr:to>
    <xdr:graphicFrame macro="">
      <xdr:nvGraphicFramePr>
        <xdr:cNvPr id="$cnv_id" name="Lag Chart $esc_rep"/>
        <xdr:cNvGraphicFramePr/>
      </xdr:nvGraphicFramePr>
      <xdr:xfrm>
        <a:off x="0" y="0"/>
        <a:ext cx="0" cy="0"/>
      </xdr:xfrm>
      <a:graphic>
        <a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/chart">
          <c:chart xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" r:id="rId$c_idx"/>
        </a:graphicData>
      </a:graphic>
    </xdr:graphicFrame>
    <xdr:clientData/>
  </xdr:twoCellAnchor>);

        push @draw_rels_lines, qq(  <Relationship Id="rId$c_idx" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/chart" Target="../charts/chart${c_idx}.xml"/>);
    }

    my $has_any_chart = ($c_idx > 0) ? 1 : 0;
    my $draw_tag = $has_any_chart ? qq(<drawing r:id="rId1"/>) : "";
    if (!$has_any_chart) {
        push @g_rows, qq(<row r="4" ht="22" customHeight="1">)
            . cell_str(0, 4, "No Replicat Heartbeat Lag Records Found in Selected Window", 4) . qq(</row>);
    }

    my $s_graphs_xml = qq(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <sheetViews><sheetView tabSelected="1" workbookViewId="0" showGridLines="0"/></sheetViews>
  <sheetFormatPr defaultRowHeight="15"/>
  <cols>
    <col min="1" max="14" width="16" customWidth="1"/>
  </cols>
  <sheetData>) . join("\n", @g_rows) . qq(</sheetData>
  <mergeCells count="2">
    <mergeCell ref="A1:N1"/>
    <mergeCell ref="A2:N2"/>
  </mergeCells>
  <pageMargins left="0.5" right="0.5" top="0.5" bottom="0.5" header="0.3" footer="0.3"/>
  $draw_tag
</worksheet>);

    my $s_cdata_xml = qq(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <sheetViews><sheetView workbookViewId="0"/></sheetViews>
  <sheetData>) . join("\n", @cd_rows) . qq(</sheetData>
</worksheet>);

    $entries{'xl/worksheets/sheet1.xml'} = $s_graphs_xml;
    $entries{'xl/worksheets/sheet2.xml'} = $s_cdata_xml;

    if ($has_any_chart) {
        $ct_dynamic .= qq(  <Override PartName="/xl/drawings/drawing1.xml" ContentType="application/vnd.openxmlformats-officedocument.drawing+xml"/>\n);
        $entries{'xl/worksheets/_rels/sheet1.xml.rels'} = qq(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/drawing" Target="../drawings/drawing1.xml"/>
</Relationships>);
        $entries{'xl/drawings/drawing1.xml'} = qq(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">
) . join("\n", @draw_anchors) . qq(
</xdr:wsDr>);
        $entries{'xl/drawings/_rels/drawing1.xml.rels'} = qq(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
) . join("\n", @draw_rels_lines) . qq(
</Relationships>);
    }

    $wb_sheets_xml = qq(    <sheet name="Lag Graphs" sheetId="1" r:id="rId1"/>\n)
                   . qq(    <sheet name="_ChartData" sheetId="2" state="veryHidden" r:id="rId2"/>\n);
    $wb_rels_body  = qq(  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>\n)
                   . qq(  <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/>\n)
                   . qq(  <Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>\n);
    @chart_tab_names = ("Lag Graphs");
} else {
    # ==========================================================================
    # DETAILED MODE: [Lag Summary] + [Lag Details] + 1 Tab per Replicat w/ Tables
    # ==========================================================================
    my @chart_sheets;
    if (scalar(@rep_models) == 0) {
        my $empty_tab = "Lag Chart";
        my $empty_xml = qq(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <sheetViews><sheetView workbookViewId="0"/></sheetViews>
  <cols><col min="1" max="1" width="60" customWidth="1"/></cols>
  <sheetData>
    <row r="1" ht="28" customHeight="1">) . cell_str(0, 1, "No Replicat Heartbeat Lag Records Found in Selected Window", 1) . qq(</row>
  </sheetData>
</worksheet>);
        push @chart_sheets, {
            sheet_num  => 3,
            chart_idx  => 1,
            rep_name   => "NONE",
            tab_name   => $empty_tab,
            xml        => $empty_xml,
            has_chart  => 0,
            has_shapes => 0,
            num_pts    => 0,
        };
    } else {
        my $c_idx = 0;
        for my $rm (@rep_models) {
            $c_idx++;
            $chart_count_out++;
            my $s_num    = 2 + $c_idx;
            my $rk       = $rm->{rep_name};
            my $rep_eps  = $rm->{rep_eps};
            my $pts      = $rm->{plot_points};
            my $num_pts  = $rm->{num_pts};
            my $m_start  = $rm->{m_start};
            my $m_peak   = $rm->{m_peak};
            my $m_end    = $rm->{m_end};

            my $tab_name = make_unique_tab_name($rk);
            (my $tab_formula_esc = $tab_name) =~ s/'/''/g;
            my $sh_ref_pfx = "'$tab_formula_esc'!";

            my $peak_disp = (scalar(@$rep_eps) > 0)
                ? sprintf("%s (%ss) at %s", fmt_hms_words($rm->{peak_lag}), fmt_commas($rm->{peak_lag}), compact_ts($rm->{peak_ts}))
                : sprintf("0 spikes > %ss (Healthy - Max Rep Lag: %s / %ss)", $threshold, fmt_hms_words($rm->{inv_max_rep} || 0), fmt_commas($rm->{inv_max_rep} || 0));
            my $banner_sub = "Replicat: $rk  |  Window (EST): " . epoch_to_disp_ts($x_min_ep) . " to " . epoch_to_disp_ts($x_max_ep)
                           . "  |  Episodes: " . scalar(@$rep_eps)
                           . "  |  Peak: $peak_disp";

            my @ch_rows_xml;
            push @ch_rows_xml, qq(<row r="1" ht="28" customHeight="1">)
                . cell_str(0, 1, "Replicat Lag Timeline: $rk (Exact Source_HB_Ts)", 1)
                . join("", map { cell_str($_, 1, "", 1) } (1..13)) . qq(</row>);
            push @ch_rows_xml, qq(<row r="2" ht="22" customHeight="1">)
                . cell_str(0, 2, $banner_sub, 2)
                . join("", map { cell_str($_, 2, "", 2) } (1..13)) . qq(</row>);

            my $ep_title_row = 46;
            my $ep_hdr_row   = 47;
            my $ep_cur_row   = 48;

            push @ch_rows_xml, qq(<row r="$ep_title_row" ht="22" customHeight="1">)
                . cell_str(0, $ep_title_row, "Detected Lag Episodes for Replicat $rk (Threshold > ${threshold}s)", 2)
                . join("", map { cell_str($_, $ep_title_row, "", 2) } (1..10)) . qq(</row>);

            my @ep_headers = (
                "Episode", "Replicat", "Start Lag (EST)", "Peak Lag TS (EST)",
                "Peak Lag (s)", "Peak Lag (HH:MM:SS)", "End Lag (EST)", "Lag Span",
                "Max DataPump (s)", "Max Rep Read (s)", "Max Rep Apply (s)"
            );
            my $ep_hdr_xml = qq(<row r="$ep_hdr_row" ht="24" customHeight="1">);
            for my $i (0..$#ep_headers) { $ep_hdr_xml .= cell_str($i, $ep_hdr_row, $ep_headers[$i], 3); }
            $ep_hdr_xml .= qq(</row>);
            push @ch_rows_xml, $ep_hdr_xml;

            my @s_merges = (
                "A1:N1",
                "A2:N2",
                "A${ep_title_row}:K${ep_title_row}",
            );

            if (scalar(@$rep_eps) == 0) {
                my $no_ep_msg = "No lag episodes > ${threshold}s detected for Replicat $rk in selected window.";
                push @ch_rows_xml, qq(<row r="$ep_cur_row" ht="20" customHeight="1">)
                    . cell_str(0, $ep_cur_row, $no_ep_msg, 15)
                    . join("", map { cell_str($_, $ep_cur_row, "", 15) } (1..10)) . qq(</row>);
                push @s_merges, "A${ep_cur_row}:K${ep_cur_row}";
                $ep_cur_row++;
            } else {
                my $ep_i = 0;
                for my $ep (@$rep_eps) {
                    my $zebra   = ($ep_i % 2 == 1);
                    my $st_txt  = $zebra ? 5 : 4;
                    my $st_num  = $zebra ? 7 : 6;
                    my $st_pk   = ($ep->{peak_lag} >= $chart_threshold) ? 9 : 8;
                    my $pr_span = ($ep->{end_ep} > $ep->{start_ep}) ? ($ep->{end_ep} - $ep->{start_ep}) : 0;

                    my $rxml = qq(<row r="$ep_cur_row" ht="19" customHeight="1">);
                    $rxml .= cell_str(0, $ep_cur_row, "L$ep->{ep_num}", 10);
                    $rxml .= cell_str(1, $ep_cur_row, $rk, $st_txt);
                    $rxml .= cell_str(2, $ep_cur_row, epoch_to_full_ts($ep->{start_ep}), $st_txt);
                    $rxml .= cell_str(3, $ep_cur_row, epoch_to_full_ts($ep->{peak_ep}), $st_txt);
                    $rxml .= cell_num(4, $ep_cur_row, sprintf("%.2f", $ep->{peak_lag}), $st_pk);
                    $rxml .= cell_str(5, $ep_cur_row, fmt_hms($ep->{peak_lag}), $st_txt);
                    $rxml .= cell_str(6, $ep_cur_row, epoch_to_full_ts($ep->{end_ep}), $st_txt);
                    $rxml .= cell_str(7, $ep_cur_row, fmt_hms($pr_span), $st_txt);
                    $rxml .= cell_num(8, $ep_cur_row, sprintf("%.2f", $ep->{max_dp_lag}), $st_num);
                    $rxml .= cell_num(9, $ep_cur_row, sprintf("%.2f", $ep->{max_rd_lag}), $st_num);
                    $rxml .= cell_num(10, $ep_cur_row, sprintf("%.2f", $ep->{max_ap_lag}), $st_num);
                    $rxml .= qq(</row>);
                    push @ch_rows_xml, $rxml;
                    $ep_cur_row++;
                    $ep_i++;
                }
            }

            my $tbl_title_row = $ep_cur_row + 1;
            my $tbl_hdr_row   = $tbl_title_row + 1;
            my $tbl_start_row = $tbl_hdr_row + 1;

            push @ch_rows_xml, qq(<row r="$tbl_title_row" ht="22" customHeight="1">)
                . cell_str(0, $tbl_title_row, "Exact Time-Series Source for Replicat $rk (US/Eastern)", 2)
                . join("", map { cell_str($_, $tbl_title_row, "", 2) } (1..11)) . qq(</row>);
            push @s_merges, "A${tbl_title_row}:L${tbl_title_row}";

            my @ch_headers = (
                "Timestamp (US/Eastern)", "Replicat Lag (s)", "Threshold (" . fmt_commas($chart_threshold) . "s)", "Sample Cnt", "Rep Read (s)", "Rep Apply (s)",
                "Start Lag X", "Start Lag",
                "Peak Lag X",  "Peak Lag",
                "End Lag X",   "End / Cleared"
            );
            my $ch_hdr_xml = qq(<row r="$tbl_hdr_row" ht="24" customHeight="1">);
            for my $i (0..$#ch_headers) { $ch_hdr_xml .= cell_str($i, $tbl_hdr_row, $ch_headers[$i], 3); }
            $ch_hdr_xml .= qq(</row>);
            push @ch_rows_xml, $ch_hdr_xml;

            my $max_m = 0;
            for my $arr ($m_start, $m_peak, $m_end) { $max_m = scalar(@$arr) if scalar(@$arr) > $max_m; }
            my $tbl_row_cnt = ($num_pts > $max_m) ? $num_pts : $max_m;

            my $cr = $tbl_start_row;
            my (@cx_pts, @cy_lag, @cy_thr);
            my (@cx_st, @cy_st, @cx_pk, @cy_pk, @cx_en, @cy_en);

            for my $ri (0 .. $tbl_row_cnt - 1) {
                my $zebra  = ($ri % 2 == 1);
                my $st_txt = $zebra ? 5 : 4;
                my $st_num = $zebra ? 7 : 6;
                my $st_int = $zebra ? 12 : 11;
                my $st_dt  = $zebra ? 17 : 16;

                my $rxml = qq(<row r="$cr" ht="18" customHeight="1">);
                if ($ri < $num_pts) {
                    my $p  = $pts->[$ri];
                    my $lv = $p->{max_lag} + 0;
                    my $st_lag = ($lv >= $chart_threshold) ? 9 : (($lv > $threshold) ? 8 : $st_num);

                    $rxml .= cell_num(0, $cr, $p->{xl_date}, $st_dt);
                    $rxml .= cell_num(1, $cr, $p->{max_lag}, $st_lag);
                    $rxml .= cell_num(2, $cr, $chart_threshold, $st_num);
                    $rxml .= cell_num(3, $cr, $p->{cnt}, $st_int);
                    $rxml .= cell_num(4, $cr, $p->{max_rd}, $st_num);
                    $rxml .= cell_num(5, $cr, $p->{max_ap}, $st_num);

                    push @cx_pts, qq(<c:pt idx="$ri"><c:v>$p->{xl_date}</c:v></c:pt>);
                    push @cy_lag, qq(<c:pt idx="$ri"><c:v>$p->{max_lag}</c:v></c:pt>);
                    push @cy_thr, qq(<c:pt idx="$ri"><c:v>$chart_threshold</c:v></c:pt>);
                } else {
                    for my $c (0..5) { $rxml .= cell_blank($c, $cr, $st_txt); }
                }

                my @m_specs = (
                    [$m_start, 6,  8, \@cx_st, \@cy_st],
                    [$m_peak,  8,  9, \@cx_pk, \@cy_pk],
                    [$m_end,   10, 8, \@cx_en, \@cy_en],
                );
                for my $ms (@m_specs) {
                    my ($arr, $colx, $st_y, $cx_ref, $cy_ref) = @$ms;
                    if ($ri < scalar(@$arr)) {
                        $rxml .= cell_num($colx,     $cr, $arr->[$ri]{x}, $st_dt);
                        $rxml .= cell_num($colx + 1, $cr, $arr->[$ri]{y}, $st_y);
                        push @$cx_ref, qq(<c:pt idx="$ri"><c:v>$arr->[$ri]{x}</c:v></c:pt>);
                        push @$cy_ref, qq(<c:pt idx="$ri"><c:v>$arr->[$ri]{y}</c:v></c:pt>);
                    } else {
                        $rxml .= cell_blank($colx, $cr, $st_dt) . cell_blank($colx + 1, $cr, $st_num);
                    }
                }

                $rxml .= qq(</row>);
                push @ch_rows_xml, $rxml;
                $cr++;
            }

            my $tbl_end_row = ($num_pts > 0) ? ($tbl_start_row + $num_pts - 1) : $tbl_start_row;
            my $has_chart   = ($num_pts > 0) ? 1 : 0;
            my $has_shapes  = ((scalar(@{$rm->{top_b}}) + scalar(@{$rm->{bot_b}})) > 0 && $has_chart) ? 1 : 0;

            my $merge_xml = qq(<mergeCells count=") . scalar(@s_merges) . qq(">\n)
                          . join("\n", map { qq(    <mergeCell ref="$_"/>) } @s_merges)
                          . qq(\n  </mergeCells>);
            my $drawing_tag = $has_chart ? qq(<drawing r:id="rId1"/>) : "";

            my $ws_xml = qq(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <sheetViews><sheetView workbookViewId="0"/></sheetViews>
  <sheetFormatPr defaultRowHeight="15"/>
  <cols>
    <col min="1" max="1" width="22" customWidth="1"/>
    <col min="2" max="2" width="24" customWidth="1"/>
    <col min="3" max="4" width="21" customWidth="1"/>
    <col min="5" max="5" width="20" customWidth="1"/>
    <col min="6" max="7" width="21" customWidth="1"/>
    <col min="8" max="12" width="17" customWidth="1"/>
  </cols>
  <sheetData>) . join("\n", @ch_rows_xml) . qq(</sheetData>
  $merge_xml
  <pageMargins left="0.7" right="0.7" top="0.75" bottom="0.75" header="0.3" footer="0.3"/>
  $drawing_tag
</worksheet>);

            my ($ws_rels, $drw_xml, $drw_rels, $ch_xml, $ch_rels, $shp_xml) = ("", "", "", "", "", "");
            if ($has_chart) {
                $ws_rels = qq(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/drawing" Target="../drawings/drawing${c_idx}.xml"/>
</Relationships>);

                my $cnv_id  = $c_idx + 1;
                my $esc_rep = xml_esc($rk);
                $drw_xml = qq(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">
  <xdr:twoCellAnchor>
    <xdr:from>
      <xdr:col>0</xdr:col><xdr:colOff>0</xdr:colOff>
      <xdr:row>3</xdr:row><xdr:rowOff>0</xdr:rowOff>
    </xdr:from>
    <xdr:to>
      <xdr:col>14</xdr:col><xdr:colOff>0</xdr:colOff>
      <xdr:row>44</xdr:row><xdr:rowOff>0</xdr:rowOff>
    </xdr:to>
    <xdr:graphicFrame macro="">
      <xdr:nvGraphicFramePr>
        <xdr:cNvPr id="$cnv_id" name="Lag Chart $esc_rep"/>
        <xdr:cNvGraphicFramePr/>
      </xdr:nvGraphicFramePr>
      <xdr:xfrm>
        <a:off x="0" y="0"/>
        <a:ext cx="0" cy="0"/>
      </xdr:xfrm>
      <a:graphic>
        <a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/chart">
          <c:chart xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" r:id="rId1"/>
        </a:graphicData>
      </a:graphic>
    </xdr:graphicFrame>
    <xdr:clientData/>
  </xdr:twoCellAnchor>
</xdr:wsDr>);

                $drw_rels = qq(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/chart" Target="../charts/chart${c_idx}.xml"/>
</Relationships>);

                if ($has_shapes) {
                    $shp_xml = build_user_shapes_xml([], $rm->{top_b}, $rm->{bot_b});
                    $ch_rels = qq(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/chartUserShapes" Target="../drawings/chartshapes${c_idx}.xml"/>
</Relationships>);
                }

                $ch_xml = build_rep_chart_xml(
                    rep_name      => $rk,
                    chart_idx     => $c_idx,
                    sh_ref_pfx    => $sh_ref_pfx,
                    tbl_hdr_row   => $tbl_hdr_row,
                    tbl_start_row => $tbl_start_row,
                    tbl_end_row   => $tbl_end_row,
                    num_pts       => $num_pts,
                    y_axis_max    => $rm->{y_axis_max},
                    has_shapes    => $has_shapes,
                    plot_vis_only => 1,
                    cx_pts        => \@cx_pts,
                    cy_lag        => \@cy_lag,
                    cy_thr        => \@cy_thr,
                    m_start       => $m_start,
                    m_peak        => $m_peak,
                    m_end         => $m_end,
                    cx_st         => \@cx_st,
                    cy_st         => \@cy_st,
                    cx_pk         => \@cx_pk,
                    cy_pk         => \@cy_pk,
                    cx_en         => \@cx_en,
                    cy_en         => \@cy_en,
                );
            }

            push @chart_sheets, {
                sheet_num      => $s_num,
                chart_idx      => $c_idx,
                rep_name       => $rk,
                tab_name       => $tab_name,
                xml            => $ws_xml,
                rels_xml       => $ws_rels,
                draw_xml       => $drw_xml,
                draw_rels_xml  => $drw_rels,
                chart_xml      => $ch_xml,
                chart_rels_xml => $ch_rels,
                shapes_xml     => $shp_xml,
                has_chart      => $has_chart,
                has_shapes     => $has_shapes,
                num_pts        => $num_pts,
            };
        }
    }

    $wb_sheets_xml = qq(    <sheet name="Lag Summary" sheetId="1" r:id="rId1"/>\n)
                   . qq(    <sheet name="Lag Details" sheetId="2" r:id="rId2"/>\n);
    $wb_rels_body  = qq(  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>\n)
                   . qq(  <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/>\n);

    for my $cs (@chart_sheets) {
        my $sn     = $cs->{sheet_num};
        my $ci     = $cs->{chart_idx};
        my $tn_esc = xml_esc($cs->{tab_name});
        push @chart_tab_names, $cs->{tab_name};

        $ct_dynamic    .= qq(  <Override PartName="/xl/worksheets/sheet${sn}.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>\n);
        $wb_sheets_xml .= qq(    <sheet name="$tn_esc" sheetId="$sn" r:id="rId$sn"/>\n);
        $wb_rels_body  .= qq(  <Relationship Id="rId$sn" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet${sn}.xml"/>\n);

        $entries{"xl/worksheets/sheet${sn}.xml"} = $cs->{xml};

        if ($cs->{has_chart}) {
            $ct_dynamic .= qq(  <Override PartName="/xl/drawings/drawing${ci}.xml" ContentType="application/vnd.openxmlformats-officedocument.drawing+xml"/>\n);
            $ct_dynamic .= qq(  <Override PartName="/xl/charts/chart${ci}.xml" ContentType="application/vnd.openxmlformats-officedocument.drawingml.chart+xml"/>\n);
            $entries{"xl/worksheets/_rels/sheet${sn}.xml.rels"} = $cs->{rels_xml};
            $entries{"xl/drawings/drawing${ci}.xml"}            = $cs->{draw_xml};
            $entries{"xl/drawings/_rels/drawing${ci}.xml.rels"} = $cs->{draw_rels_xml};
            $entries{"xl/charts/chart${ci}.xml"}                = $cs->{chart_xml};
            if ($cs->{has_shapes}) {
                $ct_dynamic .= qq(  <Override PartName="/xl/drawings/chartshapes${ci}.xml" ContentType="application/vnd.openxmlformats-officedocument.drawingml.chartshapes+xml"/>\n);
                $entries{"xl/charts/_rels/chart${ci}.xml.rels"} = $cs->{chart_rels_xml};
                $entries{"xl/drawings/chartshapes${ci}.xml"}    = $cs->{shapes_xml};
            }
        }
    }

    my $styles_rid = 2 + scalar(@chart_sheets) + 1;
    $wb_rels_body .= qq(  <Relationship Id="rId$styles_rid" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>\n);

    $entries{'xl/worksheets/sheet1.xml'} = $sheet1_xml;
    $entries{'xl/worksheets/sheet2.xml'} = $sheet2_xml;
}

my $content_types = qq(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
  <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
  <Default Extension="xml" ContentType="application/xml"/>
  <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
  <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
  <Override PartName="/xl/worksheets/sheet2.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
  <Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>
$ct_dynamic</Types>);

my $wb_xml = qq(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <sheets>
$wb_sheets_xml  </sheets>
  <calcPr calcId="124519" fullCalcOnLoad="1"/>
</workbook>);

my $wb_rels = qq(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
$wb_rels_body</Relationships>);

$entries{'[Content_Types].xml'}        = $content_types;
$entries{'_rels/.rels'}                = $root_rels;
$entries{'xl/workbook.xml'}            = $wb_xml;
$entries{'xl/_rels/workbook.xml.rels'} = $wb_rels;
$entries{'xl/styles.xml'}              = $styles_xml;

my $written = 0;
eval {
    require IO::Compress::Zip;
    my @keys = sort keys %entries;
    my $first_name = shift @keys;
    my $z = IO::Compress::Zip->new(
        $output_file,
        Name => $first_name,
    ) or die "Zip error: $IO::Compress::Zip::ZipError\n";
    $z->print($entries{$first_name});
    for my $name (@keys) {
        $z->newStream(Name => $name) or die "Zip stream error: $IO::Compress::Zip::ZipError\n";
        $z->print($entries{$name});
    }
    $z->close() or die "Zip close error: $IO::Compress::Zip::ZipError\n";
    $written = 1;
};

if (!$written) {
    my $stage_dir = "$output_file.stage_$$";
    for my $sub ("", "/_rels", "/xl", "/xl/_rels", "/xl/worksheets", "/xl/worksheets/_rels", "/xl/drawings", "/xl/drawings/_rels", "/xl/charts", "/xl/charts/_rels") {
        mkdir "$stage_dir$sub";
    }
    for my $name (keys %entries) {
        open(my $efh, '>', "$stage_dir/$name") or die "Cannot write $stage_dir/$name: $!";
        print $efh $entries{$name};
        close($efh);
    }
    my $rc = system("cd \"$stage_dir\" && zip -q -r \"$output_file\" . >/dev/null 2>&1");
    system("rm -rf \"$stage_dir\"");
    $written = 1 if $rc == 0 && -s $output_file;
}

my $tabs_csv = join(", ", @chart_tab_names);
if ($written) {
    print "EXCEL_EXPORT_OK|$output_file|$total_rows|$total_chart_pts|" . scalar(@episodes) . "|$chart_count_out|$tabs_csv\n";
    exit 0;
} else {
    (my $xml_file = $output_file) =~ s/\.xlsx$/_excel.xls/i;
    open(my $xfh, '>', $xml_file) or die "Cannot write $xml_file: $!";
    print $xfh qq(<?xml version="1.0"?>\n<?mso-application progid="Excel.Sheet"?>\n);
    print $xfh qq(<Workbook xmlns="urn:schemas-microsoft-com:office:spreadsheet" xmlns:ss="urn:schemas-microsoft-com:office:spreadsheet">\n);
    print $xfh qq(<Styles><Style ss:ID="hdr"><Font ss:Bold="1" ss:Color="#FFFFFF"/><Interior ss:Color="#1B365D" ss:Pattern="Solid"/></Style>);
    print $xfh qq(<Style ss:ID="num"><NumberFormat ss:Format="#,##0.00"/></Style></Styles>\n);
    print $xfh qq(<Worksheet ss:Name="Lag Details"><Table>\n<Row>);
    for my $h (@det_headers) {
        print $xfh qq(<Cell ss:StyleID="hdr"><Data ss:Type="String">) . xml_esc($h) . qq(</Data></Cell>);
    }
    print $xfh qq(</Row>\n);
    for my $r (@rows) {
        my $nex = pos_num($r->[4]) + pos_num($r->[6]) + pos_num($r->[7]);
        my @ext_r = (@{$r}[0..9], sprintf("%.2f", $nex), $r->[10]);
        print $xfh qq(<Row>);
        for my $i (0..11) {
            my $val = defined($ext_r[$i]) ? $ext_r[$i] : "";
            my $is_num = ($i==2 || $i==4 || $i==6 || $i==7 || $i==8 || $i==9 || $i==10) && ($val =~ /^-?[0-9]+(\.[0-9]+)?$/);
            if ($is_num) {
                print $xfh qq(<Cell ss:StyleID="num"><Data ss:Type="Number">$val</Data></Cell>);
            } else {
                print $xfh qq(<Cell><Data ss:Type="String">) . xml_esc($val) . qq(</Data></Cell>);
            }
        }
        print $xfh qq(</Row>\n);
    }
    print $xfh qq(</Table></Worksheet></Workbook>\n);
    close($xfh);
    print "EXCEL_EXPORT_OK|$xml_file|$total_rows|$total_chart_pts|" . scalar(@episodes) . "|$chart_count_out|$tabs_csv\n";
    exit 0;
}
EOF_PERL_XLS

cat << 'EOF_AWK' > "${WORKDIR}/lag_summary.awk"
BEGIN {
    FS = "|"
    total_cnt = 0
}
NF >= 10 {
    ts  = $1; gsub(/^[ \t]+|[ \t]+$/, "", ts)
    ext = $2; gsub(/^[ \t]+|[ \t]+$/, "", ext)
    el  = $3; gsub(/^[ \t]+|[ \t]+$/, "", el)
    dp  = $4; gsub(/^[ \t]+|[ \t]+$/, "", dp)
    dl  = $5; gsub(/^[ \t]+|[ \t]+$/, "", dl)
    rep = $6; gsub(/^[ \t]+|[ \t]+$/, "", rep)
    rl  = $7; gsub(/^[ \t]+|[ \t]+$/, "", rl)
    al  = $8; gsub(/^[ \t]+|[ \t]+$/, "", al)
    tot = $9; gsub(/^[ \t]+|[ \t]+$/, "", tot)

    if (ext == "") ext = "(UNKNOWN_EXT)"
    if (dp  == "") dp  = "(UNKNOWN_DP)"
    if (rep == "") rep = "(UNKNOWN_REP)"

    el_v  = (el  ~ /^-?[0-9.]*$/) ? el + 0  : 0; if (el_v < 0) el_v = 0
    dl_v  = (dl  ~ /^-?[0-9.]*$/) ? dl + 0  : 0; if (dl_v < 0) dl_v = 0
    rl_v  = (rl  ~ /^-?[0-9.]*$/) ? rl + 0  : 0; if (rl_v < 0) rl_v = 0
    al_v  = (al  ~ /^-?[0-9.]*$/) ? al + 0  : 0; if (al_v < 0) al_v = 0
    rep_v = rl_v + al_v
    tot_v = (tot ~ /^-?[0-9.]*$/) ? tot + 0 : 0; if (tot_v < 0) tot_v = 0

    if (el_v >= dl_v && el_v >= rep_v && el_v > 0)      comp = "Extract: " ext
    else if (dl_v >= el_v && dl_v >= rep_v && dl_v > 0) comp = "DataPump: " dp
    else                                                comp = "Replicat: " rep

    total_cnt++
    if (!(comp in cnt)) {
        cnt[comp]   = 0
        min_l[comp] = tot_v
        max_l[comp] = tot_v
        max_e[comp] = el_v
        max_d[comp] = dl_v
        max_r[comp] = rep_v
        sum_l[comp] = 0
        peak_t[comp] = ts
    }
    cnt[comp]++
    sum_l[comp] += tot_v
    if (tot_v < min_l[comp]) min_l[comp] = tot_v
    if (tot_v > max_l[comp]) {
        max_l[comp] = tot_v
        peak_t[comp] = ts
    }
    if (el_v  > max_e[comp]) max_e[comp] = el_v
    if (dl_v  > max_d[comp]) max_d[comp] = dl_v
    if (rep_v > max_r[comp]) max_r[comp] = rep_v
}
END {
    printf "  %-22s %7s %11s %11s %11s %11s %11s  %-24s\n", "RESPONSIBLE COMPONENT", "COUNT", "AVG_LAG(s)", "MAX_LAG(s)", "MAX_EXT(s)", "MAX_DP(s)", "MAX_REP(s)", "PEAK_TS (US/Eastern)"
    printf "  %-22s %7s %11s %11s %11s %11s %11s  %-24s\n", "----------------------", "-------", "-----------", "-----------", "-----------", "-----------", "-----------", "------------------------"
    for (c in cnt) {
        avg = (cnt[c] > 0) ? sum_l[c] / cnt[c] : 0
        printf "  %-22s %7d %11.2f %11.2f %11.2f %11.2f %11.2f  %-24s\n", substr(c,1,22), cnt[c], avg, max_l[c], max_e[c], max_d[c], max_r[c], substr(peak_t[c],1,24)
    }
}
EOF_AWK

cat << 'EOF_AWK' > "${WORKDIR}/lag_preview.awk"
BEGIN {
    FS = "|"
    row_n = 0
    if (per_rep + 0 <= 0) per_rep = 5
    if (max_rows + 0 <= 0) max_rows = 40
    printf "  %-22s %-10s %9s %-10s %9s %9s %9s  %-18s\n", "SOURCE_HB_TS (EST)", "EXTRACT", "EXT_LAG", "REPLICAT", "REP_READ", "REP_APPLY", "TOTAL_LAG", "MAJOR CAUSE"
    printf "  %-22s %-10s %9s %-10s %9s %9s %9s  %-18s\n", "----------------------", "----------", "---------", "----------", "---------", "---------", "---------", "------------------"
}
NF >= 10 {
    rep = $6; gsub(/^[ \t]+|[ \t]+$/, "", rep)
    rk = (rep != "") ? toupper(rep) : "(UNKNOWN)"
    if (rep_seen[rk] >= per_rep) next
    if (max_rows > 0 && row_n >= max_rows) exit
    rep_seen[rk]++
    row_n++
    ts = $1; gsub(/^[ \t]+|[ \t]+$/, "", ts); sub(/\.[0-9]+$/, "", ts)
    ext = $2; gsub(/^[ \t]+|[ \t]+$/, "", ext)
    elag = $3; gsub(/^[ \t]+|[ \t]+$/, "", elag); el_v = elag + 0; if (el_v < 0) el_v = 0
    dp = $4; gsub(/^[ \t]+|[ \t]+$/, "", dp)
    dlag = $5; gsub(/^[ \t]+|[ \t]+$/, "", dlag); dl_v = dlag + 0; if (dl_v < 0) dl_v = 0
    rlag = $7; gsub(/^[ \t]+|[ \t]+$/, "", rlag); rl_v = rlag + 0; if (rl_v < 0) rl_v = 0
    alag = $8; gsub(/^[ \t]+|[ \t]+$/, "", alag); al_v = alag + 0; if (al_v < 0) al_v = 0
    tlag = $9; gsub(/^[ \t]+|[ \t]+$/, "", tlag)
    rep_v = rl_v + al_v
    if (el_v >= dl_v && el_v >= rep_v && el_v > 0)      cause = "Extract:" ext
    else if (dl_v >= el_v && dl_v >= rep_v && dl_v > 0) cause = "DataPump:" dp
    else                                                cause = "Replicat:" rep
    printf "  %-22s %-10s %9.2f %-10s %9.2f %9.2f %9.2f  %-18s\n", ts, substr(ext,1,10), elag+0, substr(rep,1,10), rlag+0, alag+0, tlag+0, substr(cause,1,18)
}
EOF_AWK

# Flexible Timestamp Normalizer (accepts YYYY-MM-DD, DD-MON-YYYY, DD-MON-YY w/ or w/o time)
cat << 'EOF_PERL_TS' > "${WORKDIR}/normalize_ts.pl"
use strict;
use warnings;
my ($ts, $default_hms) = @ARGV;
$default_hms ||= "00:00:00";
exit 0 unless defined $ts;
$ts =~ s/^\s+//;
$ts =~ s/\s+$//;
my %M = (JAN=>1,FEB=>2,MAR=>3,APR=>4,MAY=>5,JUN=>6,JUL=>7,AUG=>8,SEP=>9,OCT=>10,NOV=>11,DEC=>12);
if ($ts =~ /^(\d{4})-(\d{2})-(\d{2})(?:[ T](\d{2}):(\d{2})(?::(\d{2}))?)?$/) {
    my ($y,$m,$d) = ($1,$2,$3);
    my $hms = defined($4) ? sprintf("%02d:%02d:%02d", $4, $5, defined($6)?$6:0) : $default_hms;
    print sprintf("%04d-%02d-%02d %s\n", $y, $m, $d, $hms);
} elsif ($ts =~ /^(\d{1,2})-([A-Za-z]{3})-(\d{2,4})(?:[ T](\d{2}):(\d{2})(?::(\d{2}))?)?$/) {
    my ($d,$ms,$y) = ($1,uc($2),$3);
    my $m = $M{$ms};
    if (defined $m) {
        $y += 2000 if length($y) == 2;
        my $hms = defined($4) ? sprintf("%02d:%02d:%02d", $4, $5, defined($6)?$6:0) : $default_hms;
        print sprintf("%04d-%02d-%02d %s\n", $y, $m, $d, $hms);
    } else {
        print "$ts\n";
    }
} else {
    print "$ts\n";
}
EOF_PERL_TS

# Native AIX Perl Lag Episode Detector (v10.10)
# - Per-Replicat 90-min episode clustering (never mixes distinct Replicats!)
# - Timezone-aware ABEND / RESTART matching (explicit EST + automatic UTC->EST fallback for naive logs)
# - Mid-episode ABEND splitting (separates pre-ABEND active lag from ABEND downtime + post-restart lag)
# - Mid-episode Read_Lag / wall-clock silence fallback when logs are unavailable
cat << 'EOF_PERL_EP' > "${WORKDIR}/detect_lag_episodes.pl"
use strict;
use warnings;
use Time::Local qw(timegm);

my ($input_tsv, $abend_tsv) = @ARGV;
my $episode_gap_sec = 5400; # 90-minute quiet gap separates distinct lag events
my %MON_NUM = (
    JAN => 1, FEB => 2, MAR => 3, APR => 4, MAY => 5, JUN => 6,
    JUL => 7, AUG => 8, SEP => 9, OCT => 10, NOV => 11, DEC => 12
);

sub pos_num {
    my ($v) = @_;
    return 0 unless defined $v;
    $v =~ s/^\s+//; $v =~ s/\s+$//; $v =~ s/^\./0./; $v =~ s/^-\./-0./;
    return ($v =~ /^-?[0-9]+(\.[0-9]+)?$/ && ($v + 0) > 0) ? ($v + 0) : 0;
}

sub nth_sunday_day {
    my ($year, $mon, $nth) = @_;
    my $ep1 = timegm(0, 0, 12, 1, $mon - 1, $year);
    my $wday = (gmtime($ep1))[6];
    my $first_sun = ($wday == 0) ? 1 : (8 - $wday);
    return $first_sun + 7 * ($nth - 1);
}

sub eastern_offset_sec_for_utc {
    my ($utc_ep) = @_;
    my ($y) = (gmtime($utc_ep))[5];
    $y += 1900;
    my $dst_start_utc = timegm(0, 0, 7, nth_sunday_day($y, 3, 2), 2, $y);
    my $dst_end_utc   = timegm(0, 0, 6, nth_sunday_day($y, 11, 1), 10, $y);
    return ($utc_ep >= $dst_start_utc && $utc_ep < $dst_end_utc) ? -14400 : -18000;
}

sub parse_ts_sec {
    my ($ts) = @_;
    return undef unless defined $ts;
    $ts =~ s/^\s+//;
    $ts =~ s/\s+$//;
    if ($ts =~ /^(\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2})(?::(\d{2}))?/) {
        my ($y, $m, $d, $h, $mi, $s) = ($1, $2, $3, $4, $5, defined($6) ? $6 : 0);
        return eval { timegm($s, $mi, $h, $d, $m - 1, $y) };
    }
    if ($ts =~ /^(\d{1,2})-([A-Za-z]{3})-(\d{2,4})[ T](\d{2}):(\d{2})(?::(\d{2}))?/) {
        my ($d, $ms, $y, $h, $mi, $s) = ($1, uc($2), $3, $4, $5, defined($6) ? $6 : 0);
        my $m = $MON_NUM{$ms};
        return undef unless defined $m;
        $y += 2000 if length($y) == 2;
        return eval { timegm($s, $mi, $h, $d, $m - 1, $y) };
    }
    return undef;
}

sub epoch_to_iso {
    my ($ep) = @_;
    my ($s, $mi, $h, $d, $m, $y) = gmtime($ep);
    return sprintf("%04d-%02d-%02d %02d:%02d:%02d", $y + 1900, $m + 1, $d, $h, $mi, $s);
}

sub compact_ts {
    my ($ts) = @_;
    return "N/A" unless defined($ts) && $ts ne "";
    (my $s = $ts) =~ s/\.\d+$//;
    $s =~ s/^(\d{1,2}-[A-Za-z]{3})-\d{2,4}(\s+\d{2}:\d{2}:\d{2})/$1$2/;
    return $s;
}

sub fmt_hms {
    my ($sec) = @_;
    $sec = 0 if !defined($sec) || $sec < 0;
    my $s = int($sec + 0.5);
    return sprintf("%02d:%02d:%02d", int($s / 3600), int(($s % 3600) / 60), $s % 60);
}

sub build_ep_from_recs {
    my ($recs_ref) = @_;
    my @rs = sort { $a->{ep} <=> $b->{ep} } @$recs_ref;
    my $first = $rs[0];
    my $e = {
        recs           => \@rs,
        start_ep       => $first->{ep},
        start_ts       => $first->{ts},
        start_lag      => $first->{lag},
        start_ext_lag  => $first->{ext_lag},
        start_dp_lag   => $first->{dp_lag},
        start_read_lag => $first->{read_lag},
        start_app_lag  => $first->{app_lag},
        end_ep         => $first->{ep},
        end_ts         => $first->{ts},
        end_lag        => $first->{lag},
        peak_lag       => $first->{lag},
        peak_ext_nm    => $first->{ext_nm},
        peak_dp_nm     => $first->{dp_nm},
        peak_rep_nm    => $first->{rep_nm},
        sum_ext        => 0,
        sum_dp         => 0,
        sum_read       => 0,
        sum_app        => 0,
        sum_rep        => 0,
        max_ext        => 0,
        max_dp         => 0,
        max_rep        => 0,
        cnt            => 0,
    };
    for my $r (@rs) {
        $e->{cnt}++;
        $e->{end_ep}    = $r->{ep};
        $e->{end_ts}    = $r->{ts};
        $e->{end_lag}   = $r->{lag};
        $e->{peak_lag}  = $r->{lag} if $r->{lag} > $e->{peak_lag};
        $e->{sum_ext}  += $r->{ext_lag};
        $e->{sum_dp}   += $r->{dp_lag};
        $e->{sum_read} += $r->{read_lag};
        $e->{sum_app}  += $r->{app_lag};
        $e->{sum_rep}  += $r->{rep_lag};
        if ($r->{ext_lag} > $e->{max_ext}) { $e->{max_ext} = $r->{ext_lag}; $e->{peak_ext_nm} = $r->{ext_nm}; }
        if ($r->{dp_lag}  > $e->{max_dp})  { $e->{max_dp}  = $r->{dp_lag};  $e->{peak_dp_nm}  = $r->{dp_nm};  }
        if ($r->{rep_lag} > $e->{max_rep}) { $e->{max_rep} = $r->{rep_lag}; $e->{peak_rep_nm} = $r->{rep_nm}; }
    }
    return $e;
}

open(my $fh, '<', $input_tsv) or exit 0;
my %recs_by_rep;
while (my $line = <$fh>) {
    $line =~ s/\r?\n$//;
    next if $line =~ /^\s*$/;
    my @c = split(/\|/, $line, -1);
    next if scalar(@c) < 10;
    for my $v (@c) { $v =~ s/^\s+//; $v =~ s/\s+$//; }
    my $ep = parse_ts_sec($c[0]);
    next unless defined $ep;
    my $ext_nm   = ($c[1] ne '') ? $c[1] : '(UNKNOWN_EXT)';
    my $ext_lag  = pos_num($c[2]);
    my $dp_nm    = ($c[3] ne '') ? $c[3] : '(UNKNOWN_DP)';
    my $dp_lag   = pos_num($c[4]);
    my $rep_nm   = ($c[5] ne '') ? $c[5] : '(UNKNOWN_REP)';
    my $read_lag = pos_num($c[6]);
    my $app_lag  = pos_num($c[7]);
    my $rep_lag  = $read_lag + $app_lag;
    my $tot_lag  = pos_num($c[8]);
    my $rec = {
        ep => $ep, ts => $c[0], lag => $tot_lag,
        recv_ep => int($ep + $tot_lag + 0.5),
        read_ep => int($ep + $ext_lag + $dp_lag + $read_lag + 0.5),
        ext_nm => $ext_nm, ext_lag => $ext_lag,
        dp_nm  => $dp_nm,  dp_lag  => $dp_lag,
        rep_nm => $rep_nm, read_lag => $read_lag, app_lag => $app_lag, rep_lag => $rep_lag,
    };
    push @{ $recs_by_rep{ uc($rep_nm) } }, $rec;
}
close($fh);

my @abends;
if (defined($abend_tsv) && $abend_tsv ne "" && -s $abend_tsv) {
    if (open(my $afh, '<', $abend_tsv)) {
        while (my $line = <$afh>) {
            $line =~ s/\r?\n$//;
            next if $line =~ /^\s*$/;
            my @c = split(/\|/, $line, -1);
            next if scalar(@c) < 8;
            my $dep = parse_ts_sec($c[2]);
            my $uep = ($c[3] ne "" && $c[3] ne "STILL_DOWN") ? parse_ts_sec($c[3]) : undef;
            next unless defined $dep;
            my $tzk = (defined($c[8]) && $c[8] ne "") ? $c[8] : "NAIVE";
            push @abends, {
                rep => uc($c[0]), ev_type => $c[1], down_iso => $c[2], up_iso => $c[3],
                down_ep => $dep, up_ep => $uep, down_sec => ($c[4] =~ /^[0-9.]+$/ ? $c[4] + 0 : 0),
                down_hms => $c[5], err_code => $c[6], err_msg => $c[7], tz_known => $tzk,
            };
        }
        close($afh);
    }
}

# Build initial episodes PER REPLICAT so ALL queries never mix Replicats
my @raw_eps;
for my $rep_key (sort keys %recs_by_rep) {
    my @rs = sort { $a->{ep} <=> $b->{ep} } @{ $recs_by_rep{$rep_key} };
    my @chunk;
    for my $r (@rs) {
        if (@chunk && ($r->{ep} - $chunk[-1]{ep}) > $episode_gap_sec) {
            push @raw_eps, build_ep_from_recs(\@chunk);
            @chunk = ();
        }
        push @chunk, $r;
    }
    push @raw_eps, build_ep_from_recs(\@chunk) if @chunk;
}

# Match ABEND / RESTART against an episode (with NAIVE UTC->EST fallback + mid-episode split support)
sub match_abend_to_ep {
    my ($e, $cname) = @_;
    my @recs = @{ $e->{recs} };
    my $apply_end_ep = $recs[-1]{recv_ep};

    # Try shift=0 (raw EST) first, then UTC->EST shift ONLY for NAIVE events
    for my $pass (0, 1) {
        my ($best_ab, $best_rst);
        for my $ab (@abends) {
            next if $ab->{rep} ne "" && $ab->{rep} ne uc($cname);
            next if $pass == 1 && $ab->{tz_known} eq "EXPLICIT_EST";

            my $sh = ($pass == 1) ? eastern_offset_sec_for_utc($ab->{down_ep}) : 0;
            my $d_ep = $ab->{down_ep} + $sh;
            my $u_ep = defined($ab->{up_ep}) ? ($ab->{up_ep} + $sh) : undef;

            if ($ab->{ev_type} eq "ABEND" || $ab->{ev_type} eq "STOP") {
                my $ab_end = defined($u_ep) ? $u_ep : ($apply_end_ep + 3600);
                # Find records affected by this outage (created during outage or applied >= up_ep)
                my @aff = grep {
                    ($_->{ep} <= $ab_end + 900 && $_->{recv_ep} >= $d_ep - 300)
                    && (!defined($u_ep) || $_->{recv_ep} >= $u_ep - 300 || $_->{ep} >= $d_ep - 300)
                } @recs;
                if (@aff) {
                    $best_ab = {
                        ab => $ab, down_ep => $d_ep, up_ep => $u_ep,
                        shifted => $pass, split_idx => undef,
                    };
                    # Check if earlier records in same episode finished BEFORE this ABEND started!
                    my $sidx = 0;
                    for my $i (0 .. $#recs) {
                        if ($recs[$i]{recv_ep} >= $d_ep - 120 && (!defined($u_ep) || $recs[$i]{recv_ep} >= $u_ep - 300)) {
                            $sidx = $i;
                            last;
                        }
                    }
                    $best_ab->{split_idx} = $sidx if $sidx > 0 && $recs[$sidx - 1]{recv_ep} < $d_ep - 300;
                    return ("ABEND", $best_ab);
                }
            } elsif ($ab->{ev_type} eq "RESTART" && defined($u_ep)) {
                # Exact physical signature: heartbeat(s) created BEFORE restart (ep < u_ep - 60)
                # and received/applied AT OR AFTER restart (recv_ep >= u_ep - 300) with lag >= 1800s!
                my $first_aff;
                for my $i (0 .. $#recs) {
                    my $r = $recs[$i];
                    if ($r->{ep} < ($u_ep - 60) && $r->{recv_ep} >= ($u_ep - 300) && $r->{lag} >= 1800) {
                        $first_aff = $i;
                        last;
                    }
                }
                if (defined $first_aff) {
                    $best_rst = {
                        ab => $ab, up_ep => $u_ep, shifted => $pass,
                        split_idx => ($first_aff > 0 && $recs[$first_aff - 1]{recv_ep} < ($u_ep - 1800)) ? $first_aff : undef,
                    };
                    return ("RESTART", $best_rst) if $pass == 0;
                }
            }
        }
        return ("RESTART", $best_rst) if defined $best_rst;
    }
    return ("NONE", undef);
}

# Detect mid-episode log-less ABEND jump (wall-clock apply silence >= 30m + Read_Lag >= 30m)
sub find_mid_episode_jump {
    my ($e) = @_;
    my @recs = @{ $e->{recs} };
    for my $i (1 .. $#recs) {
        my $gap_recv = $recs[$i]{recv_ep} - $recs[$i - 1]{recv_ep};
        my $r_pct = ($recs[$i]{lag} > 0) ? (($recs[$i]{read_lag} / $recs[$i]{lag}) * 100) : 0;
        if ($gap_recv >= 1800 && $recs[$i]{read_lag} >= 1800 && $r_pct >= 50) {
            return $i;
        }
    }
    return undef;
}

# Split any episode that has pre-ABEND active lag followed by a mid-episode ABEND
my @eps;
for my $e (@raw_eps) {
    my $sum = $e->{sum_ext} + $e->{sum_dp} + $e->{sum_rep};
    if ($e->{sum_rep} > $e->{sum_ext} && $e->{sum_rep} > $e->{sum_dp}) {
        my ($mkind, $mdata) = match_abend_to_ep($e, $e->{peak_rep_nm});
        my $sidx = (defined($mdata) && defined($mdata->{split_idx})) ? $mdata->{split_idx} : undef;
        if (defined($sidx) && $sidx > 0 && $sidx < scalar(@{ $e->{recs} })) {
            my @pre  = @{ $e->{recs} }[0 .. $sidx - 1];
            my @post = @{ $e->{recs} }[$sidx .. $#{ $e->{recs} }];
            push @eps, build_ep_from_recs(\@pre), build_ep_from_recs(\@post);
            next;
        }
    }
    push @eps, $e;
}

@eps = sort { ($a->{start_ep} <=> $b->{start_ep}) || (uc($a->{peak_rep_nm}) cmp uc($b->{peak_rep_nm})) } @eps;

my @classified;
my %ab_seen_idx;
for my $e (@eps) {
    my $sum = $e->{sum_ext} + $e->{sum_dp} + $e->{sum_rep};
    my ($stage, $cname, $clbl, $pct, $ab_info) = ("", "", "", "0.0", "");
    my ($ab_key, $ab_s_iso, $ab_e_iso, $ab_dur_hms, $proc_win) = ("", "", "", "", "");

    if ($e->{sum_ext} >= $e->{sum_dp} && $e->{sum_ext} >= $e->{sum_rep} && $e->{sum_ext} > 0) {
        $stage = "EXTRACT";  $cname = $e->{peak_ext_nm}; $clbl = "Extract: $cname";
        $pct   = ($sum > 0) ? sprintf("%.1f", ($e->{sum_ext} / $sum) * 100) : "100.0";
    } elsif ($e->{sum_dp} >= $e->{sum_ext} && $e->{sum_dp} >= $e->{sum_rep} && $e->{sum_dp} > 0) {
        $stage = "DATAPUMP"; $cname = $e->{peak_dp_nm};  $clbl = "DataPump: $cname";
        $pct   = ($sum > 0) ? sprintf("%.1f", ($e->{sum_dp} / $sum) * 100) : "100.0";
    } else {
        $stage = "REPLICAT"; $cname = $e->{peak_rep_nm}; $clbl = "Big Txn / Heavy DML: $cname";
        $pct   = ($sum > 0) ? sprintf("%.1f", ($e->{sum_rep} / $sum) * 100) : "0.0";

        my $first_read_ep  = $e->{recs}[0]{read_ep};
        my $apply_start_ep = $e->{recs}[0]{recv_ep};
        my $apply_end_ep   = $e->{recs}[-1]{recv_ep};
        my $read_pct       = ($e->{sum_rep} > 0) ? (($e->{sum_read} / $e->{sum_rep}) * 100) : 0;
        my $first_read_pct = ($e->{start_lag} > 0) ? (($e->{start_read_lag} / $e->{start_lag}) * 100) : 0;

        my ($mkind, $mdata) = match_abend_to_ep($e, $cname);

        if ($mkind eq "ABEND") {
            my $ab = $mdata->{ab};
            my $d_ep = $mdata->{down_ep};
            my $u_ep = defined($mdata->{up_ep}) ? $mdata->{up_ep} : $first_read_ep;
            $u_ep = $d_ep + 60 if $u_ep <= $d_ep;
            my $dur  = $u_ep - $d_ep;
            my $tz_tag = $mdata->{shifted} ? " [UTC->EST]" : "";
            $stage      = "REPLICAT_ABEND";
            $clbl       = "ABEND/Outage: $cname";
            $ab_s_iso   = epoch_to_iso($d_ep);
            $ab_e_iso   = defined($mdata->{up_ep}) ? epoch_to_iso($u_ep) : "STILL_DOWN";
            $ab_dur_hms = fmt_hms($dur);
            $proc_win   = epoch_to_iso($apply_start_ep) . " -> " . epoch_to_iso($apply_end_ep);
            $ab_key     = uc($cname) . "|" . $ab_s_iso . "|" . $ab_e_iso;
            my $err_part = ($ab->{err_code} ne "") ? " [$ab->{err_code}: $ab->{err_msg}]" : "";
            $ab_info = "Caused by Replicat $ab->{ev_type} (NOT a big transaction): $cname ABEND $ab_s_iso -> Started $ab_e_iso$tz_tag (Downtime: $ab_dur_hms); Post-restart lag processed $proc_win$err_part. Run Option [13] for full ABEND logs.";
        } elsif ($mkind eq "RESTART") {
            my $u_ep = $mdata->{up_ep};
            my $d_ep = $e->{start_ep};
            my $dur  = ($u_ep > $d_ep) ? ($u_ep - $d_ep) : $e->{start_lag};
            my $tz_tag = $mdata->{shifted} ? " [UTC->EST]" : "";
            $stage      = "REPLICAT_ABEND";
            $clbl       = "ABEND/Restart: $cname";
            $ab_s_iso   = epoch_to_iso($d_ep);
            $ab_e_iso   = epoch_to_iso($u_ep);
            $ab_dur_hms = fmt_hms($dur);
            $proc_win   = epoch_to_iso($apply_start_ep) . " -> " . epoch_to_iso($apply_end_ep);
            $ab_key     = uc($cname) . "|RST|" . $ab_e_iso;
            $ab_info = "Caused by Replicat ABEND/Restart (NOT a big transaction): $cname down ~${ab_s_iso} -> Started ${ab_e_iso}${tz_tag} (Downtime: ~${ab_dur_hms}); Post-restart lag processed $proc_win. Run Option [13] for exact ABEND error in rolled report / ggserr.log.";
        }
        # Strict log-only ABEND policy (v10.26): NEVER infer PROBABLE ABEND from Replicat_Read_Lag!
    }

    my $ep_max_recv = $e->{end_ep};
    for my $rr (@{ $e->{recs} }) {
        $ep_max_recv = $rr->{recv_ep} if defined($rr->{recv_ep}) && $rr->{recv_ep} > $ep_max_recv;
    }

    if ($ab_key ne "" && exists $ab_seen_idx{$ab_key}) {
        my $p = $classified[ $ab_seen_idx{$ab_key} ];
        $p->{end_ep}   = $e->{end_ep}   if $e->{end_ep}   > $p->{end_ep};
        $p->{end_ts}   = $e->{end_ts}   if $e->{end_ep}   >= $p->{end_ep};
        $p->{cnt}     += $e->{cnt};
        $p->{peak_lag} = $e->{peak_lag} if $e->{peak_lag} > $p->{peak_lag};
        $p->{max_ext}  = $e->{max_ext}  if $e->{max_ext}  > $p->{max_ext};
        $p->{max_rep}  = $e->{max_rep}  if $e->{max_rep}  > $p->{max_rep};
        if ($ep_max_recv > $p->{last_recv_ep}) {
            $p->{last_recv_ep} = $ep_max_recv;
            $p->{proc_win} = epoch_to_iso($p->{first_recv_ep}) . " -> " . epoch_to_iso($p->{last_recv_ep});
        }
        next;
    }

    $ab_seen_idx{$ab_key} = scalar(@classified) if $ab_key ne "";
    push @classified, {
        first_recv_ep => $e->{recs}[0]{recv_ep}, last_recv_ep => $ep_max_recv,
        start_ep => $e->{start_ep}, end_ep => $e->{end_ep},
        start_ts => $e->{start_ts}, end_ts => $e->{end_ts},
        peak_lag => $e->{peak_lag}, clbl   => $clbl,
        cnt      => $e->{cnt},      stage  => $stage,
        cname    => $cname,         pct    => $pct,
        max_ext  => $e->{max_ext},  max_rep => $e->{max_rep},
        ab_info  => $ab_info,       ab_key  => $ab_key,
        ab_s_iso => $ab_s_iso,      ab_e_iso => $ab_e_iso,
        ab_dur   => $ab_dur_hms,    proc_win => $proc_win,
    };
}

my $n_ep = 1;
for my $c (@classified) {
    my $span = $c->{end_ep} - $c->{start_ep};
    my $apply_end_ep = ($c->{last_recv_ep} && $c->{last_recv_ep} > $c->{end_ep}) ? $c->{last_recv_ep} : $c->{end_ep};
    print join("|",
        "L$n_ep",
        epoch_to_iso($c->{start_ep}),
        epoch_to_iso($c->{end_ep}),
        compact_ts($c->{start_ts}),
        compact_ts($c->{end_ts}),
        sprintf("%.2f", $c->{peak_lag}),
        fmt_hms($c->{peak_lag}),
        $c->{clbl},
        fmt_hms($span),
        $c->{cnt},
        $c->{stage},
        $c->{cname},
        $c->{pct},
        sprintf("%.0f", $c->{max_ext}),
        sprintf("%.0f", $c->{max_rep}),
        $c->{ab_info},
        $c->{ab_s_iso},
        $c->{ab_e_iso},
        $c->{ab_dur},
        $c->{proc_win},
        epoch_to_iso($apply_end_ep)
    ) . "\n";
    $n_ep++;
}
EOF_PERL_EP

# AWK formatter for displaying Per-Lag-Event (L1, L2, ...) Root Cause & Top 3 AWR DELETE/UPDATE SQL
cat << 'EOF_AWK' > "${WORKDIR}/awr_top3_display.awk"
BEGIN {
    FS = "|"
    ep_cnt = 0
    note_msg = ""
}
FILENAME == ep_file {
    if (NF >= 15) {
        ep_cnt++
        ep_order[ep_cnt] = $1
        ep_win[$1]   = $4 " -> " $5
        ep_pk[$1]    = $6
        ep_hms[$1]   = $7
        ep_clbl[$1]  = $8
        ep_span[$1]  = $9
        ep_stage[$1] = $11
        ep_cname[$1] = $12
        ep_pct[$1]   = $13
        ep_mext[$1]  = $14
        ep_mrep[$1]  = $15
        ep_aend[$1]  = (NF >= 21 && $21 != "") ? $21 : $3
    }
    next
}
/^AWR_NOTE\|/ {
    note_msg = $2
    next
}
/^EP_NOTE\|/ {
    ep_note[$2] = $3
    next
}
NF >= 11 {
    elbl = $1; gsub(/^[ \t]+|[ \t]+$/, "", elbl)
    rcnt[elbl]++
    k = elbl SUBSEP rcnt[elbl]
    rk[k]   = $2; gsub(/^[ \t]+|[ \t]+$/, "", rk[k])
    sid[k]  = $3; gsub(/^[ \t]+|[ \t]+$/, "", sid[k])
    op[k]   = $4; gsub(/^[ \t]+|[ \t]+$/, "", op[k])
    tbl[k]  = $5; gsub(/^[ \t]+|[ \t]+$/, "", tbl[k])
    el[k]   = $6; gsub(/^[ \t]+|[ \t]+$/, "", el[k])
    ex[k]   = $7; gsub(/^[ \t]+|[ \t]+$/, "", ex[k])
    am[k]   = $8; gsub(/^[ \t]+|[ \t]+$/, "", am[k])
    rp[k]   = $9; gsub(/^[ \t]+|[ \t]+$/, "", rp[k])
    sql[k]  = $11; gsub(/^[ \t]+|[ \t]+$/, "", sql[k])
    msrc[k] = (NF >= 12 && $12 != "") ? $12 : "AWR"
    mrep[k] = (NF >= 13 && $13 != "") ? $13 : "N/A"
    gsub(/^[ \t]+|[ \t]+$/, "", msrc[k])
    gsub(/^[ \t]+|[ \t]+$/, "", mrep[k])
    if (tbl[k] == "" || tbl[k] == "." || tbl[k] == "N/A") tbl[k] = "(See SQL Text)"
}
END {
    if (ep_cnt == 0) {
        if (note_msg != "") print "    [INFO] " note_msg
        else print "    (No lag episodes detected.)"
        exit
    }
    for (i = 1; i <= ep_cnt; i++) {
        e = ep_order[i]
        printf "  --- %s | Cause: %s (%s%%) | HB Window: %s | Apply End: %s | Peak: %ss (%s) ---\n", e, ep_clbl[e], ep_pct[e], ep_win[e], ep_aend[e], ep_pk[e], ep_hms[e]
        if (ep_stage[e] == "EXTRACT" || ep_stage[e] == "DATAPUMP" || ep_stage[e] == "REPLICAT_ABEND") {
            if (e in ep_note) {
                print "      [ROOT CAUSE] " ep_note[e]
            } else {
                printf "      [ROOT CAUSE] Originated at %s (%s%% of Total Lag; Max Extract=%ss vs Max Replicat=%ss). Target Replicat NOT responsible.\n", ep_clbl[e], ep_pct[e], ep_mext[e], ep_mrep[e]
            }
        } else {
            if (note_msg != "") {
                print "      [INFO] " note_msg
            } else if (rcnt[e] + 0 == 0) {
                print "      (No DELETE/UPDATE SQL found in Target ASH or AWR for " e " extended apply window.)"
            } else {
                printf "      %-4s %-13s %-6s %-28s %-20s %-18s %9s %8s %10s %8s\n", "RANK", "SQL_ID", "OP", "TABLE INVOLVED", "MAPPED REPLICAT(S)", "SOURCE", "ELAP(s)", "EXECS", "ROWS_PROC", "ROWS/s"
                printf "      %-4s %-13s %-6s %-28s %-20s %-18s %9s %8s %10s %8s\n", "----", "-------------", "------", "----------------------------", "--------------------", "------------------", "---------", "--------", "----------", "--------"
                for (j = 1; j <= rcnt[e]; j++) {
                    k = e SUBSEP j
                    rps = ((el[k]+0) > 0) ? ((rp[k]+0) / (el[k]+0)) : 0
                    printf "      %-4s %-13s %-6s %-28s %-20s %-18s %9.2f %8.0f %10.0f %8.1f\n", rk[k], sid[k], op[k], substr(tbl[k],1,28), substr(mrep[k],1,20), substr(msrc[k],1,18), el[k]+0, ex[k]+0, rp[k]+0, rps
                    if (sql[k] != "") {
                        printf "           SQL: %s\n", substr(sql[k], 1, 160)
                    }
                }
            }
        }
    }
}
EOF_AWK

# Native AIX Perl: Replicat Table Ownership & ASH/AWR SQL Attribution Engine (v10.26)
# Parses all Replicat MAP / TARGET / MAPEXCLUDE rules from prod_replicat_params.cfg
# and resolves every DELETE/UPDATE SQL_ID & OWNER.TABLE to ALL owning Replicat(s).
# Supports:
#   - Mode EPISODES (Option 11): ASH-first per episode -> AWR fallback if ASH has 0 rows
#   - Mode WINDOW   (Option 12): Specific Time-Window Pinpoint across 1 or ALL Replicats
cat << 'EOF_PERL_ATTR' > "${WORKDIR}/attribute_dml_replicats.pl"
use strict;
use warnings;

my ($mode, $prod_prm_file, $ctx_arg, $ash_file, $awr_file, $out_file, $top_n) = @ARGV;
$mode  = uc($mode || "EPISODES");
$top_n = (defined($top_n) && $top_n =~ /^\d+$/ && $top_n > 0) ? ($top_n + 0) : 3;

sub trim {
    my ($s) = @_;
    return "" unless defined $s;
    $s =~ s/^\s+//; $s =~ s/\s+$//;
    return $s;
}

sub norm_num {
    my ($v) = @_;
    return "0" unless defined $v;
    $v =~ s/^\s+//; $v =~ s/\s+$//; $v =~ s/^\./0./; $v =~ s/^-\./-0./;
    return ($v =~ /^-?[0-9]+(?:\.[0-9]+)?$/) ? $v : "0";
}

sub clean_obj_spec {
    my ($spec) = @_;
    $spec = uc(trim($spec));
    $spec =~ s/"//g;
    $spec =~ s/[,;]+$//;
    # Strip optional 3-part catalog prefix (PDB.OWNER.TABLE -> OWNER.TABLE)
    my @parts = split(/\./, $spec);
    if (scalar(@parts) >= 3) {
        return $parts[-2] . "." . $parts[-1];
    }
    return $spec;
}

sub ogg_pat_to_regex {
    my ($pat) = @_;
    my $re = quotemeta(uc($pat));
    $re =~ s/\\\*/.*/g;
    $re =~ s/\\\?/./g;
    return qr/^$re$/i;
}

sub extract_table_from_sql {
    my ($sql) = @_;
    return "" unless defined $sql;
    my $s = $sql;
    $s =~ s|/\*.*?\*/| |gs;
    $s =~ s/\s+/ /g;
    if ($s =~ /\bUPDATE\s+(?:ONLY\s*\(\s*)?("?[A-Za-z0-9_\$#]+"?(?:\s*\.\s*"?[A-Za-z0-9_\$#]+"?)?)/i) {
        my $t = $1; $t =~ s/["\s]//g; return uc($t);
    }
    if ($s =~ /\bDELETE\s+(?:FROM\s+)?(?:ONLY\s*\(\s*)?("?[A-Za-z0-9_\$#]+"?(?:\s*\.\s*"?[A-Za-z0-9_\$#]+"?)?)/i) {
        my $t = $1; $t =~ s/["\s]//g; return uc($t);
    }
    return "";
}

# ==============================================================================
# 1. PARSE ALL REPLICAT MAP & MAPEXCLUDE DEFINITIONS FROM prod_replicat_params.cfg
# ==============================================================================
my %rep_rules;   # $rep => { exact => { 'OWNER.TBL' => 1 }, wild => [ $re, ... ], excl => [ $re, ... ] }
my @rep_order;
my $loaded_reps = 0;

if (defined($prod_prm_file) && -s $prod_prm_file && open(my $pfh, '<', $prod_prm_file)) {
    my $cur_rep = "";
    my %seen_r;
    my $buf = "";

    my $flush_stmt = sub {
        my ($rep, $stmt) = @_;
        return if $rep eq "" || $stmt eq "";
        $stmt = trim($stmt);
        $stmt =~ s/;\s*$//;
        if ($stmt =~ /^MAPEXCLUDE\s+([^\s,;]+)/i) {
            my $pat = clean_obj_spec($1);
            push @{ $rep_rules{$rep}{excl} }, ogg_pat_to_regex($pat) if $pat ne "";
            return;
        }
        if ($stmt =~ /^MAP\s+([^\s,;]+)(.*)$/i) {
            my ($src_raw, $rest) = ($1, $2);
            my @specs = (clean_obj_spec($src_raw));
            if ($rest =~ /\bTARGET\s+([^\s,;]+)/i) {
                my $tgt_spec = clean_obj_spec($1);
                push @specs, $tgt_spec if $tgt_spec ne "" && $tgt_spec ne $specs[0];
            }
            for my $sp (@specs) {
                next if $sp eq "";
                if ($sp =~ /[\*\?]/) {
                    push @{ $rep_rules{$rep}{wild} }, ogg_pat_to_regex($sp);
                } else {
                    $rep_rules{$rep}{exact}{$sp} = 1;
                }
            }
            return;
        }
    };

    while (my $raw = <$pfh>) {
        my $l = $raw;
        $l =~ s/\r?\n$//;
        $l =~ s/^OGG \([^)]+\)\s+\d+>\s*//;
        $l =~ s/--.*$//;
        $l = trim($l);
        next if $l eq "" || $l =~ /^#/;

        if ($l =~ /^\[([A-Za-z0-9_\$#]+)\]$/) {
            $flush_stmt->($cur_rep, $buf) if $buf ne "";
            $buf = "";
            $cur_rep = uc($1);
            if (!$seen_r{$cur_rep}++) {
                push @rep_order, $cur_rep;
                $rep_rules{$cur_rep} = { exact => {}, wild => [], excl => [] };
            }
            next;
        }
        if ($l =~ /^REPLICAT\s+([A-Za-z0-9_\$#]+)\b/i) {
            $flush_stmt->($cur_rep, $buf) if $buf ne "";
            $buf = "";
            $cur_rep = uc($1);
            if (!$seen_r{$cur_rep}++) {
                push @rep_order, $cur_rep;
                $rep_rules{$cur_rep} = { exact => {}, wild => [], excl => [] };
            }
            next;
        }
        next if $cur_rep eq "";

        if ($buf ne "") { $buf .= " " . $l; }
        else            { $buf = $l; }

        next if $buf =~ s/\s*&\s*$//;
        my $open_p  = () = ($buf =~ /\(/g);
        my $close_p = () = ($buf =~ /\)/g);
        next if $open_p > $close_p;
        next if $buf =~ /^(?:MAP|MAPEXCLUDE)\b/i && $buf !~ /;\s*$/;

        $flush_stmt->($cur_rep, $buf);
        $buf = "";
    }
    $flush_stmt->($cur_rep, $buf) if $buf ne "";
    close($pfh);
    $loaded_reps = scalar(@rep_order);
}

# Resolve an OWNER.TABLE to ALL owning Replicat(s) from prod_replicat_params.cfg
# Returns: (\@exact_reps, \@wild_reps)
sub resolve_table_owners {
    my ($tbl_full, $schema_hint) = @_;
    return ([], []) if $loaded_reps == 0 || !defined($tbl_full) || $tbl_full eq "" || $tbl_full eq "N/A" || $tbl_full =~ /^\(/;
    my $t = uc(trim($tbl_full));
    $t =~ s/"//g;
    if ($t !~ /\./ && defined($schema_hint) && $schema_hint ne "") {
        $t = uc($schema_hint) . "." . $t;
    }
    my $tbl_only = ($t =~ /^[^.]+\.(.+)$/) ? $1 : $t;

    my (@exact_hits, @wild_hits);
    for my $rep (@rep_order) {
        my $rr = $rep_rules{$rep};
        # Evaluate MAPEXCLUDE first (just like GoldenGate!)
        my $excluded = 0;
        for my $ex_re (@{ $rr->{excl} }) {
            if ($t =~ $ex_re || $tbl_only =~ $ex_re) {
                $excluded = 1;
                last;
            }
        }
        next if $excluded;

        if ($rr->{exact}{$t} || $rr->{exact}{$tbl_only}) {
            push @exact_hits, $rep;
            next;
        }
        for my $w_re (@{ $rr->{wild} }) {
            if ($t =~ $w_re || $tbl_only =~ $w_re) {
                push @wild_hits, $rep;
                last;
            }
        }
    }
    return (\@exact_hits, \@wild_hits);
}

# Extract explicit OGG$<REP> name from ASH module/action/client_id tag if present
sub extract_ash_rep {
    my ($tag) = @_;
    return "" unless defined $tag;
    if ($tag =~ /OGG\$([A-Za-z0-9_#]+)/i) {
        return uc($1);
    }
    return "";
}

# Read raw candidate SQL rows
# Format: EP_LBL|SRC_TAG|SQL_ID|OP_TYPE|TABLE_INVOLVED|ELAPSED_SEC|EXECS|AVG_MS|ROWS_PROC|PARSING_SCHEMA|SQL_SNIPPET|ASH_SESSION_TAG
sub read_raw_sql_psv {
    my ($file) = @_;
    my @out;
    return @out unless defined($file) && -s $file;
    open(my $fh, '<', $file) or return @out;
    while (my $line = <$fh>) {
        $line =~ s/\r?\n$//;
        next if $line =~ /^\s*$/ || $line =~ /^(ORA-|SP2-)/;
        next unless $line =~ /\|/;
        my @c = split(/\|/, $line, -1);
        next if scalar(@c) < 11;
        for my $i (0..11) {
            $c[$i] = "" unless defined $c[$i];
            $c[$i] =~ s/^\s+//;
            $c[$i] =~ s/\s+$//;
        }
        my $tbl = $c[4];
        if ($tbl eq "" || $tbl eq "." || $tbl eq "N/A") {
            my $pt = extract_table_from_sql($c[10]);
            $tbl = ($pt ne "") ? $pt : "N/A";
        }
        push @out, {
            ep_lbl   => $c[0],
            src_tag  => $c[1],
            sql_id   => $c[2],
            op_type  => uc($c[3]),
            table    => uc($tbl),
            elap_sec => norm_num($c[5]) + 0,
            execs    => norm_num($c[6]) + 0,
            avg_ms   => norm_num($c[7]) + 0,
            rows     => norm_num($c[8]) + 0,
            schema   => uc($c[9]),
            snippet  => $c[10],
            sess_tag => $c[11] || "",
        };
    }
    close($fh);
    return @out;
}

my @ash_rows = read_raw_sql_psv($ash_file);
my @awr_rows = read_raw_sql_psv($awr_file);

# Build episode -> expected Replicat map if EPISODES mode
my %ep_target_rep;
my @ep_list_order;
if ($mode eq "EPISODES" && defined($ctx_arg) && -s $ctx_arg && open(my $efh, '<', $ctx_arg)) {
    while (my $l = <$efh>) {
        $l =~ s/\r?\n$//;
        my @c = split(/\|/, $l, -1);
        next if scalar(@c) < 12;
        push @ep_list_order, $c[0];
        $ep_target_rep{$c[0]} = uc($c[11]);
    }
    close($efh);
} else {
    @ep_list_order = ("WIN");
    $ep_target_rep{"WIN"} = uc($ctx_arg || "ALL");
}

my %ash_by_ep;
for my $r (@ash_rows) { push @{ $ash_by_ep{$r->{ep_lbl}} }, $r; }
my %awr_by_ep;
for my $r (@awr_rows) { push @{ $awr_by_ep{$r->{ep_lbl}} }, $r; }

open(my $ofh, '>', $out_file) or die "Cannot write $out_file: $!\n";

for my $ep_lbl (@ep_list_order) {
    my $target_rep = $ep_target_rep{$ep_lbl} || "ALL";
    my $cands;
    my $used_source = "";

    if (exists $ash_by_ep{$ep_lbl} && scalar(@{ $ash_by_ep{$ep_lbl} }) > 0) {
        # Prefer ASH_EXACT rows if present; otherwise ASH_OGG
        my @exact = grep { $_->{src_tag} eq "ASH_EXACT" } @{ $ash_by_ep{$ep_lbl} };
        if (@exact) {
            $cands = \@exact;
            $used_source = "ASH_EXACT";
        } else {
            $cands = $ash_by_ep{$ep_lbl};
            $used_source = "ASH_OGG";
        }
    } elsif (exists $awr_by_ep{$ep_lbl} && scalar(@{ $awr_by_ep{$ep_lbl} }) > 0) {
        $cands = $awr_by_ep{$ep_lbl};
        $used_source = "AWR_FALLBACK";
    } else {
        next;
    }

    my @enriched;
    for my $r (@$cands) {
        # Strictly enforce DELETE & UPDATE only (never INSERT / MERGE)
        next unless $r->{op_type} eq "UPDATE" || $r->{op_type} eq "DELETE";

        my ($ex_ref, $wi_ref) = resolve_table_owners($r->{table}, $r->{schema});
        my $ash_rep = extract_ash_rep($r->{sess_tag});

        # Combine ALL responsible Replicats (ASH-confirmed first, then exact MAP, then wildcard MAP)
        my (@owners, %seen_o);
        if ($ash_rep ne "") {
            push @owners, $ash_rep unless $seen_o{$ash_rep}++;
        }
        for my $o (@$ex_ref, @$wi_ref) {
            push @owners, $o unless $seen_o{$o}++;
        }

        my $matches_target = 0;
        if ($target_rep ne "ALL" && $target_rep ne "") {
            $matches_target = 1 if $seen_o{$target_rep} || ($ash_rep eq $target_rep);
        }
        my $is_ogg_mapped = (scalar(@owners) > 0) ? 1 : 0;

        my $mapped_str;
        if (@owners) {
            # Put target_rep first in display if present
            if ($matches_target && $owners[0] ne $target_rep) {
                @owners = ($target_rep, grep { $_ ne $target_rep } @owners);
            }
            $mapped_str = join(", ", @owners);
        } elsif ($loaded_reps > 0) {
            $mapped_str = "UNMAPPED (Non-OGG)";
        } else {
            $mapped_str = ($ash_rep ne "") ? $ash_rep : ($target_rep ne "ALL" ? "$target_rep (Unverified)" : "N/A");
        }

        my $src_disp = $r->{src_tag};
        if ($used_source eq "ASH_EXACT") {
            $src_disp = ($ash_rep ne "") ? "ASH:OGG\$$ash_rep" : "ASH:EXACT";
        } elsif ($used_source eq "ASH_OGG") {
            $src_disp = ($loaded_reps > 0 && $is_ogg_mapped) ? "ASH:OGG+PRM" : "ASH:OGG";
        } else {
            $src_disp = ($loaded_reps > 0 && $is_ogg_mapped) ? "AWR+PRM" : "AWR_FALLBACK";
        }

        # Priority tier for ranking:
        #   3 = matches target Replicat (or ASH_EXACT)
        #   2 = mapped to any OGG Replicat in prod_replicat_params.cfg
        #   1 = unmapped / unknown
        my $prio = 1;
        if ($used_source eq "ASH_EXACT" || $matches_target) {
            $prio = 3;
        } elsif ($is_ogg_mapped) {
            $prio = 2;
        }

        push @enriched, {
            %$r,
            prio       => $prio,
            src_disp   => $src_disp,
            mapped_str => $mapped_str,
            is_mapped  => $is_ogg_mapped,
        };
    }

    # Deduplicate by sql_id keeping highest priority / highest elapsed
    @enriched = sort { ($b->{prio} <=> $a->{prio}) || ($b->{elap_sec} <=> $a->{elap_sec}) } @enriched;
    my (@dedup, %seen_sql);
    for my $e (@enriched) {
        next if $seen_sql{$e->{sql_id}}++;
        push @dedup, $e;
    }

    # If in WINDOW mode with ALL filter and we have mapped OGG tables, filter out unmapped noise when OGG hits exist
    if ($mode eq "WINDOW" && $loaded_reps > 0) {
        my @ogg_only = grep { $_->{is_mapped} || $_->{src_tag} =~ /^ASH_/ } @dedup;
        @dedup = @ogg_only if @ogg_only;
    }

    my $lim = (scalar(@dedup) > $top_n) ? ($top_n - 1) : $#dedup;
    for my $i (0 .. $lim) {
        my $e = $dedup[$i];
        my $rk = $i + 1;
        (my $snip = $e->{snippet}) =~ s/\|/ /g;
        print $ofh join("|",
            $ep_lbl,
            $rk,
            $e->{sql_id},
            $e->{op_type},
            $e->{table},
            sprintf("%.2f", $e->{elap_sec}),
            sprintf("%.0f", $e->{execs}),
            sprintf("%.2f", $e->{avg_ms}),
            sprintf("%.0f", $e->{rows}),
            $e->{schema},
            $snip,
            $e->{src_disp},
            $e->{mapped_str}
        ) . "\n";
    }
}

close($ofh);
exit 0;
EOF_PERL_ATTR


# Native AIX Perl: Parse Replicat & Peer Trail Positions + Checkpoint Catch-Up Verdict (Option 12)
cat << 'EOF_PERL_TRAIL' > "${WORKDIR}/parse_rep_trails.pl"
use strict;
use warnings;
use Time::Local qw(timelocal);

my ($raw_file, $target_rep, $out_peers, $out_chkpt) = @ARGV;
$target_rep = uc($target_rep || "");

sub hms_to_sec {
    my ($s) = @_;
    return 0 unless defined($s) && $s =~ /^(\d+):(\d{2}):(\d{2})/;
    return ($1 * 3600) + ($2 * 60) + $3;
}

sub fmt_hms {
    my ($sec) = @_;
    $sec = 0 if !defined($sec) || $sec < 0;
    my $s = int($sec + 0.5);
    return sprintf("%02d:%02d:%02d", int($s / 3600), int(($s % 3600) / 60), $s % 60);
}

sub parse_local_ts {
    my ($ts) = @_;
    return undef unless defined $ts;
    if ($ts =~ /^(\d{4})-(\d{2})-(\d{2})\s+(\d{2}):(\d{2})(?::(\d{2}))?/) {
        my ($y, $m, $d, $h, $mi, $s) = ($1, $2, $3, $4, $5, defined($6) ? $6 : 0);
        return eval { timelocal($s, $mi, $h, $d, $m - 1, $y) };
    }
    return undef;
}

open(my $fh, '<', $raw_file) or exit 0;
my %reps;
my @rep_order;
my $cur;

while (my $line = <$fh>) {
    $line =~ s/\r?\n$//;
    $line =~ s/^OGG \([^)]+\)\s+\d+>\s*//;

    if ($line =~ /^REPLICAT\s+([A-Za-z0-9_\$#]+)\s+.*Status\s+([A-Za-z]+)/i) {
        my ($rn, $st) = (uc($1), uc($2));
        if (!exists $reps{$rn}) {
            push @rep_order, $rn;
            $reps{$rn} = {
                name       => $rn,
                status     => $st,
                lag        => "N/A",
                since      => "N/A",
                trail_file => "N/A",
                prefix     => "N/A",
                seqno      => -1,
                rba        => "N/A",
                chkpt_ts   => "N/A",
                started    => "N/A",
            };
        } else {
            $reps{$rn}{status} = $st;
        }
        if ($line =~ /Last Started\s+(\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}(?::\d{2})?)/i) {
            $reps{$rn}{started} = $1;
        }
        $cur = $reps{$rn};
        next;
    }
    next unless defined $cur;

    if ($line =~ /Checkpoint Lag\s+(\d+:\d{2}:\d{2})/i) {
        $cur->{lag} = $1;
    }
    if ($line =~ /updated\s+(\d+:\d{2}:\d{2})\s+ago/i) {
        $cur->{since} = $1;
    } elsif ($line =~ /Time Since Chkpt\s+(\d+:\d{2}:\d{2})/i) {
        $cur->{since} = $1;
    }
    if ($line =~ /Log Read Checkpoint\s+File\s+(\S+)/i) {
        my $tf = $1;
        $cur->{trail_file} = $tf;
        if ($tf =~ /^(.*?)(\d+)$/) {
            $cur->{prefix} = $1;
            $cur->{seqno}  = $2 + 0;
        }
    }
    if ($line =~ /^\s*(\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2}(?:\.\d+)?)\s+RBA\s+(\d+)/i) {
        my ($cts, $rba) = ($1, $2);
        $cts =~ s/\.\d+$//;
        $cur->{chkpt_ts} = $cts;
        $cur->{rba}      = $rba;
    } elsif ($line =~ /^\s*First Record\s+RBA\s+(\d+)/i) {
        $cur->{chkpt_ts} = "First Record";
        $cur->{rba}      = $1;
    }
}
close($fh);

my $tgt = $reps{$target_rep};
my $tgt_prefix = (defined $tgt) ? $tgt->{prefix} : "N/A";
my ($peer_max_seq, $peer_max_rep, $scope_lbl) = (-1, "N/A", "Same Trail Prefix");

for my $rn (@rep_order) {
    my $r = $reps{$rn};
    next if $r->{seqno} < 0;
    if ($tgt_prefix ne "N/A" && $r->{prefix} eq $tgt_prefix) {
        if ($r->{seqno} > $peer_max_seq) {
            $peer_max_seq = $r->{seqno};
            $peer_max_rep = $rn;
        }
    }
}
if ($peer_max_seq < 0) {
    $scope_lbl = "All Deployment Replicats";
    for my $rn (@rep_order) {
        my $r = $reps{$rn};
        next if $r->{seqno} < 0;
        if ($r->{seqno} > $peer_max_seq) {
            $peer_max_seq = $r->{seqno};
            $peer_max_rep = $rn;
        }
    }
}

# Write 00_peer_trails.psv
open(my $pfh, '>', $out_peers) or die "Cannot write $out_peers: $!";
for my $rn (sort { ($reps{$b}{seqno} <=> $reps{$a}{seqno}) || ($a cmp $b) } @rep_order) {
    my $r = $reps{$rn};
    my $behind = ($peer_max_seq >= 0 && $r->{seqno} >= 0 && ($tgt_prefix eq "N/A" || $r->{prefix} eq $tgt_prefix))
        ? ($peer_max_seq - $r->{seqno}) : -1;
    my $behind_str = ($behind >= 0) ? $behind : "N/A";
    my $seq_str    = ($r->{seqno} >= 0) ? $r->{seqno} : "N/A";
    my $flag       = ($rn eq $target_rep) ? "TARGET" : "PEER";
    print $pfh join("|",
        $rn, $r->{status}, $r->{trail_file}, $seq_str, $r->{rba},
        $r->{chkpt_ts}, $r->{lag}, $r->{since}, $behind_str, $flag
    ) . "\n";
}
close($pfh);

# Write 00_chkpt_assessment.psv (18 cols: adds since_sec, true_lag_hms, frozen_chkpt_flag, started_after_chkpt)
open(my $cfh, '>', $out_chkpt) or die "Cannot write $out_chkpt: $!";
if (defined $tgt) {
    my $lag_s   = hms_to_sec($tgt->{lag});
    my $since_s = hms_to_sec($tgt->{since});
    my $chk_ep  = parse_local_ts($tgt->{chkpt_ts});
    my $st_ep   = parse_local_ts($tgt->{started});
    my $now_ep  = time();

    # If OGG didn't print Time Since Chkpt, derive from wall-clock age of Checkpoint TS
    my $wall_age_s = (defined($chk_ep) && $now_ep > $chk_ep) ? ($now_ep - $chk_ep) : 0;
    my $eff_since_s = ($since_s > 0) ? $since_s : $wall_age_s;
    my $since_disp  = ($tgt->{since} ne "N/A") ? $tgt->{since} : (($eff_since_s > 0) ? fmt_hms($eff_since_s) : "N/A");

    # True effective lag = Time Since Chkpt + Last-Commit Lag (or wall-clock age since Checkpoint TS)
    my $true_lag_s = $eff_since_s + $lag_s;
    $true_lag_s = $wall_age_s if $wall_age_s > $true_lag_s && $since_s == 0;
    my $true_lag_hms = fmt_hms($true_lag_s);

    # Flag deceptive/frozen Checkpoint Lag (e.g. Checkpoint Lag=00:01:14 while Time Since Chkpt=16:42:00!)
    my $frozen_chkpt = ($eff_since_s >= 300 && $eff_since_s > ($lag_s * 2)) ? 1 : 0;
    my $started_after_chkpt = (defined($st_ep) && defined($chk_ep) && ($st_ep - $chk_ep) >= 120) ? 1 : 0;

    my $behind  = ($peer_max_seq >= 0 && $tgt->{seqno} >= 0) ? ($peer_max_seq - $tgt->{seqno}) : 0;
    my $seq_str = ($tgt->{seqno} >= 0) ? $tgt->{seqno} : "N/A";
    my $pmax_s  = ($peer_max_seq >= 0) ? $peer_max_seq : "N/A";
    my $verdict = "";

    if ($tgt->{status} eq "ABENDED") {
        $verdict = "ABENDED - Process is DOWN! Time Since Chkpt: $since_disp (True Lag ~$true_lag_hms since $tgt->{chkpt_ts}; $behind trail file(s) behind $peer_max_rep [Seq $pmax_s]). Investigate ABEND logs immediately!";
    } elsif ($tgt->{status} eq "STOPPED") {
        $verdict = "STOPPED - Process is NOT running! Time Since Chkpt: $since_disp (True Lag ~$true_lag_hms since $tgt->{chkpt_ts}; $behind trail file(s) behind $peer_max_rep [Seq $pmax_s]).";
    } elsif ($lag_s <= 10 && $eff_since_s <= 600 && $behind == 0) {
        $verdict = "ALL CAUGHT UP - Time Since Chkpt: $since_disp | Lag: $tgt->{lag} at latest trail sequence $seq_str (0 trail files behind peers).";
    } elsif ($frozen_chkpt) {
        $verdict = sprintf(
            "BEHIND (FROZEN CHECKPOINT / HEARTBEAT STOPPED!) - Time Since Chkpt: %s (True Lag ~%s since last commit %s; %d trail file(s) behind %s [Seq %s]). WARNING: OGG 'Checkpoint Lag' (%s) is FROZEN from last commit and DECEPTIVE while a big uncommitted txn blocks heartbeats!",
            $since_disp, $true_lag_hms, $tgt->{chkpt_ts}, $behind, $peer_max_rep, $pmax_s, $tgt->{lag}
        );
    } else {
        $verdict = sprintf(
            "BEHIND - Time Since Chkpt: %s | True Lag ~%s (Last Commit: %s; %d trail file(s) behind %s [Seq %s]; Last-Commit Lag: %s).",
            $since_disp, $true_lag_hms, $tgt->{chkpt_ts}, $behind, $peer_max_rep, $pmax_s, $tgt->{lag}
        );
    }

    print $cfh join("|",
        $target_rep, $tgt->{status}, $tgt->{trail_file}, $seq_str, $tgt->{rba},
        $tgt->{chkpt_ts}, $tgt->{lag}, $since_disp, $pmax_s, $peer_max_rep,
        $behind, $scope_lbl, $verdict, $tgt->{started},
        int($eff_since_s + 0.5), $true_lag_hms, $frozen_chkpt, $started_after_chkpt
    ) . "\n";
} else {
    print $cfh join("|",
        $target_rep, "NOT_FOUND", "N/A", "N/A", "N/A", "N/A", "N/A", "N/A",
        ($peer_max_seq >= 0 ? $peer_max_seq : "N/A"), $peer_max_rep, "N/A", $scope_lbl,
        "NOT FOUND - Replicat $target_rep was not returned by info replicat detail.", "N/A",
        0, "N/A", 0, 0
    ) . "\n";
}
close($cfh);
EOF_PERL_TRAIL

# Native AIX Perl: Detect ABEND / STOP -> START Outages & Standalone Restarts
# Scans info detail, active/rolled reports (local & REST), AdminSrvr logs & ggserr.log / REST /messages
# Strips adminclient prompt prefixes and normalizes explicit UTC/offset timestamps to US/Eastern
cat << 'EOF_PERL_ABEND' > "${WORKDIR}/detect_abend_events.pl"
use strict;
use warnings;
use Time::Local qw(timegm);

my ($rep_name, @files) = @ARGV;
$rep_name = uc($rep_name || "");

# Pure-Perl US/Eastern DST calculation (post-2007 rules: 2nd Sunday Mar 02:00 EST -> 1st Sunday Nov 02:00 EDT)
sub nth_sunday_day {
    my ($year, $mon, $nth) = @_;
    my $ep1 = timegm(0, 0, 12, 1, $mon - 1, $year);
    my $wday = (gmtime($ep1))[6]; # 0 = Sunday
    my $first_sun = ($wday == 0) ? 1 : (8 - $wday);
    return $first_sun + 7 * ($nth - 1);
}

sub eastern_offset_sec_for_utc {
    my ($utc_ep) = @_;
    my ($y) = (gmtime($utc_ep))[5];
    $y += 1900;
    my $mar_day = nth_sunday_day($y, 3, 2);
    my $nov_day = nth_sunday_day($y, 11, 1);
    my $dst_start_utc = timegm(0, 0, 7, $mar_day, 2, $y);  # 02:00 EST = 07:00 UTC
    my $dst_end_utc   = timegm(0, 0, 6, $nov_day, 10, $y); # 02:00 EDT = 06:00 UTC
    return ($utc_ep >= $dst_start_utc && $utc_ep < $dst_end_utc) ? -14400 : -18000;
}

sub utc_to_eastern_ep {
    my ($utc_ep) = @_;
    return $utc_ep + eastern_offset_sec_for_utc($utc_ep);
}

sub epoch_to_iso {
    my ($ep) = @_;
    my ($s, $mi, $h, $d, $m, $y) = gmtime($ep);
    return sprintf("%04d-%02d-%02d %02d:%02d:%02d", $y + 1900, $m + 1, $d, $h, $mi, $s);
}

sub fmt_hms {
    my ($sec) = @_;
    $sec = 0 if !defined($sec) || $sec < 0;
    my $s = int($sec + 0.5);
    return sprintf("%02d:%02d:%02d", int($s / 3600), int(($s % 3600) / 60), $s % 60);
}

# Parse timestamp from line; returns ($eastern_or_naive_ep, $iso_str, $tz_known)
sub parse_line_ts {
    my ($str, $file_is_utc) = @_;
    return (undef, "", "NAIVE") unless defined $str;

    # Match YYYY-MM-DD[ T]HH:MM(:SS)?(.frac)?(Z | +-HH:?MM | UTC/GMT/EST/EDT)?
    if ($str =~ /(\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2})(?::(\d{2}))?(?:\.\d+)?(?:\s*(Z|[+-]\d{2}:?\d{2}|UTC|GMT|EST|EDT)\b)?/i) {
        my ($y, $m, $d, $h, $mi, $s, $tz) = ($1, $2, $3, $4, $5, defined($6) ? $6 : 0, defined($7) ? uc($7) : "");
        my $raw_ep = eval { timegm($s, $mi, $h, $d, $m - 1, $y) };
        return (undef, "", "NAIVE") unless defined $raw_ep;

        if ($tz ne "") {
            my $src_off = 0;
            if ($tz eq "Z" || $tz eq "UTC" || $tz eq "GMT") {
                $src_off = 0;
            } elsif ($tz eq "EST") {
                $src_off = -18000;
            } elsif ($tz eq "EDT") {
                $src_off = -14400;
            } elsif ($tz =~ /^([+-])(\d{2}):?(\d{2})$/) {
                my $sign = ($1 eq "-") ? -1 : 1;
                $src_off = $sign * ($2 * 3600 + $3 * 60);
            }
            my $utc_ep = $raw_ep - $src_off;
            my $est_ep = utc_to_eastern_ep($utc_ep);
            return ($est_ep, epoch_to_iso($est_ep), "EXPLICIT_EST");
        }

        if ($file_is_utc) {
            my $est_ep = utc_to_eastern_ep($raw_ep);
            return ($est_ep, epoch_to_iso($est_ep), "EXPLICIT_EST");
        }

        return ($raw_ep, epoch_to_iso($raw_ep), "NAIVE");
    }
    return (undef, "", "NAIVE");
}

my @events;
my @standalone_starts;

for my $file (@files) {
    next unless defined($file) && -s $file;
    my $is_shared = ($file =~ /(?:ggserr|adminsrvr|rest_messages).*\.log$/i) ? 1 : 0;
    my ($last_err_code, $last_err_msg) = ("", "");

    # Pre-scan first 40 lines for file-level UTC/EST hint (e.g. "TZ = UTC" or "Time Zone: UTC")
    my $file_is_utc = 0;
    if (open(my $hfh, '<', $file)) {
        my $ln = 0;
        while (my $hl = <$hfh>) {
            last if ++$ln > 40;
            if ($hl =~ /\b(?:TZ|Time\s*Zone)\s*[:=]\s*(?:UTC|GMT|Etc\/UTC)\b/i) {
                $file_is_utc = 1;
                last;
            }
        }
        close($hfh);
    }

    open(my $fh, '<', $file) or next;
    while (my $line = <$fh>) {
        $line =~ s/\r?\n$//;
        # FIX #2: Strip adminclient prompt prefix before ANY pattern match!
        $line =~ s/^OGG \([^)]+\)\s+\d+>\s*//;
        $line =~ s/^\s+//;
        next if $line eq "" || $line =~ /HEARTBEAT|GG_CHKPT|CHKPT/i;

        # Shared deployment logs: keep only lines referencing this replicat
        if ($is_shared && $rep_name ne "" && $line !~ /\b\Q$rep_name\E\b/i) {
            next;
        }

        # Check "info replicat <REP> detail" header:
        #   REPLICAT   REP01     Last Started 2026-12-08 09:15   Status RUNNING
        if ($line =~ /^REPLICAT\s+\Q$rep_name\E\s+Last Started\s+(\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}(?::\d{2})?(?:\s*(?:Z|[+-]\d{2}:?\d{2}|UTC|GMT|EST|EDT))?)/i) {
            my ($ep, $iso, $tzk) = parse_line_ts($1, $file_is_utc);
            if (defined $ep) {
                push @events, { ep => $ep, ts => $iso, kind => 'START', code => '', msg => '', tz_known => $tzk };
                push @standalone_starts, { ep => $ep, ts => $iso, src => 'info_detail', tz_known => $tzk };
            }
            next;
        }

        my ($ep, $ts, $tzk) = parse_line_ts($line, $file_is_utc);
        next unless defined $ep;

        # Capture concrete ORA- / OGG- error text (preserve ORA- over OGG-01296; exclude generic OGG-01668)
        if ($line =~ /\b(ORA-\d{4,5})\b/) {
            my $ec = $1;
            $last_err_code = $ec;
            ($last_err_msg = $line) =~ s/^.*?\b(ORA-\d{4,5})/$1/;
            $last_err_msg =~ s/\|/ /g;
            $last_err_msg = substr($last_err_msg, 0, 120);
        } elsif ($line =~ /ERROR/i && $line =~ /\b(OGG-\d{4,5})\b/) {
            my $ec = $1;
            if ($ec ne "OGG-01668" && ($last_err_code eq "" || $last_err_code !~ /^ORA-/)) {
                $last_err_code = $ec;
                ($last_err_msg = $line) =~ s/^.*?\b(OGG-\d{4,5})/$1/;
                $last_err_msg =~ s/\|/ /g;
                $last_err_msg = substr($last_err_msg, 0, 120);
            }
        }

        if ($line =~ /PROCESS ABENDING|ABENDED|OGG-01668/i) {
            push @events, { ep => $ep, ts => $ts, kind => 'ABEND', code => $last_err_code, msg => $last_err_msg, tz_known => $tzk };
            ($last_err_code, $last_err_msg) = ("", "");
        } elsif ($line =~ /OGG-00991|REPLICAT\s+\S+\s+stopped normally|STOPPED normally/i) {
            push @events, { ep => $ep, ts => $ts, kind => 'STOP', code => 'STOPPED', msg => 'Replicat stopped', tz_known => $tzk };
            ($last_err_code, $last_err_msg) = ("", "");
        } elsif ($line =~ /OGG-00995|OGG-00996|OGG-00975|OGG-02545|REPLICAT\s+\S+\s+(?:starting|running|started)|Starting at|Process started/i) {
            push @events, { ep => $ep, ts => $ts, kind => 'START', code => '', msg => '', tz_known => $tzk };
            push @standalone_starts, { ep => $ep, ts => $ts, src => 'report', tz_known => $tzk };
            ($last_err_code, $last_err_msg) = ("", "");
        }
    }
    close($fh);
}

# Deduplicate near-identical events (e.g. same ABEND/START appearing in both REP010.rpt and ggserr.log within 30s)
# Prefer EXPLICIT_EST over NAIVE and preserve concrete ORA-/OGG- error details!
@events = sort {
    ($a->{ep} <=> $b->{ep})
    || (($b->{tz_known} eq 'EXPLICIT_EST') <=> ($a->{tz_known} eq 'EXPLICIT_EST'))
    || (length($b->{code}) <=> length($a->{code}))
} @events;

my @dedup_ev;
for my $ev (@events) {
    if (@dedup_ev && $dedup_ev[-1]{kind} eq $ev->{kind} && abs($dedup_ev[-1]{ep} - $ev->{ep}) <= 30) {
        if ($dedup_ev[-1]{code} eq "" && $ev->{code} ne "") {
            $dedup_ev[-1]{code} = $ev->{code};
            $dedup_ev[-1]{msg}  = $ev->{msg};
        }
        next;
    }
    push @dedup_ev, $ev;
}

my @outages;
my %paired_start_eps;
my $cur_down;
for my $ev (@dedup_ev) {
    if ($ev->{kind} eq 'ABEND' || $ev->{kind} eq 'STOP') {
        if (!defined($cur_down)) {
            $cur_down = $ev;
        } elsif ($ev->{kind} eq 'ABEND' && $cur_down->{kind} eq 'STOP') {
            $cur_down = $ev;
        }
    } elsif ($ev->{kind} eq 'START') {
        if (defined($cur_down) && ($ev->{ep} - $cur_down->{ep}) >= 60) {
            my $dur = $ev->{ep} - $cur_down->{ep};
            my $tzk = ($cur_down->{tz_known} eq 'EXPLICIT_EST' && $ev->{tz_known} eq 'EXPLICIT_EST') ? 'EXPLICIT_EST' : 'NAIVE';
            push @outages, {
                rep      => $rep_name,
                ev_type  => $cur_down->{kind},
                down_iso => $cur_down->{ts},
                up_iso   => $ev->{ts},
                down_sec => $dur,
                down_hms => fmt_hms($dur),
                err_code => $cur_down->{code} || $cur_down->{kind},
                err_msg  => $cur_down->{msg}  || "Process $cur_down->{kind}",
                tz_known => $tzk,
            };
            $paired_start_eps{ int($ev->{ep} / 300) } = 1;
            $cur_down = undef;
        } elsif (defined($cur_down) && ($ev->{ep} - $cur_down->{ep}) >= 0) {
            $cur_down = undef;
        }
    }
}
if (defined $cur_down) {
    push @outages, {
        rep      => $rep_name,
        ev_type  => $cur_down->{kind},
        down_iso => $cur_down->{ts},
        up_iso   => "STILL_DOWN",
        down_sec => 0,
        down_hms => "STILL_DOWN",
        err_code => $cur_down->{code} || $cur_down->{kind},
        err_msg  => $cur_down->{msg}  || "Process $cur_down->{kind}",
        tz_known => $cur_down->{tz_known},
    };
}

# Emit unpaired START timestamps (event type = RESTART) so active report / info detail after rolled ABEND still catches outages
my %seen_st_bucket;
for my $st (sort { ($a->{ep} <=> $b->{ep}) || (($b->{tz_known} eq 'EXPLICIT_EST') <=> ($a->{tz_known} eq 'EXPLICIT_EST')) } @standalone_starts) {
    my $bkt = int($st->{ep} / 300);
    next if $paired_start_eps{$bkt} || $seen_st_bucket{$bkt}++;
    push @outages, {
        rep      => $rep_name,
        ev_type  => 'RESTART',
        down_iso => $st->{ts},
        up_iso   => $st->{ts},
        down_sec => 0,
        down_hms => 'UNKNOWN',
        err_code => 'RESTART',
        err_msg  => "Replicat restarted at $st->{ts} (source: $st->{src})",
        tz_known => $st->{tz_known},
    };
}

my %seen;
for my $o (@outages) {
    my $k = "$o->{rep}|$o->{ev_type}|$o->{down_iso}|$o->{up_iso}";
    next if $seen{$k}++;
    print join("|",
        $o->{rep}, $o->{ev_type}, $o->{down_iso}, $o->{up_iso},
        $o->{down_sec}, $o->{down_hms}, $o->{err_code}, $o->{err_msg}, $o->{tz_known}
    ) . "\n";
}
EOF_PERL_ABEND

# Native AIX Perl: Streams Pool Room Left & Replicat Memory Allocation Recommendation (Within Current Pool Only)
cat << 'EOF_PERL_SPREC' > "${WORKDIR}/analyze_streams_pool.pl"
use strict;
use warnings;

my ($stats_dir, $rep_short, $apply_name, $out_file) = @ARGV;

sub read_first {
    my ($f) = @_;
    return () unless -s $f;
    open(my $fh, '<', $f) or return ();
    while (my $l = <$fh>) {
        $l =~ s/\r?\n$//;
        next if $l =~ /^\s*$/ || $l =~ /^(ORA-|SP2-)/;
        close($fh);
        return split(/\|/, $l, -1);
    }
    close($fh);
    return ();
}

sub num_or_zero {
    my ($v) = @_;
    return 0 unless defined $v;
    $v =~ s/^\s+//; $v =~ s/\s+$//; $v =~ s/^\./0./;
    return ($v =~ /^-?[0-9]+(\.[0-9]+)?$/) ? $v + 0 : 0;
}

# Parse MAX_SGA_SIZE value (in MB or INFINITE/DEFAULT) into GB
sub parse_max_sga_gb {
    my ($v) = @_;
    return (1.0, "Default/INFINITE (~1.00 GB)") if !defined($v) || $v eq "" || uc($v) eq "INFINITE" || uc($v) eq "(DEFAULT)";
    if ($v =~ /^([0-9.]+)\s*G/i) { return ($1 + 0, sprintf("%.2f GB", $1 + 0)); }
    if ($v =~ /^([0-9.]+)\s*M?$/i) {
        my $gb = ($1 + 0) / 1024.0;
        return ($gb, sprintf("%.2f GB (%s MB)", $gb, $1));
    }
    return (1.0, "$v (~1.00 GB)");
}

my @sp   = read_first("$stats_dir/04_streams_pool.psv");
my @sga  = read_first("$stats_dir/02_total_sga.psv");
my $sp_total_gb  = num_or_zero($sp[0]);
my $sp_used_gb   = num_or_zero($sp[1]);
my $sp_pct       = num_or_zero($sp[2]);
my $sga_tot_gb   = num_or_zero($sga[0]);
my $room_left_gb = ($sp_total_gb > $sp_used_gb) ? ($sp_total_gb - $sp_used_gb) : 0;
my $reserve_gb   = $sp_total_gb * 0.20;
my $usable_cap   = $sp_total_gb * 0.80;
my $safe_head_gb = ($usable_cap > $sp_used_gb) ? ($usable_cap - $sp_used_gb) : 0;

# Read memory wait count
my $mem_wait_cnt = 0;
if (-s "$stats_dir/01_mem_waits.psv" && open(my $mfh, '<', "$stats_dir/01_mem_waits.psv")) {
    while (<$mfh>) { $mem_wait_cnt++ if /\|/ && !/^(ORA-|SP2-)/; }
    close($mfh);
}

# Read target Replicat MAX_SGA_SIZE & PARALLELISM
my ($cur_rep_max_gb, $cur_rep_disp, $cur_par) = (1.0, "Default (~1.00 GB)", 1);
if (-s "$stats_dir/06_rep_params.psv" && open(my $rfh, '<', "$stats_dir/06_rep_params.psv")) {
    while (my $l = <$rfh>) {
        $l =~ s/\r?\n$//;
        my ($p, $v, $u) = split(/\|/, $l, -1);
        next unless defined $p;
        if (uc($p) eq "MAX_SGA_SIZE") {
            ($cur_rep_max_gb, $cur_rep_disp) = parse_max_sga_gb($v);
        } elsif (uc($p) eq "PARALLELISM" || uc($p) eq "MAX_PARALLELISM") {
            my $pv = num_or_zero($v);
            $cur_par = $pv if $pv > $cur_par;
        }
    }
    close($rfh);
}

# Read all configured GG MAX_SGA_SIZE across the DB
my ($other_cfg_gb, $other_cnt) = (0, 0);
if (-s "$stats_dir/06b_all_gg_sga.psv" && open(my $afh, '<', "$stats_dir/06b_all_gg_sga.psv")) {
    while (my $l = <$afh>) {
        $l =~ s/\r?\n$//;
        my ($role, $nm, $val) = split(/\|/, $l, -1);
        next unless defined $nm;
        next if uc($nm) eq uc($apply_name);
        my ($gb) = parse_max_sga_gb($val);
        $other_cfg_gb += $gb;
        $other_cnt++;
    }
    close($afh);
}

# Compute concrete recommendation strictly WITHIN current STREAMS_POOL_SIZE (NEVER recommend growing streams_pool_size)
my ($rec_gb, $status_lbl, $rec_text);
if ($sp_total_gb <= 0) {
    $rec_gb     = 1.00;
    $status_lbl = "INFO - Streams Pool Dynamic / Unreported";
    $rec_text   = "V\$STREAMS_POOL_STATISTICS returned 0 GB (staying within existing SGA budget). Cap $rep_short at <= 1.00 GB (1024 MB) via DBOPTIONS INTEGRATEDPARAMS(MAX_SGA_SIZE 1024) until pool usage is confirmed.";
} else {
    my $pool_share_cap = ($other_cnt > 0) ? ($sp_total_gb * 0.50) : ($sp_total_gb * 0.75);
    $pool_share_cap = $usable_cap if $pool_share_cap > $usable_cap;
    my $raw_rec = $cur_rep_max_gb + $safe_head_gb;
    $raw_rec = $pool_share_cap if $raw_rec > $pool_share_cap;
    $raw_rec = $usable_cap if $raw_rec > $usable_cap;
    # Round down to clean 0.25 GB increment
    $rec_gb = int($raw_rec * 4) / 4.0;
    $rec_gb = 0.50 if $rec_gb < 0.50;
    my $rec_mb = int($rec_gb * 1024);

    if ($mem_wait_cnt > 0 || $sp_pct >= 85 || $safe_head_gb < 0.50) {
        $status_lbl = "TIGHT / SATURATED (${sp_pct}% Used - Fixed Pool Budget)";
        # Compute fair-share cap inside the CURRENT fixed Streams Pool
        my $fair_cap = int((($usable_cap / ($other_cnt + 1)) * 4)) / 4.0;
        $fair_cap = 0.50 if $fair_cap < 0.50;
        my $cap_gb = ($cur_rep_max_gb > $fair_cap) ? $fair_cap : $rec_gb;
        my $cap_mb = int($cap_gb * 1024);
        $rec_gb    = $cap_gb;
        $rec_text  = sprintf(
            "STAY WITHIN CURRENT %.2f GB STREAMS POOL (Room left: %.2f GB; Safe headroom after 20%% buffer: %.2f GB). DO NOT increase MAX_SGA_SIZE right now - cap %s at <= %.2f GB (%d MB). Action: (1) Gather stale table stats (Option [14]), verify KEYCOLS/indexes or blocking locks holding LCRs in memory (see Sections [7]/[8]), (2) Rebalance/lower MAX_SGA_SIZE on idle peer Replicats (%d peers configured for %.2f GB total) to free room inside the existing pool, or lower EAGER_SIZE to flush large txns sooner.",
            $sp_total_gb, $room_left_gb, $safe_head_gb, $rep_short, $cap_gb, $cap_mb, $other_cnt, $other_cfg_gb
        );
    } elsif ($sp_pct >= 70) {
        $status_lbl = "MODERATE (${sp_pct}% Used - Fixed Pool Budget)";
        $rec_text = sprintf(
            "Within current %.2f GB Streams Pool (Room left: %.2f GB; Safe headroom after 20%% reserve: %.2f GB): max safe allocation for %s is %.2f GB (%d MB) via DBOPTIONS INTEGRATEDPARAMS(MAX_SGA_SIZE %d). Keep remaining %.2f GB free for peer Replicats & spikes.",
            $sp_total_gb, $room_left_gb, $safe_head_gb, $rep_short, $rec_gb, $rec_mb, $rec_mb, ($sp_total_gb - $sp_used_gb)
        );
    } else {
        $status_lbl = "HEALTHY (${sp_pct}% Used - Fixed Pool Budget)";
        $rec_text = sprintf(
            "Within current %.2f GB Streams Pool (Room left: %.2f GB; Safe headroom after 20%% reserve: %.2f GB): you can safely allocate up to %.2f GB (%d MB) to %s via DBOPTIONS INTEGRATEDPARAMS(MAX_SGA_SIZE %d) without changing STREAMS_POOL_SIZE.",
            $sp_total_gb, $room_left_gb, $safe_head_gb, $rep_short, $rec_gb, $rec_mb, $rec_mb
        );
    }
}

open(my $ofh, '>', $out_file) or die "Cannot write $out_file: $!";
print $ofh join("|", "Total SGA Size (GB)", sprintf("%.2f GB", $sga_tot_gb), "Instance total SGA") . "\n";
print $ofh join("|", "Total Streams Pool Size (GB)", sprintf("%.3f GB", $sp_total_gb), "Current fixed Streams Pool ceiling (V\$STREAMS_POOL_STATISTICS.CURRENT_SIZE)") . "\n";
print $ofh join("|", "Streams Pool Currently Allocated / Used (GB)", sprintf("%.3f GB (%.2f%%)", $sp_used_gb, $sp_pct), "Live memory allocated across Streams Pool") . "\n";
print $ofh join("|", "Streams Pool Room Still Left (GB)", sprintf("%.3f GB", $room_left_gb), sprintf("20%% safety buffer = %.2f GB | Safe allocatable headroom = %.2f GB", $reserve_gb, $safe_head_gb)) . "\n";
print $ofh join("|", "Current $rep_short Allocation (MAX_SGA_SIZE)", $cur_rep_disp, sprintf("Other active GG processes configured: %d (%.2f GB total)", $other_cnt, $other_cfg_gb)) . "\n";
print $ofh join("|", "Streams Pool Health Status", $status_lbl, ($mem_wait_cnt > 0 ? "ALERT: $mem_wait_cnt receiver(s) Waiting for memory" : "No receivers Waiting for memory")) . "\n";
print $ofh join("|", "RECOMMENDED Memory for $rep_short (GB)", sprintf("%.2f GB", $rec_gb), $rec_text) . "\n";
close($ofh);
EOF_PERL_SPREC

# Native AIX Perl: Live Replicat Velocity, Throughput & Catch-Up ETA Analyzer (Option 12)
# Computes 5 timeout-proof velocity layers from T1/T2 snapshots (NEVER uses send/stats IPC -> immune to OGG-25116!):
#   1) Trail RBA/Seqno MB/sec & Checkpoint Lag burn rate (from info replicat detail)
#   2) Coordinator Watermark speed (x real-time), Committed Txns/sec & Catch-Up ETA
#   3) Apply Server Workers live LCRs/sec (moves even inside massive uncommitted txns!)
#   4) Open Uncommitted Txn USED_UREC/sec (~rows/sec) & SQL BUFFER_GETS/sec (catches slow FTS/index scans!)
#   5) Per-Table live DML Rows/sec (V$GOLDENGATE_TABLE_STATS, heartbeat tables excluded)
cat << 'EOF_PERL_VEL' > "${WORKDIR}/analyze_rep_velocity.pl"
use strict;
use warnings;

my ($stats_dir, $rep_short, $apply_name, $t1_info_raw, $t2_info_raw, $req_sec) = @ARGV;
$rep_short  = uc($rep_short || "");
$apply_name = uc($apply_name || "");
$req_sec    = (defined($req_sec) && $req_sec =~ /^[0-9.]+$/) ? ($req_sec + 0) : 30;

sub num {
    my ($v) = @_;
    return 0 unless defined $v;
    $v =~ s/^\s+//; $v =~ s/\s+$//; $v =~ s/^\./0./; $v =~ s/^-\./-0./;
    return ($v =~ /^-?[0-9]+(\.[0-9]+)?$/) ? ($v + 0) : 0;
}

sub hms_to_sec {
    my ($s) = @_;
    return undef unless defined($s) && $s =~ /^(\d+):(\d{2}):(\d{2})/;
    return ($1 * 3600) + ($2 * 60) + $3;
}

sub fmt_hms {
    my ($sec) = @_;
    return "N/A" if !defined($sec) || $sec < 0;
    my $s = int($sec + 0.5);
    return sprintf("%02d:%02d:%02d", int($s / 3600), int(($s % 3600) / 60), $s % 60);
}

sub fmt_commas {
    my ($n) = @_;
    $n = 0 unless defined $n;
    my $s = sprintf("%d", int($n + 0.5));
    while ($s =~ s/^(-?\d+)(\d{3})/$1,$2/) {}
    return $s;
}

sub parse_rep_info_single {
    my ($file, $target) = @_;
    my %r = (status => "UNKNOWN", lag => "N/A", lag_sec => undef, seq => -1, rba => -1, trail => "N/A");
    return \%r unless defined($file) && -s $file;
    open(my $fh, '<', $file) or return \%r;
    my $in_tgt = 0;
    while (my $line = <$fh>) {
        $line =~ s/\r?\n$//;
        $line =~ s/^OGG \([^)]+\)\s+\d+>\s*//;
        if ($line =~ /^REPLICAT\s+([A-Za-z0-9_\$#]+)\s+.*Status\s+([A-Za-z]+)/i) {
            my ($rn, $st) = (uc($1), uc($2));
            if ($rn eq $target) {
                $in_tgt = 1;
                $r{status} = $st;
            } else {
                last if $in_tgt;
            }
            next;
        }
        next unless $in_tgt;
        if ($line =~ /Checkpoint Lag\s+(\d+:\d{2}:\d{2})/i) {
            $r{lag}     = $1;
            $r{lag_sec} = hms_to_sec($1);
        }
        if ($line =~ /Log Read Checkpoint\s+File\s+(\S+)/i) {
            $r{trail} = $1;
            if ($1 =~ /(\d{9})$/ || $1 =~ /(\d+)$/) { $r{seq} = $1 + 0; }
        }
        if ($line =~ /RBA\s+(\d+)/i) {
            $r{rba} = $1 + 0;
        }
    }
    close($fh);
    return \%r;
}

sub read_psv_rows {
    my ($file) = @_;
    my @rows;
    return @rows unless defined($file) && -s $file;
    open(my $fh, '<', $file) or return @rows;
    while (my $l = <$fh>) {
        $l =~ s/\r?\n$//;
        next if $l =~ /^\s*$/ || $l =~ /^(ORA-|SP2-)/;
        next unless $l =~ /\|/;
        my @c = split(/\|/, $l, -1);
        for my $v (@c) { $v =~ s/^\s+//; $v =~ s/\s+$//; }
        push @rows, \@c;
    }
    close($fh);
    return @rows;
}

# 1. Parse T1 & T2 AdminClient info detail (direct checkpoint read -> never triggers OGG-25116!)
my $i1 = parse_rep_info_single($t1_info_raw, $rep_short);
my $i2 = parse_rep_info_single($t2_info_raw, $rep_short);

# 2. Parse T1 & T2 Coordinator Metadata
# Format: DB_EPOCH_SEC|STATE|TOTAL_APPLIED|LWM_EPOCH_SEC|LWM_LAG_SEC|HWM_EPOCH_SEC|LWM_TS_STR
my @m1_rows = read_psv_rows("$stats_dir/21_vel_t1_meta.psv");
my @m2_rows = read_psv_rows("$stats_dir/21_vel_t2_meta.psv");
my $m1 = @m1_rows ? $m1_rows[0] : [];
my $m2 = @m2_rows ? $m2_rows[0] : [];

my $db_ep1 = num($m1->[0]);
my $db_ep2 = num($m2->[0]);
my $dt = ($db_ep2 > $db_ep1 && ($db_ep2 - $db_ep1) >= 1) ? ($db_ep2 - $db_ep1) : $req_sec;
$dt = 1 if $dt <= 0;

my $coord_state = $m2->[1] || $m1->[1] || "N/A";
my $app1        = num($m1->[2]);
my $app2        = num($m2->[2]);
my $d_txns      = ($app2 >= $app1) ? ($app2 - $app1) : 0;
my $txns_s      = $d_txns / $dt;

my $lwm_ep1     = num($m1->[3]);
my $lwm_ep2     = num($m2->[3]);
my $lwm_lag1    = num($m1->[4]);
my $lwm_lag2    = num($m2->[4]);
my $lwm_ts2     = $m2->[6] || $m1->[6] || "N/A";
my $has_lwm     = ($lwm_ep1 > 0 && $lwm_ep2 > 0) ? 1 : 0;
my $d_lwm_src   = $has_lwm ? ($lwm_ep2 - $lwm_ep1) : 0;
my $lwm_speed_x = $has_lwm ? ($d_lwm_src / $dt) : 0;
my $lwm_burn_s  = $has_lwm ? (($lwm_lag1 - $lwm_lag2) / $dt) : 0;

# 3. Trail RBA & Checkpoint Lag Delta
my ($rba_bytes, $rba_note, $mb_s, $mb_min, $chk_burn_s) = (0, "Unchanged (holding at commit boundary or idle)", 0, 0, 0);
if ($i1->{seq} >= 0 && $i2->{seq} >= 0 && $i1->{rba} >= 0 && $i2->{rba} >= 0) {
    if ($i2->{seq} == $i1->{seq}) {
        $rba_bytes = ($i2->{rba} >= $i1->{rba}) ? ($i2->{rba} - $i1->{rba}) : 0;
        $rba_note  = ($rba_bytes > 0)
            ? sprintf("Seq %d: RBA %s -> %s (+%s bytes)", $i2->{seq}, fmt_commas($i1->{rba}), fmt_commas($i2->{rba}), fmt_commas($rba_bytes))
            : sprintf("Seq %d RBA %s unchanged (normal inside a large uncommitted txn)", $i2->{seq}, fmt_commas($i2->{rba}));
    } elsif ($i2->{seq} > $i1->{seq}) {
        my $rolls = $i2->{seq} - $i1->{seq};
        my $est_file_sz = 524288000; # Standard 500 MB trail rollover size
        $est_file_sz = $i1->{rba} + 1048576 if $i1->{rba} > $est_file_sz;
        $rba_bytes = ($rolls * $est_file_sz) - $i1->{rba} + $i2->{rba};
        $rba_bytes = $i2->{rba} if $rba_bytes < 0;
        $rba_note  = sprintf("Rolled +%d trail file(s): Seq %d (RBA %s) -> Seq %d (RBA %s) [~500MB/file est.]",
                             $rolls, $i1->{seq}, fmt_commas($i1->{rba}), $i2->{seq}, fmt_commas($i2->{rba}));
    }
    $mb_s   = $rba_bytes / 1048576.0 / $dt;
    $mb_min = $mb_s * 60.0;
}
if (defined($i1->{lag_sec}) && defined($i2->{lag_sec})) {
    $chk_burn_s = ($i1->{lag_sec} - $i2->{lag_sec}) / $dt;
}

# 4. Apply Server Workers LCR Delta (V$GG_APPLY_SERVER)
# Format: SERVER_ID|SID|STATE|TOTAL_MESSAGES_APPLIED|ELAPSED_APPLY_CS|TXN_ID
my %s1_map;
for my $r (read_psv_rows("$stats_dir/22_vel_t1_srv.psv")) {
    $s1_map{$r->[0]} = { sid => $r->[1], state => $r->[2], msgs => num($r->[3]), elap => num($r->[4]), txn => $r->[5] || "-" };
}
my %s2_map;
for my $r (read_psv_rows("$stats_dir/22_vel_t2_srv.psv")) {
    $s2_map{$r->[0]} = { sid => $r->[1], state => $r->[2], msgs => num($r->[3]), elap => num($r->[4]), txn => $r->[5] || "-" };
}

# 5. Open Txns & SQL Buffer Gets Delta (V$SESSION + V$TRANSACTION + V$SQL for apply server SIDs)
# Format: SID|SERIAL#|SQL_ID|EVENT|BLOCKING_SID|USED_UREC|USED_UBLK|BUFFER_GETS|ROWS_PROC|EXECS
my %t1_map;
for my $r (read_psv_rows("$stats_dir/23_vel_t1_txn.psv")) {
    $t1_map{$r->[0]} = {
        ser => $r->[1], sql_id => $r->[2], event => $r->[3], blk => $r->[4],
        urec => num($r->[5]), ublk => num($r->[6]), bgets => num($r->[7]), rows => num($r->[8]), execs => num($r->[9]),
    };
}
my %t2_map;
for my $r (read_psv_rows("$stats_dir/23_vel_t2_txn.psv")) {
    $t2_map{$r->[0]} = {
        ser => $r->[1], sql_id => $r->[2], event => $r->[3], blk => $r->[4],
        urec => num($r->[5]), ublk => num($r->[6]), bgets => num($r->[7]), rows => num($r->[8]), execs => num($r->[9]),
    };
}

my ($tot_d_lcrs, $tot_d_urec, $tot_d_bgets, $active_workers) = (0, 0, 0, 0);
my ($top_bgets_sql, $top_bgets_val, $blk_note, $top_wait_ev) = ("", 0, "", "");
my @worker_rows;

for my $svid (sort { num($a) <=> num($b) } keys %s2_map) {
    my $w2 = $s2_map{$svid};
    my $w1 = $s1_map{$svid};
    my $d_msgs = (defined($w1) && $w2->{msgs} >= $w1->{msgs}) ? ($w2->{msgs} - $w1->{msgs}) : 0;
    my $lcr_s  = $d_msgs / $dt;
    $tot_d_lcrs += $d_msgs;

    my $sid = $w2->{sid};
    my $tx1 = $t1_map{$sid};
    my $tx2 = $t2_map{$sid};
    my ($d_ur, $d_bg, $sql_id, $ev, $blk) = (0, 0, "-", "-", "-");
    if (defined $tx2) {
        $sql_id = ($tx2->{sql_id} ne "" ? $tx2->{sql_id} : "-");
        $ev     = ($tx2->{event}  ne "" ? $tx2->{event}  : "-");
        $blk    = ($tx2->{blk}    ne "" ? $tx2->{blk}    : "-");
        if (defined $tx1) {
            $d_ur = ($tx2->{urec} >= $tx1->{urec}) ? ($tx2->{urec} - $tx1->{urec}) : $tx2->{urec};
            $d_bg = ($tx2->{sql_id} eq $tx1->{sql_id} && $tx2->{bgets} >= $tx1->{bgets}) ? ($tx2->{bgets} - $tx1->{bgets}) : 0;
        }
        $tot_d_urec  += $d_ur;
        $tot_d_bgets += $d_bg;
        if ($d_bg > $top_bgets_val && $sql_id ne "-") {
            $top_bgets_val = $d_bg;
            $top_bgets_sql = $sql_id;
        }
        if ($blk ne "-" && $blk ne "0" && $blk_note eq "") {
            $blk_note = "SID $sid blocked by SID $blk ($ev)";
        }
        if ($top_wait_ev eq "" && $ev ne "-" && $ev !~ /SQL\*Net|Streams|message from|wait for unread/i) {
            $top_wait_ev = $ev;
        }
    }
    $active_workers++ if $d_msgs > 0 || $d_ur > 0 || $d_bg > 0 || $w2->{state} =~ /EXECUTE/i;

    push @worker_rows, [
        $svid, $sid, $w2->{state},
        sprintf("%.0f", $d_msgs), sprintf("%.1f", $lcr_s),
        sprintf("%.0f", $d_ur),   sprintf("%.1f", $d_ur / $dt),
        sprintf("%.0f", $d_bg),   sprintf("%.0f", $d_bg / $dt),
        $sql_id, $ev, $blk
    ];
}

my $lcrs_s  = $tot_d_lcrs  / $dt;
my $urec_s  = $tot_d_urec  / $dt;
my $bgets_s = $tot_d_bgets / $dt;

# 6. Per-Table Live DML Velocity (V$GOLDENGATE_TABLE_STATS T2 - T1)
my %tb1;
for my $r (read_psv_rows("$stats_dir/24_vel_t1_tbl.psv")) {
    $tb1{$r->[0]} = [ num($r->[1]), num($r->[2]), num($r->[3]), num($r->[4]) ];
}
my @tbl_vel;
my $tot_tbl_dml = 0;
for my $r (read_psv_rows("$stats_dir/24_vel_t2_tbl.psv")) {
    my $t  = $r->[0];
    my ($i2v, $u2v, $d2v, $tot2v) = (num($r->[1]), num($r->[2]), num($r->[3]), num($r->[4]));
    my $p  = $tb1{$t} || [0, 0, 0, 0];
    my $di = ($i2v >= $p->[0]) ? ($i2v - $p->[0]) : 0;
    my $du = ($u2v >= $p->[1]) ? ($u2v - $p->[1]) : 0;
    my $dd = ($d2v >= $p->[2]) ? ($d2v - $p->[2]) : 0;
    my $dtot = $di + $du + $dd;
    next if $dtot <= 0;
    $tot_tbl_dml += $dtot;
    push @tbl_vel, [ $t, $di, $du, $dd, $dtot, sprintf("%.1f", $dtot / $dt) ];
}
@tbl_vel = sort { $b->[4] <=> $a->[4] } @tbl_vel;
@tbl_vel = @tbl_vel[0..9] if scalar(@tbl_vel) > 10;
my $tbl_rows_s = $tot_tbl_dml / $dt;

# Check if any receiver is Waiting for memory
my $mem_wait_cnt = scalar(read_psv_rows("$stats_dir/01_mem_waits.psv"));

# 7. Compute Best Lag Burn Rate & Catch-Up ETA
my $cur_lag_sec  = (defined($i2->{lag_sec})) ? $i2->{lag_sec} : $lwm_lag2;
my $best_burn_s  = ($has_lwm && abs($lwm_burn_s) > 0.01) ? $lwm_burn_s : $chk_burn_s;
my $in_open_txn  = ($d_lwm_src == 0 && $rba_bytes == 0 && ($lcrs_s >= 1.0 || $urec_s >= 1.0 || $tbl_rows_s >= 1.0)) ? 1 : 0;
my ($eta_str, $eta_hms_only, $burn_str) = ("", "", "");
if ($cur_lag_sec <= 10) {
    $burn_str = "Real-time (Lag <= 10s)";
    $eta_str  = "00:00:00 (Caught Up)";
} elsif ($best_burn_s > 0.05) {
    $eta_hms_only = fmt_hms($cur_lag_sec / $best_burn_s);
    $burn_str = sprintf("Shrinking by %.1f sec/min (%.2fx real-time)", $best_burn_s * 60.0, 1.0 + $best_burn_s);
    $eta_str  = "~$eta_hms_only (at current rate)";
} elsif ($in_open_txn) {
    $burn_str = "Watermark paused inside active open transaction (advances on COMMIT)";
    $eta_str  = "Pending COMMIT (Active open txn)";
} elsif ($best_burn_s < -0.05) {
    $burn_str = sprintf("GROWING by %.1f sec/min (moving slower than real-time)", abs($best_burn_s) * 60.0);
    $eta_str  = "NOT CATCHING UP (Lag growing)";
} else {
    $burn_str = "Flat / Holding (0 sec/min net lag change during sample)";
    $eta_str  = "Pending commit / unblock";
}

# 8. Movement Classification Verdict (NEVER include bare '|' inside PSV text fields!)
my ($verdict, $vdetail);
if ($i2->{status} eq "ABENDED" || $i2->{status} eq "STOPPED") {
    $verdict = "NOT MOVING ($i2->{status})";
    $vdetail = "Replicat $rep_short is $i2->{status}. Run Option [13] Investigate ABEND Logs.";
} elsif ($cur_lag_sec <= 10 && $i2->{status} eq "RUNNING") {
    $verdict = "ALL CAUGHT UP (REAL-TIME)";
    $vdetail = sprintf("Lag is %s (%ds). Live rate: %.1f LCRs/sec, %.1f committed txns/sec, %.2f MB/min trail.",
                       $i2->{lag}, $cur_lag_sec, $lcrs_s, $txns_s, $mb_min);
} elsif ($best_burn_s > 0.05) {
    $verdict = "CATCHING UP (ETA ~$eta_hms_only)";
    $vdetail = sprintf("Lag shrinking at %.1f sec/min; %.1f LCRs/sec; %.1f Undo recs/sec; %.2f MB/min trail (Direct DB velocity bypasses OGG-25116 timeouts).",
                       $best_burn_s * 60.0, $lcrs_s, $urec_s, $mb_min);
} elsif ($in_open_txn) {
    $verdict = "MOVING (INSIDE LARGE UNCOMMITTED TXN)";
    $vdetail = sprintf("RBA/Watermark look frozen only because a huge transaction has not committed yet! Live engine is actively processing %.1f LCRs/sec & %.1f undo recs/sec (~rows/sec).",
                       $lcrs_s, $urec_s);
} elsif ($lcrs_s >= 1.0 || $urec_s >= 1.0 || $tbl_rows_s >= 1.0 || $rba_bytes > 0) {
    if ($best_burn_s < -0.05) {
        $verdict = "FALLING BEHIND (MOVING SLOWER THAN REAL-TIME)";
        $vdetail = sprintf("Processing %.1f LCRs/sec & %.1f undo recs/sec, but lag grew by %.1f sec/min. Check stale table stats / KEYCOLS / indexes / worker count / Streams Pool.",
                           $lcrs_s, $urec_s, abs($best_burn_s) * 60.0);
    } else {
        $verdict = "MOVING STEADY (HOLDING PACE)";
        $vdetail = sprintf("Processing %.1f LCRs/sec, %.1f undo recs/sec, %.2f MB/min trail.", $lcrs_s, $urec_s, $mb_min);
    }
} elsif ($bgets_s >= 500) {
    $verdict = "SLOW SQL SCAN (HIGH BUFFER GETS, 0 ROWS COMMITTED)";
    $vdetail = sprintf("Apply server is burning %s buffer gets/sec on SQL_ID %s with 0 undo/LCR progress! Likely Full Table Scan or bad index plan (check stale table stats / Option [14]).",
                       fmt_commas($bgets_s), ($top_bgets_sql || "N/A"));
} else {
    $verdict = "STALLED / BLOCKED (0 MOVEMENT IN ${dt}s)";
    my @why;
    push @why, "Receiver WAITING FOR MEMORY ($mem_wait_cnt)" if $mem_wait_cnt > 0;
    push @why, $blk_note if $blk_note ne "";
    push @why, "Wait event: $top_wait_ev" if $top_wait_ev ne "";
    push @why, "Coordinator state: $coord_state" if $coord_state ne "N/A";
    $vdetail = "Zero RBA, LCR, Undo & Buffer Get movement over ${dt}s. " . (@why ? join("; ", @why) : "Inspect Apply Receiver/Coordinator & Locks below.");
}

# Sanitize any stray pipes before emitting PSV
for my $s ($verdict, $vdetail, $rba_note, $eta_str, $burn_str, $lwm_ts2) { $s =~ s/\|/;/g if defined $s; }

# Write 00_velocity_summary.psv
open(my $sfh, '>', "$stats_dir/00_velocity_summary.psv") or die "Cannot write velocity summary: $!";
print $sfh join("|", "Movement Verdict (${dt}s Live Sample)", $verdict, $vdetail) . "\n";
print $sfh join("|", "Sample Window (Actual DB Elapsed)", sprintf("%.1f seconds", $dt), "Direct DB + Checkpoint delta (immune to OGG-25116 send/stats timeouts)") . "\n";
print $sfh join("|", "Trail Velocity (RBA Delta)", sprintf("%.3f MB/sec (%.2f MB/min)", $mb_s, $mb_min), $rba_note) . "\n";
print $sfh join("|", "Lag Burn Rate & Catch-Up ETA", $eta_str, $burn_str . "; Current Lag: $i2->{lag} (LWM TS: $lwm_ts2)") . "\n";
print $sfh join("|", "Apply Server Live LCR Throughput", sprintf("%.1f LCRs/sec (+%s LCRs)", $lcrs_s, fmt_commas($tot_d_lcrs)), "Sum across V\$GG_APPLY_SERVER workers ($active_workers active) - moves inside open txns") . "\n";
print $sfh join("|", "Committed Transactions Rate", sprintf("%.2f txns/sec (+%s txns)", $txns_s, fmt_commas($d_txns)), "V\$GG_APPLY_COORDINATOR.TOTAL_APPLIED delta (State: $coord_state)") . "\n";
print $sfh join("|", "In-Flight Open Txn Row Rate (USED_UREC)", sprintf("%.1f undo/sec (+%s recs)", $urec_s, fmt_commas($tot_d_urec)), "V\$TRANSACTION.USED_UREC delta (~rows/sec inside uncommitted transactions)") . "\n";
print $sfh join("|", "Active SQL Scan Rate (BUFFER_GETS)", sprintf("%s gets/sec (+%s gets)", fmt_commas($bgets_s), fmt_commas($tot_d_bgets)), ($top_bgets_sql ne "" ? "Top scanning SQL_ID: $top_bgets_sql (high gets + 0 undo = slow FTS/index scan)" : "No heavy single-SQL buffer scan detected")) . "\n";
print $sfh join("|", "Table DML Throughput (Non-Heartbeat)", sprintf("%.1f rows/sec (+%s rows)", $tbl_rows_s, fmt_commas($tot_tbl_dml)), "V\$GOLDENGATE_TABLE_STATS delta across " . scalar(@tbl_vel) . " moving table(s)") . "\n";
close($sfh);

# Write 00_velocity_workers.psv
open(my $wfh, '>', "$stats_dir/00_velocity_workers.psv") or die "Cannot write velocity workers: $!";
for my $w (@worker_rows) { print $wfh join("|", @$w) . "\n"; }
close($wfh);

# Write 00_velocity_tables.psv
open(my $tfh, '>', "$stats_dir/00_velocity_tables.psv") or die "Cannot write velocity tables: $!";
for my $t (@tbl_vel) { print $tfh join("|", @$t) . "\n"; }
close($tfh);
EOF_PERL_VEL

# Native AIX Perl: Zero-Wait Historical Rate & Catch-Up Velocity Analyzer (Option 12)
# Computes instant throughput & catch-up speed with ZERO sleep using:
#   1) Since-Startup Apply Server Avg LCRs/sec (V$GG_APPLY_SERVER) & Coordinator Txns/sec (V$GG_APPLY_COORDINATOR)
#   2) Lookback-Window Table DML Avg Rows/hr & Rows/sec (V$GOLDENGATE_TABLE_STATS - Heartbeat Excluded)
#   3) Historical Heartbeat Lag Burn Rate (sec/min), Catch-Up Speed (x real-time), Hourly Breakdown & Historical ETA
#      (gracefully skipped if HEARTBEAT_HISTORY is unavailable in this PDB)
cat << 'EOF_PERL_HISTVEL' > "${WORKDIR}/analyze_hist_velocity.pl"
use strict;
use warnings;

my ($stats_dir, $rep_short, $apply_name, $lookback_hrs) = @ARGV;
$rep_short    = uc($rep_short || "");
$apply_name   = uc($apply_name || "");
$lookback_hrs = (defined($lookback_hrs) && $lookback_hrs =~ /^[0-9.]+$/ && ($lookback_hrs + 0) > 0) ? ($lookback_hrs + 0) : 24;

sub num {
    my ($v) = @_;
    return 0 unless defined $v;
    $v =~ s/^\s+//; $v =~ s/\s+$//; $v =~ s/^\./0./; $v =~ s/^-\./-0./;
    return ($v =~ /^-?[0-9]+(\.[0-9]+)?$/) ? ($v + 0) : 0;
}

sub fmt_hms {
    my ($sec) = @_;
    return "N/A" if !defined($sec) || $sec < 0;
    my $s = int($sec + 0.5);
    return sprintf("%02d:%02d:%02d", int($s / 3600), int(($s % 3600) / 60), $s % 60);
}

sub fmt_commas {
    my ($n) = @_;
    $n = 0 unless defined $n;
    my $s = sprintf("%d", int($n + 0.5));
    while ($s =~ s/^(-?\d+)(\d{3})/$1,$2/) {}
    return $s;
}

sub read_psv {
    my ($file) = @_;
    my @rows;
    return @rows unless defined($file) && -s $file;
    open(my $fh, '<', $file) or return @rows;
    while (my $l = <$fh>) {
        $l =~ s/\r?\n$//;
        next if $l =~ /^\s*$/ || $l =~ /^(ORA-|SP2-)/;
        next unless $l =~ /\|/;
        my @c = split(/\|/, $l, -1);
        for my $v (@c) { $v =~ s/^\s+//; $v =~ s/\s+$//; }
        push @rows, \@c;
    }
    close($fh);
    return @rows;
}

# 1. Coordinator Uptime & Cumulative Committed Txns/sec
# Format: STARTUP_TS_STR|UPTIME_SEC|TOTAL_APPLIED|STATE|LWM_LAG_SEC
my @cu_rows = read_psv("$stats_dir/25_hist_coord_uptime.psv");
my ($start_str, $uptime_sec, $tot_app, $coord_state, $cur_lwm_lag) = ("N/A", 0, 0, "N/A", 0);
if (@cu_rows) {
    $start_str   = $cu_rows[0][0] || "N/A";
    $uptime_sec  = num($cu_rows[0][1]);
    $tot_app     = num($cu_rows[0][2]);
    $coord_state = $cu_rows[0][3] || "N/A";
    $cur_lwm_lag = num($cu_rows[0][4]);
}
my $avg_txns_s = ($uptime_sec > 0) ? ($tot_app / $uptime_sec) : 0;

# 2. Apply Server Cumulative LCRs/sec (V$GG_APPLY_SERVER)
# Format in 15_apply_servers.psv: SID|SERIAL#|SERVER_ID|APPLY_NAME|STATE|MSG_SEQ|TOTAL_MSGS|ELAP_SEC|TXN_ID
my @srv_rows = read_psv("$stats_dir/15_apply_servers.psv");
my ($tot_msgs, $tot_elap_s, $srv_cnt, $max_srv_rate) = (0, 0, 0, 0);
for my $r (@srv_rows) {
    my $m = num($r->[6]);
    my $e = num($r->[7]);
    $tot_msgs   += $m;
    $tot_elap_s += $e;
    $srv_cnt++;
    if ($e > 0) {
        my $wr = $m / $e;
        $max_srv_rate = $wr if $wr > $max_srv_rate;
    }
}
my $active_lcr_s = ($tot_elap_s > 0) ? ($tot_msgs / $tot_elap_s) : 0;
my $wall_lcr_s   = ($uptime_sec > 0) ? ($tot_msgs / $uptime_sec) : 0;

# 3. Lookback Window Table DML Rate (V$GOLDENGATE_TABLE_STATS - Heartbeat Excluded)
# Format in 16_table_stats.psv: OWNER|TABLE|INS|UPD|DEL|TOTAL_DML|WAIT_DEP|ERR|LAST_UPD
my @tbl_rows = read_psv("$stats_dir/16_table_stats.psv");
my ($tot_tbl_dml, $top_tbl, $top_tbl_dml) = (0, "N/A", 0);
for my $r (@tbl_rows) {
    my $d = num($r->[5]);
    $tot_tbl_dml += $d;
    if ($d > $top_tbl_dml) {
        $top_tbl_dml = $d;
        $top_tbl     = "$r->[0].$r->[1]";
    }
}
my $dml_per_hr = $tot_tbl_dml / $lookback_hrs;
my $dml_per_s  = $tot_tbl_dml / ($lookback_hrs * 3600.0);

# 4. Historical Heartbeat Lag Velocity (26_hist_hb_vel.psv - Optional!)
# Format: RECV_EPOCH|SRC_EPOCH|TOTAL_LAG_SEC|REP_LAG_SEC|HOUR_EST_LABEL
my @hb_rows = read_psv("$stats_dir/26_hist_hb_vel.psv");
my @hb_pts;
for my $r (@hb_rows) {
    next if scalar(@$r) < 5;
    my $re = num($r->[0]);
    my $se = num($r->[1]);
    my $tl = num($r->[2]);
    my $rl = num($r->[3]);
    next if $re <= 0;
    push @hb_pts, { recv_ep => $re, src_ep => $se, tot_lag => $tl, rep_lag => $rl, hr_lbl => $r->[4] };
}
@hb_pts = sort { $a->{recv_ep} <=> $b->{recv_ep} } @hb_pts;

my ($has_hb, $recent_burn_sm, $win_burn_sm, $peak_burn_sm, $latest_hb_lag) = (0, 0, 0, 0, 0);
my ($hist_verdict, $hist_vdetail, $hist_eta_str) = ("", "", "");
my @hourly_rows;

if (scalar(@hb_pts) >= 2) {
    $has_hb        = 1;
    my $first      = $hb_pts[0];
    my $last       = $hb_pts[-1];
    $latest_hb_lag = $last->{tot_lag};

    # Overall window slope (wall-clock arrival time)
    my $win_dt = $last->{recv_ep} - $first->{recv_ep};
    if ($win_dt >= 60) {
        $win_burn_sm = (($first->{tot_lag} - $last->{tot_lag}) / $win_dt) * 60.0;
    }

    # Recent ~60-minute slope (or last 6 points, whichever spans >= 120s)
    my $cut_ep = $last->{recv_ep} - 3600;
    my $rec_first = $hb_pts[0];
    for my $p (@hb_pts) {
        if ($p->{recv_ep} >= $cut_ep) {
            $rec_first = $p;
            last;
        }
    }
    if ($last->{recv_ep} - $rec_first->{recv_ep} < 120 && scalar(@hb_pts) >= 2) {
        my $idx_fb = (scalar(@hb_pts) > 6) ? (scalar(@hb_pts) - 6) : 0;
        $rec_first = $hb_pts[$idx_fb];
    }
    my $rec_dt = $last->{recv_ep} - $rec_first->{recv_ep};
    if ($rec_dt >= 60) {
        $recent_burn_sm = (($rec_first->{tot_lag} - $last->{tot_lag}) / $rec_dt) * 60.0;
    }

    # Group by EST hour for hourly historical rate breakdown + peak burn detection
    my (%hr_grp, @hr_order);
    for my $p (@hb_pts) {
        my $hk = $p->{hr_lbl};
        if (!exists $hr_grp{$hk}) {
            push @hr_order, $hk;
            $hr_grp{$hk} = {
                cnt => 0, start_ep => $p->{recv_ep}, end_ep => $p->{recv_ep},
                start_lag => $p->{tot_lag}, end_lag => $p->{tot_lag}, max_lag => $p->{tot_lag},
            };
        }
        my $g = $hr_grp{$hk};
        $g->{cnt}++;
        $g->{end_ep}  = $p->{recv_ep};
        $g->{end_lag} = $p->{tot_lag};
        $g->{max_lag} = $p->{tot_lag} if $p->{tot_lag} > $g->{max_lag};
    }

    for my $hk (@hr_order) {
        my $g   = $hr_grp{$hk};
        my $hdt = $g->{end_ep} - $g->{start_ep};
        my $burn_sm = ($hdt >= 60) ? ((($g->{start_lag} - $g->{end_lag}) / $hdt) * 60.0) : 0;
        $peak_burn_sm = $burn_sm if $burn_sm > $peak_burn_sm;
        my $spd_x = 1.0 + ($burn_sm / 60.0);
        $spd_x = 0 if $spd_x < 0;
        my $trend;
        if ($g->{max_lag} <= 15 && $g->{end_lag} <= 15) {
            $trend = "REAL-TIME";
        } elsif ($burn_sm > 3.0) {
            $trend = "CATCHING UP";
        } elsif ($burn_sm < -3.0) {
            $trend = "FALLING BEHIND";
        } else {
            $trend = "HOLDING";
        }
        push @hourly_rows, [
            $hk, $g->{cnt},
            sprintf("%.0f", $g->{start_lag}),
            sprintf("%.0f", $g->{end_lag}),
            sprintf("%.0f", $g->{max_lag}),
            sprintf("%+.1f", $burn_sm),
            sprintf("%.2fx", $spd_x),
            $trend
        ];
    }
    # Keep last 12 hours on display/export
    @hourly_rows = @hourly_rows[ (scalar(@hourly_rows) - 12) .. $#hourly_rows ] if scalar(@hourly_rows) > 12;

    # Historical Verdict & ETA
    my $eff_lag = ($cur_lwm_lag > 15) ? $cur_lwm_lag : $latest_hb_lag;
    my $rec_spd_x = 1.0 + ($recent_burn_sm / 60.0);
    $rec_spd_x = 0 if $rec_spd_x < 0;

    if ($eff_lag <= 15) {
        $hist_verdict = "REAL-TIME (CAUGHT UP)";
        $hist_eta_str = "00:00:00 (Caught Up)";
        $hist_vdetail = sprintf("Latest lag is %.0fs across %d historical heartbeat(s) in last %.0fh; cumulative apply rate %.1f LCRs/sec.",
                                $eff_lag, scalar(@hb_pts), $lookback_hrs, $active_lcr_s);
    } elsif ($recent_burn_sm > 3.0) {
        my $eta_sec = $eff_lag / ($recent_burn_sm / 60.0);
        $hist_eta_str = "~" . fmt_hms($eta_sec) . " (from recent 60m slope)";
        $hist_verdict = "CATCHING UP (~" . fmt_hms($eta_sec) . " ETA)";
        $hist_vdetail = sprintf("Recent 60m slope shrinking lag at +%.1f sec/min (%.2fx real-time); peak hourly burn +%.1f sec/min.",
                                $recent_burn_sm, $rec_spd_x, $peak_burn_sm);
    } elsif ($recent_burn_sm < -3.0) {
        $hist_eta_str = "NOT CATCHING UP (Lag growing)";
        $hist_verdict = "FALLING BEHIND (GROWING AT " . sprintf("%.1f", abs($recent_burn_sm)) . " sec/min)";
        $hist_vdetail = sprintf("Recent 60m historical slope grew lag by %.1f sec/min (%.2fx real-time); inspect active SQL / stale stats / memory below.",
                                abs($recent_burn_sm), $rec_spd_x);
    } else {
        $hist_eta_str = "Holding / Flat (run Live Capture below)";
        $hist_verdict = "HOLDING PACE (FLAT RECENT SLOPE)";
        $hist_vdetail = sprintf("Recent 60m lag change %.1f sec/min (~1.00x real-time) with %.0fs lag; run optional Live Capture after export to inspect in-flight txns.",
                                $recent_burn_sm, $eff_lag);
    }
} else {
    $hist_verdict = ($active_lcr_s > 0)
        ? sprintf("CUMULATIVE AVG: %.1f LCRs/sec (Zero-Wait)", $active_lcr_s)
        : "NO CUMULATIVE APPLY DATA YET";
    $hist_eta_str = "N/A (No heartbeat history rows in last ${lookback_hrs}h)";
    $hist_vdetail = sprintf("Computed directly from V\$GG_APPLY_SERVER & V\$GG_APPLY_COORDINATOR (uptime %s); run optional Live Capture after export for live ETA.",
                            fmt_hms($uptime_sec));
}

for my $s ($hist_verdict, $hist_vdetail, $hist_eta_str, $start_str, $top_tbl) { $s =~ s/\|/;/g if defined $s; }

# Write 00_hist_vel_summary.psv
open(my $sfh, '>', "$stats_dir/00_hist_vel_summary.psv") or die "Cannot write hist vel summary: $!";
print $sfh join("|", "Historical Speed Verdict (Zero-Wait)", $hist_verdict, $hist_vdetail) . "\n";
print $sfh join("|", "Apply Server Avg Rate (Since Start)", sprintf("%.1f LCRs/sec active (%.1f wall)", $active_lcr_s, $wall_lcr_s), sprintf("%s total LCRs across %d worker(s); top worker %.1f LCRs/sec; started %s", fmt_commas($tot_msgs), $srv_cnt, $max_srv_rate, $start_str)) . "\n";
print $sfh join("|", "Coordinator Committed Rate (Since Start)", sprintf("%.2f txns/sec (%s txns)", $avg_txns_s, fmt_commas($tot_app)), sprintf("Uptime: %s; Coordinator State: %s; Current LWM Lag: %.0fs", fmt_hms($uptime_sec), $coord_state, $cur_lwm_lag)) . "\n";
print $sfh join("|", "Table DML Avg Rate (Last ${lookback_hrs}h)", sprintf("%s rows/hr (%.1f rows/sec)", fmt_commas($dml_per_hr), $dml_per_s), sprintf("Total %s non-heartbeat DML rows across %d table(s); top: %s", fmt_commas($tot_tbl_dml), scalar(@tbl_rows), $top_tbl)) . "\n";
if ($has_hb) {
    my $rec_x = 1.0 + ($recent_burn_sm / 60.0); $rec_x = 0 if $rec_x < 0;
    my $win_x = 1.0 + ($win_burn_sm / 60.0);    $win_x = 0 if $win_x < 0;
    print $sfh join("|", "Historical Lag Burn Rate (Recent 60m)", sprintf("%+.1f sec/min (%.2fx real-time)", $recent_burn_sm, $rec_x), sprintf("Full %.0fh window burn: %+.1f sec/min (%.2fx RT); Peak hourly burn: +%.1f sec/min (%d heartbeats)", $lookback_hrs, $win_burn_sm, $win_x, $peak_burn_sm, scalar(@hb_pts))) . "\n";
    print $sfh join("|", "Historical-Slope Catch-Up ETA", $hist_eta_str, sprintf("Based on HEARTBEAT_HISTORY arrival slope for %s (latest lag: %.0fs)", $rep_short, $latest_hb_lag)) . "\n";
} else {
    print $sfh join("|", "Historical Heartbeat Burn Rate", "N/A (No heartbeat rows found)", "HEARTBEAT_HISTORY unavailable or 0 rows for $rep_short in last ${lookback_hrs}h; DB cumulative rates shown above") . "\n";
}
close($sfh);

# Write 00_hist_hourly.psv
open(my $hfh, '>', "$stats_dir/00_hist_hourly.psv") or die "Cannot write hist hourly: $!";
for my $hr (@hourly_rows) { print $hfh join("|", @$hr) . "\n"; }
close($hfh);
EOF_PERL_HISTVEL

# Native AIX Perl: Prod vs Current DB Memory Parameters Comparator (v10.15)
cat << 'EOF_PERL_DBMEMCMP' > "${WORKDIR}/compare_db_memory.pl"
use strict;
use warnings;

my ($prod_cfg, $tier, $cur_raw_psv, $cur_sga_comp_psv, $out_psv) = @ARGV;
$tier = uc($tier || "PROD_STAGING");
$tier =~ s/[^A-Z0-9_]/_/g;

my @KEY_ORDER = (
    "streams_pool_size",
    "sga_target",
    "sga_max_size",
    "db_cache_size",
    "shared_pool_size",
    "large_pool_size",
    "pga_aggregate_target",
    "pga_aggregate_limit",
    "memory_target",
    "memory_max_target",
    "processes",
    "open_cursors",
    "undo_retention",
);

my %IS_COUNT = map { $_ => 1 } ("processes", "open_cursors", "undo_retention");

sub parse_size_bytes {
    my ($v) = @_;
    return undef unless defined $v;
    $v =~ s/^\s+//; $v =~ s/\s+$//;
    return undef if $v eq "";
    $v =~ s/,//g;
    if ($v =~ /^([0-9]+(?:\.[0-9]+)?)\s*([TGMKB])?B?$/i) {
        my ($n, $u) = ($1 + 0, uc($2 || ""));
        return $n * 1099511627776 if $u eq "T";
        return $n * 1073741824    if $u eq "G";
        return $n * 1048576       if $u eq "M";
        return $n * 1024          if $u eq "K";
        return $n;
    }
    return undef;
}

sub fmt_bytes {
    my ($b, $pname) = @_;
    return "N/A" unless defined $b;
    return sprintf("%d", int($b + 0.5)) if $IS_COUNT{$pname};
    return "0 (Auto/Dynamic)" if $b == 0;
    if ($b >= 1073741824) {
        return sprintf("%.2f GB", $b / 1073741824.0);
    } elsif ($b >= 1048576) {
        return sprintf("%.0f MB", $b / 1048576.0);
    }
    return sprintf("%d B", int($b + 0.5));
}

# 1. Read Prod config section
my %prod_vals;
my $populated_cnt = 0;
if (defined($prod_cfg) && -f $prod_cfg && open(my $pfh, '<', $prod_cfg)) {
    my $in_sec = 0;
    while (my $l = <$pfh>) {
        $l =~ s/\r?\n$//;
        $l =~ s/^\s+//; $l =~ s/\s+$//;
        next if $l eq "" || $l =~ /^#/;
        if ($l =~ /^\[([A-Za-z0-9_\-]+)\]$/) {
            my $sec = uc($1);
            $sec =~ s/-/_/g;
            $in_sec = ($sec eq $tier) ? 1 : 0;
            next;
        }
        next unless $in_sec;
        if ($l =~ /^([A-Za-z0-9_]+)\s*=\s*(.*)$/) {
            my ($k, $v) = (lc($1), $2);
            $v =~ s/#.*$//;
            $v =~ s/^\s+//; $v =~ s/\s+$//;
            $v =~ s/^['"]|['"]$//g;
            if ($v ne "") {
                $prod_vals{$k} = $v;
                $populated_cnt++;
            }
        }
    }
    close($pfh);
}

# 2. Read Current DB V$PARAMETER raw values (NAME|VALUE|DISPLAY_VALUE)
my %cur_vals;
if (defined($cur_raw_psv) && -s $cur_raw_psv && open(my $cfh, '<', $cur_raw_psv)) {
    while (my $l = <$cfh>) {
        $l =~ s/\r?\n$//;
        next if $l =~ /^\s*$/ || $l =~ /^(ORA-|SP2-)/;
        my ($k, $v, $dv) = split(/\|/, $l, -1);
        next unless defined $k;
        $k = lc($k); $k =~ s/^\s+|\s+$//g;
        $v  = "" unless defined $v;  $v  =~ s/^\s+|\s+$//g;
        $dv = "" unless defined $dv; $dv =~ s/^\s+|\s+$//g;
        $cur_vals{$k} = { raw => $v, disp => ($dv ne "" ? $dv : $v) };
    }
    close($cfh);
}

# 3. Read Current DB Dynamic SGA components (COMPONENT|CURR_GB|MIN_GB|MAX_GB)
my %dyn_gb;
if (defined($cur_sga_comp_psv) && -s $cur_sga_comp_psv && open(my $sfh, '<', $cur_sga_comp_psv)) {
    while (my $l = <$sfh>) {
        $l =~ s/\r?\n$//;
        next if $l =~ /^\s*$/ || $l =~ /^(ORA-|SP2-)/;
        my ($comp, $cgb) = split(/\|/, $l, -1);
        next unless defined $comp && defined $cgb;
        $comp = lc($comp); $comp =~ s/^\s+|\s+$//g;
        $cgb  =~ s/^\s+|\s+$//g;
        $dyn_gb{$comp} = $cgb + 0 if $cgb =~ /^[0-9.]+$/;
    }
    close($sfh);
}

my %DYN_MAP = (
    "streams_pool_size" => "streams pool",
    "db_cache_size"     => "default buffer cache",
    "shared_pool_size"  => "shared pool",
    "large_pool_size"   => "large pool",
);

# Include any extra keys user added in prod file
my %seen_k = map { $_ => 1 } @KEY_ORDER;
for my $k (sort keys %prod_vals) {
    push @KEY_ORDER, $k unless $seen_k{$k}++;
}

open(my $ofh, '>', $out_psv) or die "Cannot write $out_psv: $!";
if ($populated_cnt == 0) {
    print $ofh join("|", "CONFIG_EMPTY", $tier, "N/A", "N/A", "WARN_UNCONFIGURED",
        "No Prod values set under [$tier] in $prod_cfg. Update that file with actual Prod Source/Staging/Target DB memory values!") . "\n";
    close($ofh);
    print "DB_MEM_CMP_EMPTY|0|0\n";
    exit 0;
}

my ($alert_cnt, $warn_cnt) = (0, 0);
for my $k (@KEY_ORDER) {
    my $pv_raw = $prod_vals{$k};
    my $cv_obj = $cur_vals{$k};
    my $cv_raw = defined($cv_obj) ? $cv_obj->{raw} : "";

    my $p_num  = defined($pv_raw) ? parse_size_bytes($pv_raw) : undef;
    my $c_num  = ($cv_raw ne "")  ? parse_size_bytes($cv_raw) : undef;

    my $dyn_str = "-";
    my $eff_cur = $c_num;
    if (exists $DYN_MAP{$k} && exists $dyn_gb{$DYN_MAP{$k}}) {
        my $d_gb = $dyn_gb{$DYN_MAP{$k}};
        $dyn_str = sprintf("%.2f GB", $d_gb);
        if (!defined($c_num) || $c_num == 0) {
            $eff_cur = $d_gb * 1073741824.0;
        }
    }

    my $p_disp = defined($p_num) ? fmt_bytes($p_num, $k) : "(Not set in Prod cfg)";
    my $c_disp = defined($c_num) ? fmt_bytes($c_num, $k) : "N/A";

    my ($status, $note) = ("OK_MATCH", "Matches Prod baseline");
    if (!defined($p_num)) {
        $status = "NOT_SET_IN_PROD";
        $note   = "Leave blank to skip or set in [$tier] of prod_db_memory_params.cfg";
    } elsif (!defined($eff_cur)) {
        $status = "WARN_DIFF";
        $note   = "Could not read current DB parameter value";
        $warn_cnt++;
    } elsif ($p_num == 0 && $eff_cur == 0) {
        $status = "OK_MATCH";
        $note   = "Both 0 (Auto/Dynamic)";
    } else {
        my $tol = ($p_num > 0) ? ($p_num * 0.02) : 0; # 2% rounding tolerance
        if ($eff_cur < ($p_num - $tol)) {
            my $diff = $p_num - $eff_cur;
            my $pct  = ($p_num > 0) ? sprintf("%.1f%%", ($eff_cur / $p_num) * 100.0) : "0%";
            $status  = "ALERT_LOWER";
            $note    = sprintf("LOWER than Prod by %s (Current is %s of Prod%s)",
                               fmt_bytes($diff, $k), $pct,
                               (defined($c_num) && $c_num == 0 && $dyn_str ne "-" ? "; using ASMM dynamic $dyn_str" : ""));
            $alert_cnt++;
        } elsif ($eff_cur > ($p_num + $tol)) {
            my $diff = $eff_cur - $p_num;
            $status  = "OK_HIGHER";
            $note    = sprintf("Higher than Prod by +%s", fmt_bytes($diff, $k));
        } else {
            $status  = "OK_MATCH";
            $note    = (defined($c_num) && $c_num == 0 && $dyn_str ne "-")
                ? "Matches Prod via ASMM dynamic size ($dyn_str)"
                : "Matches Prod baseline";
        }
    }
    print $ofh join("|", $k, $p_disp, $c_disp, $dyn_str, $status, $note) . "\n";
}
close($ofh);
print "DB_MEM_CMP_OK|$alert_cnt|$warn_cnt\n";
exit 0;
EOF_PERL_DBMEMCMP

# Native AIX Perl: Prod vs Current Replicat Parameter (.prm) Comparator (v10.15)
cat << 'EOF_PERL_REPPRMCMP' > "${WORKDIR}/compare_rep_params.pl"
use strict;
use warnings;

my ($prod_prm_file, $rep_name, $cur_prm_file, $cur_db_params_psv, $cur_mode, $out_psv) = @ARGV;
$rep_name = uc($rep_name || "");
$cur_mode = uc($cur_mode || "UNKNOWN");

sub trim {
    my ($s) = @_;
    return "" unless defined $s;
    $s =~ s/^\s+//; $s =~ s/\s+$//;
    return $s;
}

# Parse a .prm text block into structured directives, INTEGRATEDPARAMS map, and table MAP/MAPEXCLUDE rules
sub parse_prm_lines {
    my ($lines_ref) = @_;
    my %info = (
        directives   => {},
        int_params   => {},
        map_keycols  => {},
        map_excludes => {},
        map_hc       => {},
        dboptions    => {},
        raw_count    => 0,
    );

    my $flush_stmt = sub {
        my ($stmt) = @_;
        $stmt = trim($stmt);
        return if $stmt eq "";
        $stmt =~ s/;\s*$//;

        # 1. DBOPTIONS INTEGRATEDPARAMS(...) & other DBOPTIONS flags
        if ($stmt =~ /^DBOPTIONS\b(.*)$/i) {
            my $rest = trim($1);
            if ($rest =~ /INTEGRATEDPARAMS\s*\(([^)]+)\)/i) {
                my $inner = $1;
                for my $pair (split(/,/, $inner)) {
                    $pair = trim($pair);
                    if ($pair =~ /^([A-Za-z0-9_]+)\s+(.+)$/) {
                        $info{int_params}{uc($1)} = trim($2);
                    }
                }
            }
            for my $flag ("SUPPRESSTRIGGERS", "NOSUPPRESSTRIGGERS", "DEFERREFCONST") {
                $info{dboptions}{$flag} = "ENABLED" if $rest =~ /\b$flag\b/i;
            }
            return;
        }

        # 2. MAPEXCLUDE
        if ($stmt =~ /^MAPEXCLUDE\s+([^\s,;]+)/i) {
            (my $ex_tbl = uc($1)) =~ s/"//g;
            $info{map_excludes}{$ex_tbl} = 1;
            return;
        }

        # 3. MAP ... KEYCOLS(...) / HANDLECOLLISIONS
        if ($stmt =~ /^MAP\s+([^\s,;]+)(.*)$/i) {
            my ($tbl, $rest) = (uc($1), $2);
            $tbl =~ s/"//g;
            if ($rest =~ /KEYCOLS\s*\(([^)]+)\)/i) {
                my $kc = uc(trim($1));
                $kc =~ s/\s+/ /g;
                $kc =~ s/\s*,\s*/, /g;
                $info{map_keycols}{$tbl} = $kc;
            }
            if ($rest =~ /\bHANDLECOLLISIONS\b/i) {
                $info{map_hc}{$tbl} = "YES";
            }
            return;
        }

        # 4. General single/multi-token directives
        if ($stmt =~ /^([A-Za-z0-9_]+)(?:\s+(.*))?$/) {
            my ($kw, $val) = (uc($1), defined($2) ? trim($2) : "ENABLED");
            return if $kw eq "REPLICAT" || $kw eq "END";
            $val =~ s/\s+/ /g;
            if ($kw eq "REPERROR") {
                $info{directives}{$kw} = exists($info{directives}{$kw}) ? ($info{directives}{$kw} . "; " . $val) : $val;
            } else {
                $info{directives}{$kw} = $val;
            }
        }
    };

    my $buf = "";
    for my $raw (@$lines_ref) {
        my $l = $raw;
        $l =~ s/\r?\n$//;
        $l =~ s/^OGG \([^)]+\)\s+\d+>\s*//;
        $l =~ s/--.*$//;
        $l =~ s/^\s+//; $l =~ s/\s+$//;
        next if $l eq "" || $l =~ /^#/;
        $info{raw_count}++;

        # If a new statement starts while an un-semicoloned statement is still buffered, flush it first
        if ($buf ne "" && $l =~ /^(?:MAP|MAPEXCLUDE|REPLICAT|DBOPTIONS|REPERROR|BATCHSQL|DDL|DDLOPTIONS|GETTRUNCATES|ALLOWNOOPUPDATES|HANDLECOLLISIONS|USERIDALIAS|DISCARDFILE|SOURCECATALOG|MAP_PARALLELISM|APPLY_PARALLELISM|SPLIT_TRANS_RECS|CHUNK_SIZE|GROUPTRANSOPS|MAXTRANSOPS|EOFDELAYCSECS)\b/i) {
            my $op = () = ($buf =~ /\(/g);
            my $cp = () = ($buf =~ /\)/g);
            if ($op <= $cp) {
                $flush_stmt->($buf);
                $buf = "";
            }
        }

        $buf = ($buf ne "") ? ($buf . " " . $l) : $l;
        next if $buf =~ s/\s*&\s*$//;

        my $open_p  = () = ($buf =~ /\(/g);
        my $close_p = () = ($buf =~ /\)/g);
        next if $open_p > $close_p;

        # Only MAP (not MAPEXCLUDE) waits for trailing ';' across continuation lines
        next if $buf =~ /^MAP\b/i && $buf !~ /;\s*$/;

        $flush_stmt->($buf);
        $buf = "";
    }
    $flush_stmt->($buf) if $buf ne "";
    return \%info;
}

# Extract matching Replicat section from prod_replicat_params.cfg
my @prod_lines;
my $found_prod_sec = 0;
my @avail_prod_reps;
if (defined($prod_prm_file) && -f $prod_prm_file && open(my $pfh, '<', $prod_prm_file)) {
    my $cur_sec = "";
    my %seen_sec;
    while (my $l = <$pfh>) {
        $l =~ s/\r?\n$//;
        my $t = trim($l);
        next if $t eq "" || $t =~ /^#/;
        if ($t =~ /^\[([A-Za-z0-9_\$#]+)\]$/) {
            $cur_sec = uc($1);
            push @avail_prod_reps, $cur_sec unless $seen_sec{$cur_sec}++;
            next;
        }
        if ($t =~ /^REPLICAT\s+([A-Za-z0-9_\$#]+)\b/i) {
            $cur_sec = uc($1);
            push @avail_prod_reps, $cur_sec unless $seen_sec{$cur_sec}++;
            if ($cur_sec eq $rep_name) {
                $found_prod_sec = 1;
                push @prod_lines, $l;
            }
            next;
        }
        if ($cur_sec eq $rep_name) {
            $found_prod_sec = 1;
            push @prod_lines, $l;
        }
    }
    close($pfh);
}

# Read current Replicat .prm
my @cur_lines;
if (defined($cur_prm_file) && -s $cur_prm_file && open(my $cfh, '<', $cur_prm_file)) {
    @cur_lines = <$cfh>;
    close($cfh);
}

# Read live DBA_APPLY_PARAMETERS (fallback for effective DB values)
my %db_eff;
if (defined($cur_db_params_psv) && -s $cur_db_params_psv && open(my $dfh, '<', $cur_db_params_psv)) {
    while (my $l = <$dfh>) {
        $l =~ s/\r?\n$//;
        my ($p, $v, $u) = split(/\|/, $l, -1);
        next unless defined $p && defined $v;
        $db_eff{uc(trim($p))} = trim($v);
    }
    close($dfh);
}

open(my $ofh, '>', $out_psv) or die "Cannot write $out_psv: $!";
if (!$found_prod_sec || scalar(@prod_lines) == 0) {
    my $avail_str = @avail_prod_reps ? ("Found sections: " . join(", ", @avail_prod_reps)) : "File currently has no Prod Replicat blocks pasted yet";
    print $ofh join("|", "CONFIG", $rep_name, "NOT FOUND in Prod file", "Present locally", "WARN_UNCONFIGURED",
        "No [$rep_name] / REPLICAT $rep_name block found in $prod_prm_file ($avail_str). Paste Prod .prm parameters into that file.") . "\n";
    close($ofh);
    print "REP_PRM_CMP_EMPTY|0|0\n";
    exit 0;
}

my $P = parse_prm_lines(\@prod_lines);
my $C = parse_prm_lines(\@cur_lines);

# Infer Prod mode from parallel parameters
my $prod_is_par = (exists $P->{directives}{MAP_PARALLELISM} || exists $P->{directives}{APPLY_PARALLELISM}
                || exists $P->{directives}{SPLIT_TRANS_RECS} || exists $P->{directives}{CHUNK_SIZE}) ? 1 : 0;
my $cur_is_par  = ($cur_mode =~ /PARALLEL/ || exists $C->{directives}{MAP_PARALLELISM} || exists $C->{directives}{APPLY_PARALLELISM}
                || exists $C->{directives}{SPLIT_TRANS_RECS}) ? 1 : 0;

my ($alert_cnt, $warn_cnt) = (0, 0);

sub emit_row {
    my ($cat, $name, $pv, $cv, $st, $note) = @_;
    for my $s ($cat, $name, $pv, $cv, $st, $note) { $s = "" unless defined $s; $s =~ s/\|/;/g; }
    print $ofh join("|", $cat, $name, $pv, $cv, $st, $note) . "\n";
    $alert_cnt++ if $st eq "ALERT_MISMATCH";
    $warn_cnt++  if $st eq "WARN_DIFF";
}

# 1. Mode comparison
my $p_mode_lbl = $prod_is_par ? "PARALLEL" : "STANDARD (Non-Parallel)";
my $c_mode_lbl = ($cur_mode ne "UNKNOWN") ? $cur_mode : ($cur_is_par ? "PARALLEL" : "STANDARD");
if ($prod_is_par && !$cur_is_par) {
    emit_row("ARCHITECTURE", "REPLICAT_MODE", $p_mode_lbl, $c_mode_lbl, "ALERT_MISMATCH",
        "Prod uses PARALLEL parameters (MAP_PARALLELISM/SPLIT_TRANS_RECS) while current $rep_name is $c_mode_lbl!");
} elsif (!$prod_is_par && $cur_is_par) {
    emit_row("ARCHITECTURE", "REPLICAT_MODE", $p_mode_lbl, $c_mode_lbl, "WARN_DIFF",
        "Current $rep_name is Parallel while Prod .prm has no parallel directives");
} else {
    emit_row("ARCHITECTURE", "REPLICAT_MODE", $p_mode_lbl, $c_mode_lbl, "OK_MATCH", "Replicat architecture matches");
}

# 2. INTEGRATEDPARAMS comparison
my %all_ip = map { $_ => 1 } ("MAX_SGA_SIZE", "PARALLELISM", "MAX_PARALLELISM", "EAGER_SIZE", "BATCHSQL_MODE", "COMMIT_SERIALIZATION", "TXN_LCR_SPILL_THRESHOLD", keys %{$P->{int_params}}, keys %{$C->{int_params}});
for my $k (sort keys %all_ip) {
    my $pv = $P->{int_params}{$k};
    my $cv = $C->{int_params}{$k};
    next if !defined($pv) && !defined($cv);
    my $cv_eff = defined($cv) ? $cv : (exists $db_eff{$k} ? "$db_eff{$k} (DB default)" : "(Not set)");
    my $pv_disp = defined($pv) ? $pv : "(Not set)";
    if (defined($pv) && defined($cv) && uc($pv) eq uc($cv)) {
        emit_row("INTEGRATEDPARAMS", $k, $pv_disp, $cv_eff, "OK_MATCH", "Matches Prod");
    } elsif (defined($pv) && !defined($cv) && exists($db_eff{$k}) && uc($pv) eq uc($db_eff{$k})) {
        emit_row("INTEGRATEDPARAMS", $k, $pv_disp, $cv_eff, "OK_MATCH", "Matches Prod via DB effective value");
    } else {
        my $st = ($k =~ /^(MAX_SGA_SIZE|PARALLELISM|EAGER_SIZE|TXN_LCR_SPILL_THRESHOLD|BATCHSQL_MODE)$/) ? "ALERT_MISMATCH" : "WARN_DIFF";
        emit_row("INTEGRATEDPARAMS", $k, $pv_disp, $cv_eff, $st, "Parameter differs from Prod!");
    }
}

# 3. Performance, Parallelism & Behavior directives
my @PERF_KEYS = (
    "MAP_PARALLELISM", "APPLY_PARALLELISM", "SPLIT_TRANS_RECS", "CHUNK_SIZE",
    "BATCHSQL", "GROUPTRANSOPS", "MAXTRANSOPS", "EOFDELAYCSECS",
    "GETTRUNCATES", "ALLOWNOOPUPDATES", "HANDLECOLLISIONS", "REPERROR", "DDL", "DDLOPTIONS"
);
my %ENV_ONLY = map { $_ => 1 } ("USERIDALIAS", "DISCARDFILE", "SOURCECATALOG", "REPORTCOUNT", "CHECKPOINTTABLE");
my %seen_d;
for my $k (@PERF_KEYS, sort keys %{$P->{directives}}, sort keys %{$C->{directives}}) {
    next if $seen_d{$k}++;
    my $pv = $P->{directives}{$k};
    my $cv = $C->{directives}{$k};
    next if !defined($pv) && !defined($cv);
    my $p_d = defined($pv) ? $pv : "(Not set)";
    my $c_d = defined($cv) ? $cv : "(Not set)";
    if ($ENV_ONLY{$k}) {
        my $st = (uc($p_d) eq uc($c_d)) ? "OK_MATCH" : "INFO_ENV";
        emit_row("ENV_DIRECTIVE", $k, $p_d, $c_d, $st, ($st eq "INFO_ENV" ? "Expected env-specific difference" : "Matches Prod"));
    } elsif (uc($p_d) eq uc($c_d)) {
        emit_row("DIRECTIVE", $k, $p_d, $c_d, "OK_MATCH", "Matches Prod");
    } else {
        my $st = ($k =~ /^(MAP_PARALLELISM|APPLY_PARALLELISM|SPLIT_TRANS_RECS|CHUNK_SIZE|BATCHSQL|GETTRUNCATES|HANDLECOLLISIONS|REPERROR)$/) ? "ALERT_MISMATCH" : "WARN_DIFF";
        emit_row("DIRECTIVE", $k, $p_d, $c_d, $st, "Performance/behavior directive differs from Prod!");
    }
}

# 4. DBOPTIONS flags (SUPPRESSTRIGGERS, DEFERREFCONST)
for my $fl ("SUPPRESSTRIGGERS", "DEFERREFCONST") {
    my $pv = $P->{dboptions}{$fl} || "(Not set)";
    my $cv = $C->{dboptions}{$fl} || "(Not set)";
    next if $pv eq "(Not set)" && $cv eq "(Not set)";
    if ($pv eq $cv) {
        emit_row("DBOPTIONS", $fl, $pv, $cv, "OK_MATCH", "Matches Prod");
    } else {
        emit_row("DBOPTIONS", $fl, $pv, $cv, "ALERT_MISMATCH", "Constraint/trigger suppression differs from Prod!");
    }
}

# 5. Table KEYCOLS differences (HIGH PRIORITY!)
my %all_kc = map { $_ => 1 } (keys %{$P->{map_keycols}}, keys %{$C->{map_keycols}});
for my $t (sort keys %all_kc) {
    my $pv = $P->{map_keycols}{$t} || "(No KEYCOLS)";
    my $cv = $C->{map_keycols}{$t} || "(No KEYCOLS)";
    if (uc($pv) eq uc($cv)) {
        emit_row("MAP_KEYCOLS", $t, $pv, $cv, "OK_MATCH", "KEYCOLS matches Prod");
    } else {
        emit_row("MAP_KEYCOLS", $t, $pv, $cv, "ALERT_MISMATCH", "KEYCOLS mismatch! Missing/different KEYCOLS can cause FTS & massive lag.");
    }
}

# 6. MAPEXCLUDE differences
my %all_ex = map { $_ => 1 } (keys %{$P->{map_excludes}}, keys %{$C->{map_excludes}});
for my $t (sort keys %all_ex) {
    my $pv = $P->{map_excludes}{$t} ? "EXCLUDED" : "Included";
    my $cv = $C->{map_excludes}{$t} ? "EXCLUDED" : "Included";
    if ($pv eq $cv) {
        emit_row("MAPEXCLUDE", $t, $pv, $cv, "OK_MATCH", "Matches Prod");
    } else {
        emit_row("MAPEXCLUDE", $t, $pv, $cv, "ALERT_MISMATCH", "Table exclusion differs from Prod!");
    }
}

close($ofh);
print "REP_PRM_CMP_OK|$alert_cnt|$warn_cnt\n";
exit 0;
EOF_PERL_REPPRMCMP

# Native AIX Perl: KEYCOLS & Disable Constraints Advisor (v10.15)
# Parses either structured SQL output (SECTION:TABLE_STATS / COLUMNS / INDEXES / CONSTRAINTS / TRIGGERS)
# OR raw DDL / Toad / SQL Developer CREATE TABLE + CREATE INDEX + ALTER TABLE text files!
cat << 'EOF_PERL_KEYCOL' > "${WORKDIR}/analyze_keycols_constraints.pl"
use strict;
use warnings;

my ($input_file, $target_tbl, $out_file) = @ARGV;
$target_tbl = uc($target_tbl || "OWNER.TABLE");

sub trim {
    my ($s) = @_;
    return "" unless defined $s;
    $s =~ s/^\s+//; $s =~ s/\s+$//;
    return $s;
}

if (!defined($input_file) || !-s $input_file) {
    die "ERROR: Table/index structure file not found or empty: $input_file\n";
}

open(my $fh, '<', $input_file) or die "Cannot open $input_file: $!\n";
my @lines = <$fh>;
close($fh);

my ($num_rows, $last_analyzed, $partitioned) = (0, "N/A", "NO");
my @columns;       # { id, name, dtype, nullable, ndv, nulls }
my %col_by_name;
my @indexes;       # { name, uniq, itype, status, dkeys, rows, cols_arr }
my @constraints;   # { scope(SELF|CHILD), owner, tbl, name, ctype, status, validated, r_owner, r_cons, cols_str }
my @triggers;      # { owner, name, ttype, status }

my $sec = "";
my $is_structured = 0;

for my $raw (@lines) {
    my $l = $raw;
    $l =~ s/\r?\n$//;
    my $t = trim($l);
    next if $t eq "" || $t =~ /^(ORA-|SP2-)/;

    if ($t =~ /^SECTION:([A-Z_]+)/) {
        $sec = $1;
        $is_structured = 1;
        next;
    }

    if ($is_structured && $t =~ /\|/) {
        my @c = map { trim($_) } split(/\|/, $t, -1);
        if ($sec eq "TABLE_STATS" && scalar(@c) >= 4) {
            $target_tbl    = uc("$c[0].$c[1]") if $c[0] ne "" && $c[1] ne "";
            $num_rows      = ($c[2] =~ /^[0-9.]+$/) ? $c[2] + 0 : 0;
            $last_analyzed = $c[3] || "N/A";
            $partitioned   = $c[4] || "NO";
        } elsif ($sec eq "COLUMNS" && scalar(@c) >= 4) {
            my $col = {
                id       => ($c[0] =~ /^[0-9]+$/) ? $c[0] + 0 : scalar(@columns) + 1,
                name     => uc($c[1]),
                dtype    => uc($c[2]),
                nullable => uc($c[3]),
                ndv      => (defined($c[4]) && $c[4] =~ /^[0-9.]+$/) ? $c[4] + 0 : 0,
                nulls    => (defined($c[5]) && $c[5] =~ /^[0-9.]+$/) ? $c[5] + 0 : 0,
            };
            push @columns, $col;
            $col_by_name{$col->{name}} = $col;
        } elsif ($sec eq "INDEXES" && scalar(@c) >= 7) {
            my @ic = grep { $_ ne "" } map { uc(trim($_)) } split(/,/, $c[6]);
            push @indexes, {
                name     => uc($c[0]),
                uniq     => uc($c[1]),
                itype    => uc($c[2]),
                status   => uc($c[3]),
                dkeys    => ($c[4] =~ /^[0-9.]+$/) ? $c[4] + 0 : 0,
                rows     => ($c[5] =~ /^[0-9.]+$/) ? $c[5] + 0 : 0,
                cols_arr => \@ic,
                cols_str => join(", ", @ic),
            };
        } elsif ($sec eq "CONSTRAINTS" && scalar(@c) >= 9) {
            push @constraints, {
                scope     => uc($c[0]),
                owner     => uc($c[1]),
                tbl       => uc($c[2]),
                name      => uc($c[3]),
                ctype     => uc($c[4]),
                status    => uc($c[5]),
                validated => uc($c[6]),
                r_owner   => uc($c[7] || ""),
                r_cons    => uc($c[8] || ""),
                cols_str  => uc($c[9] || ""),
            };
        } elsif ($sec eq "TRIGGERS" && scalar(@c) >= 4) {
            push @triggers, {
                owner  => uc($c[0]),
                name   => uc($c[1]),
                ttype  => uc($c[2]),
                status => uc($c[3]),
            };
        }
    }
}

# Fallback parser for raw DDL / Toad / SQL Developer dumps (CREATE TABLE, CREATE INDEX, ALTER TABLE)
if (!$is_structured) {
    my $full = join("\n", @lines);
    if ($full =~ /CREATE\s+TABLE\s+("?[A-Za-z0-9_\$#]+"?(?:\."?[A-Za-z0-9_\$#]+"?)?)\s*\((.*)\)\s*(?:SEGMENT|PCTFREE|TABLESPACE|PARTITION|;)/si) {
        my ($tn, $body) = ($1, $2);
        $tn =~ s/"//g;
        $target_tbl = uc($tn) if $tn ne "";
        my $cid = 1;
        for my $ln (split(/\n/, $body)) {
            $ln = trim($ln);
            next if $ln eq "" || $ln =~ /^--/;
            if ($ln =~ /^(?:CONSTRAINT\s+"?([A-Za-z0-9_\$#]+)"?\s+)?(PRIMARY\s+KEY|UNIQUE|FOREIGN\s+KEY|CHECK)\s*\(([^)]+)\)/i) {
                my ($ct, $cc) = (uc($2), uc($3)); my $cn = uc($1 || "INLINE_$ct");
                $cc =~ s/"//g;
                my $code = ($ct =~ /PRIMARY/) ? "P" : (($ct =~ /UNIQUE/) ? "U" : (($ct =~ /FOREIGN/) ? "R" : "C"));
                push @constraints, { scope => "SELF", owner => "", tbl => $target_tbl, name => $cn, ctype => $code, status => "ENABLED", validated => "VALIDATED", r_owner => "", r_cons => "", cols_str => trim($cc) };
                next;
            }
            if ($ln =~ /^"?([A-Za-z0-9_\$#]+)"?\s+([A-Za-z0-9_]+(?:\s*\([^)]+\))?)(.*)$/) {
                my ($cname, $dtype, $rest) = (uc($1), uc($2), uc($3));
                next if $cname =~ /^(CONSTRAINT|PRIMARY|UNIQUE|FOREIGN|CHECK|SUPPLEMENTAL)$/;
                my $nn = ($rest =~ /NOT\s+NULL/) ? "N" : "Y";
                my $col = { id => $cid++, name => $cname, dtype => $dtype, nullable => $nn, ndv => 0, nulls => 0 };
                push @columns, $col;
                $col_by_name{$cname} = $col;
            }
        }
    }
    while ($full =~ /CREATE\s+(UNIQUE\s+)?(?:BITMAP\s+)?INDEX\s+(?:"?[A-Za-z0-9_\$#]+"?\.)?"?([A-Za-z0-9_\$#]+)"?\s+ON\s+(?:"?[A-Za-z0-9_\$#]+"?\.)?"?[A-Za-z0-9_\$#]+"?\s*\(([^)]+)\)/gsi) {
        my ($u, $iname, $cols) = (defined($1) ? "UNIQUE" : "NONUNIQUE", uc($2), uc($3));
        $cols =~ s/"//g; $cols =~ s/\b(?:ASC|DESC)\b//gi;
        my @ic = grep { $_ ne "" } map { trim($_) } split(/,/, $cols);
        push @indexes, { name => $iname, uniq => $u, itype => "NORMAL", status => "VALID", dkeys => 0, rows => 0, cols_arr => \@ic, cols_str => join(", ", @ic) };
    }
    while ($full =~ /ALTER\s+TABLE\s+("?[A-Za-z0-9_\$#]+"?(?:\."?[A-Za-z0-9_\$#]+"?)?)\s+ADD\s+(?:CONSTRAINT\s+"?([A-Za-z0-9_\$#]+)"?\s+)?(PRIMARY\s+KEY|UNIQUE|FOREIGN\s+KEY|CHECK)\s*\(([^)]+)\)/gsi) {
        my ($tn, $cn, $ct, $cc) = (uc($1), uc($2 || "CONS"), uc($3), uc($4));
        $tn =~ s/"//g; $cc =~ s/"//g;
        my $code = ($ct =~ /PRIMARY/) ? "P" : (($ct =~ /UNIQUE/) ? "U" : (($ct =~ /FOREIGN/) ? "R" : "C"));
        push @constraints, { scope => "SELF", owner => "", tbl => $tn, name => $cn, ctype => $code, status => "ENABLED", validated => "VALIDATED", r_owner => "", r_cons => "", cols_str => trim($cc) };
    }
}

sub is_bad_keycol_type {
    my ($dt) = @_;
    return 1 if defined($dt) && $dt =~ /^(CLOB|BLOB|NCLOB|BFILE|LONG|RAW|XMLTYPE|SDO_GEOMETRY)/i;
    return 0;
}

# ==============================================================================
# 1. DETERMINE BEST KEYCOLS RECOMMENDATION
# ==============================================================================
my @pk_cons  = grep { $_->{scope} eq "SELF" && $_->{ctype} eq "P" } @constraints;
my @uk_cons  = grep { $_->{scope} eq "SELF" && $_->{ctype} eq "U" } @constraints;
my @uniq_idx = grep { $_->{uniq} eq "UNIQUE" && $_->{status} ne "UNUSABLE" } @indexes;
my @nonu_idx = grep { $_->{uniq} ne "UNIQUE" && $_->{status} ne "UNUSABLE" } @indexes;

my ($rec_keycols, $kc_basis, $kc_verify_needed, $need_new_idx) = ("", "", 0, 0);
my @kc_cols;

if (@pk_cons && $pk_cons[0]{cols_str} ne "") {
    @kc_cols = grep { $_ ne "" } map { trim($_) } split(/,/, $pk_cons[0]{cols_str});
    $rec_keycols = join(", ", @kc_cols);
    $kc_basis = "Existing PRIMARY KEY ($pk_cons[0]{name}) - Status: $pk_cons[0]{status}/$pk_cons[0]{validated}.";
    $kc_verify_needed = ($pk_cons[0]{status} ne "ENABLED" || $pk_cons[0]{validated} ne "VALIDATED") ? 1 : 0;
} elsif (@uniq_idx) {
    @uniq_idx = sort { scalar(@{$a->{cols_arr}}) <=> scalar(@{$b->{cols_arr}}) } @uniq_idx;
    @kc_cols = grep { !is_bad_keycol_type($col_by_name{$_}{dtype}) } @{$uniq_idx[0]{cols_arr}};
    $rec_keycols = join(", ", @kc_cols);
    $kc_basis = "Existing UNIQUE INDEX ($uniq_idx[0]{name}) - shortest unique key; adding KEYCOLS guarantees OGG uses this exact index even if columns are nullable.";
} elsif (@uk_cons && $uk_cons[0]{cols_str} ne "") {
    @kc_cols = grep { $_ ne "" } map { trim($_) } split(/,/, $uk_cons[0]{cols_str});
    $rec_keycols = join(", ", @kc_cols);
    $kc_basis = "Existing UNIQUE CONSTRAINT ($uk_cons[0]{name}).";
} elsif (@nonu_idx) {
    # Pick best non-unique index (highest distinct_keys / most selective composite key)
    @nonu_idx = sort { ($b->{dkeys} <=> $a->{dkeys}) || (scalar(@{$b->{cols_arr}}) <=> scalar(@{$a->{cols_arr}})) } @nonu_idx;
    @kc_cols = grep { !is_bad_keycol_type($col_by_name{$_}{dtype}) } @{$nonu_idx[0]{cols_arr}};
    $rec_keycols = join(", ", @kc_cols);
    $kc_basis = sprintf("NO PK/UNIQUE INDEX FOUND! Best existing index is NON-UNIQUE %s (%s; distinct_keys=%d vs num_rows=%d). MUST verify uniqueness before deploying KEYCOLS!",
                        $nonu_idx[0]{name}, $nonu_idx[0]{cols_str}, $nonu_idx[0]{dkeys}, $num_rows);
    $kc_verify_needed = 1;
} else {
    # No indexes at all! Pick NOT NULL high-NDV columns (up to 4)
    my @cands = grep { !is_bad_keycol_type($_->{dtype}) } @columns;
    @cands = sort {
        (($b->{nullable} eq "N" ? 1 : 0) <=> ($a->{nullable} eq "N" ? 1 : 0))
        || ($b->{ndv} <=> $a->{ndv})
        || ($a->{id} <=> $b->{id})
    } @cands;
    my $lim = (scalar(@cands) > 4) ? 3 : $#cands;
    @kc_cols = map { $_->{name} } @cands[0 .. $lim] if $lim >= 0;
    $rec_keycols = join(", ", @kc_cols);
    $kc_basis = "CRITICAL: TABLE HAS NO INDEXES AT ALL (causes Full Table Scan on every UPDATE/DELETE)! Selected top NOT NULL / highest-NDV candidate columns. You MUST create a supporting index AND verify uniqueness!";
    $kc_verify_needed = 1;
    $need_new_idx = 1;
}

# Check whether any existing index leads with the recommended KEYCOLS
my $has_supporting_idx = 0;
for my $ix (@indexes) {
    next if $ix->{status} eq "UNUSABLE";
    next unless scalar(@{$ix->{cols_arr}}) >= 1 && scalar(@kc_cols) >= 1;
    if ($ix->{cols_arr}[0] eq $kc_cols[0]) {
        $has_supporting_idx = 1;
        last;
    }
}
$need_new_idx = 1 if !$has_supporting_idx && scalar(@kc_cols) > 0;

# ==============================================================================
# 2. EVALUATE CONSTRAINTS TO DISABLE (AND PROTECT PK/UK INDEXES!)
# ==============================================================================
my @fk_self_en  = grep { $_->{scope} eq "SELF"  && $_->{ctype} eq "R" && $_->{status} eq "ENABLED" } @constraints;
my @fk_child_en = grep { $_->{scope} eq "CHILD" && $_->{ctype} eq "R" && $_->{status} eq "ENABLED" } @constraints;
my @chk_self_en = grep { $_->{scope} eq "SELF"  && $_->{ctype} eq "C" && $_->{status} eq "ENABLED" && $_->{name} !~ /^SYS_C\d+$/ } @constraints;
my @trig_en     = grep { $_->{status} eq "ENABLED" } @triggers;

my ($own, $tnm) = split(/\./, $target_tbl, 2);
$tnm = $own if !defined($tnm) || $tnm eq "";
my $idx_short = substr($tnm, 0, 22);

# Build consolidated advisory report
my @out;
push @out, "==========================================================================";
push @out, " KEYCOLS & DISABLE CONSTRAINTS SPEEDUP ADVISORY: $target_tbl";
push @out, "==========================================================================";
push @out, sprintf(" Table Stats   : Rows=%d | Last Analyzed=%s | Partitioned=%s | Indexes=%d | Constraints=%d | Enabled Triggers=%d",
                   $num_rows, $last_analyzed, $partitioned, scalar(@indexes), scalar(@constraints), scalar(@trig_en));
push @out, "--------------------------------------------------------------------------";
push @out, "";
push @out, ">>> [1] TABLE INDEX INVENTORY (" . scalar(@indexes) . " index(es)):";
if (@indexes) {
    for my $ix (@indexes) {
        push @out, sprintf("    %-30s %-10s %-8s DKEYS=%-10d COLS=(%s)", $ix->{name}, $ix->{uniq}, $ix->{status}, $ix->{dkeys}, $ix->{cols_str});
    }
    if (scalar(@indexes) >= 6) {
        push @out, "";
        push @out, "    [ALERT - HIGH INDEX COUNT] Table has " . scalar(@indexes) . " indexes! Each DELETE/UPDATE must maintain all " . scalar(@indexes) . " indexes, multiplying UNDO/REDO by ~" . (scalar(@indexes) + 1) . "x. Check if unused reporting indexes can be dropped or made UNUSABLE during bulk catch-up.";
    }
} else {
    push @out, "    [ALERT] NO INDEXES FOUND on $target_tbl! Every GoldenGate UPDATE/DELETE does a FULL TABLE SCAN.";
}

push @out, "";
push @out, ">>> [2] RECOMMENDED KEYCOLS CONFIGURATION (Replicat .prm):";
if ($rec_keycols ne "") {
    push @out, "    Basis : $kc_basis";
    push @out, "";
    push @out, "    1) Place this explicit MAP line ABOVE any wildcard MAP in your Replicat .prm:";
    push @out, "       MAP $target_tbl, TARGET $target_tbl, KEYCOLS ($rec_keycols);";
    if ($kc_verify_needed) {
        push @out, "";
        push @out, "    2) [REQUIRED SAFETY CHECK] Run this SQL on Source/Target DB FIRST to prove KEYCOLS uniqueness";
        push @out, "       (MUST return 0 rows! Non-unique KEYCOLS causes wrong-row deletes or ORA-01403/ORA-26787):";
        push @out, "       SELECT $rec_keycols, COUNT(*) FROM $target_tbl";
        push @out, "       GROUP BY $rec_keycols HAVING COUNT(*) > 1 FETCH FIRST 10 ROWS ONLY;";
        push @out, "       (Also ensure ADD TRANDATA $target_tbl, COLS ($rec_keycols) is enabled on Source Extract if not all key columns are logged!)";
    }
    if ($need_new_idx) {
        push @out, "";
        push @out, "    3) [CRITICAL - MISSING SUPPORTING INDEX] KEYCOLS alone will still Full Scan without a matching index!";
        push @out, "       Create this index ONLINE on Target DB (once current lock clears):";
        push @out, "       CREATE INDEX ${own}.IX_GG_${idx_short} ON ${target_tbl} ($rec_keycols) ONLINE PARALLEL 4;";
        push @out, "       ALTER INDEX ${own}.IX_GG_${idx_short} NOPARALLEL;";
    }
} else {
    push @out, "    [WARN] Could not parse columns from uploaded file. Re-run the provided SQL query and re-upload.";
}

push @out, "";
push @out, ">>> [3] DISABLE CONSTRAINTS & TRIGGERS PLAN (For Catch-Up Speedup):";
if (@fk_self_en || @fk_child_en || @chk_self_en) {
    push @out, "    --- A. Commands to DISABLE Foreign Key / Check Constraints Before Catch-Up ---";
    for my $c (@fk_child_en) {
        push @out, "    -- [CHILD FK REFERENCING $target_tbl -> prevents full scan/lock on child table during DELETE!]";
        push @out, "    ALTER TABLE $c->{owner}.$c->{tbl} DISABLE CONSTRAINT $c->{name};";
    }
    for my $c (@fk_self_en) {
        push @out, "    -- [OUTGOING FK on $target_tbl -> eliminates parent lookup per row]";
        push @out, "    ALTER TABLE $target_tbl DISABLE CONSTRAINT $c->{name};";
    }
    for my $c (@chk_self_en) {
        push @out, "    -- [NAMED CHECK CONSTRAINT on $target_tbl]";
        push @out, "    ALTER TABLE $target_tbl DISABLE CONSTRAINT $c->{name};";
    }
    push @out, "";
    push @out, "    --- B. Commands to RE-ENABLE Constraints IMMEDIATELY After Lag Hits 00:00:00 ---";
    for my $c (@fk_self_en, @chk_self_en) {
        push @out, "    ALTER TABLE $target_tbl ENABLE NOVALIDATE CONSTRAINT $c->{name};";
    }
    for my $c (@fk_child_en) {
        push @out, "    ALTER TABLE $c->{owner}.$c->{tbl} ENABLE NOVALIDATE CONSTRAINT $c->{name};";
    }
    push @out, "    -- (Optional full audit after business hours: replace NOVALIDATE with VALIDATE)";
} else {
    push @out, "    [INFO] No enabled Foreign Key (R) or named Check (C) constraints found on or referencing $target_tbl.";
    push @out, "           Therefore, disabling constraints will NOT help this table -- focus on KEYCOLS + Indexing + Parallel Replicat!";
}

if (@pk_cons || @uk_cons) {
    push @out, "";
    push @out, "    [SAFETY GUARDRAIL - DO NOT DISABLE PRIMARY/UNIQUE KEY CONSTRAINTS]:";
    for my $c (@pk_cons, @uk_cons) {
        push @out, "      KEEP ENABLED: $c->{name} (Type=$c->{ctype}, Cols=$c->{cols_str}) -- disabling a PK/UK can DROP its unique index and make GoldenGate DELETE/UPDATE 100x SLOWER!";
    }
    push @out, "      (Only if you must temporarily bypass duplicate PK checks, use KEEP INDEX: ALTER TABLE $target_tbl DISABLE CONSTRAINT <PK> KEEP INDEX;)";
}

if (@trig_en) {
    push @out, "";
    push @out, "    --- C. Enabled Triggers Detected on $target_tbl (" . scalar(@trig_en) . ") ---";
    push @out, "    [ALERT] Enabled target triggers fire on EVERY replicated row unless DBOPTIONS SUPPRESSTRIGGERS is set!";
    for my $tr (@trig_en) {
        push @out, "    ALTER TRIGGER $tr->{owner}.$tr->{name} DISABLE;   -- Re-enable after catch-up or use DBOPTIONS SUPPRESSTRIGGERS";
    }
}

push @out, "";
push @out, ">>> [4] OPTIONAL GOLDENGATE ALTERNATIVE (Zero DDL):";
push @out, "    - Add DBOPTIONS DEFERREFCONST (defers FK checking to commit) & DBOPTIONS SUPPRESSTRIGGERS in Replicat .prm.";
push @out, "    - For multi-million-row single transactions, convert INTEGRATED -> PARALLEL INTEGRATED with SPLIT_TRANS_RECS 50000.";
push @out, "==========================================================================";

open(my $ofh, '>', $out_file) or die "Cannot write $out_file: $!";
for my $l (@out) { print $ofh "$l\n"; }
close($ofh);

for my $l (@out) { print "$l\n"; }
EOF_PERL_KEYCOL

# Native AIX Perl: Active Transaction 5s Movement, Last Completed Transaction & DO-NOT-RESTART Guard (v10.16)
cat << 'EOF_PERL_TXNPROG' > "${WORKDIR}/analyze_txn_progress.pl"
use strict;
use warnings;

my ($stats_dir, $rep_short, $apply_name, $probe_sec) = @ARGV;
$rep_short  = uc($rep_short || "");
$apply_name = uc($apply_name || "");
$probe_sec  = (defined($probe_sec) && $probe_sec =~ /^[0-9.]+$/ && ($probe_sec + 0) > 0) ? ($probe_sec + 0) : 5;

sub num {
    my ($v) = @_;
    return 0 unless defined $v;
    $v =~ s/^\s+//; $v =~ s/\s+$//; $v =~ s/^\./0./; $v =~ s/^-\./-0./;
    return ($v =~ /^-?[0-9]+(\.[0-9]+)?$/) ? ($v + 0) : 0;
}

sub fmt_hms {
    my ($sec) = @_;
    return "N/A" if !defined($sec) || $sec < 0;
    my $s = int($sec + 0.5);
    return sprintf("%02d:%02d:%02d", int($s / 3600), int(($s % 3600) / 60), $s % 60);
}

sub fmt_commas {
    my ($n) = @_;
    $n = 0 unless defined $n;
    my $s = sprintf("%d", int($n + 0.5));
    while ($s =~ s/^(-?\d+)(\d{3})/$1,$2/) {}
    return $s;
}

sub read_psv {
    my ($f) = @_;
    my @rows;
    return @rows unless defined($f) && -s $f;
    open(my $fh, '<', $f) or return @rows;
    while (my $l = <$fh>) {
        $l =~ s/\r?\n$//;
        next if $l =~ /^\s*$/ || $l =~ /^(ORA-|SP2-)/ || $l !~ /\|/;
        my @c = split(/\|/, $l, -1);
        for my $v (@c) { $v =~ s/^\s+//; $v =~ s/\s+$//; }
        push @rows, \@c;
    }
    close($fh);
    return @rows;
}

# Read checkpoint metadata for trail/RBA context in DO-NOT-RESTART alert
my @chk = read_psv("$stats_dir/00_chkpt_assessment.psv");
my ($chk_trail, $chk_rba, $chk_ts, $chk_since_s, $chk_since_hms, $chk_status) = ("N/A", "N/A", "N/A", 0, "N/A", "UNKNOWN");
if (@chk) {
    $chk_status    = $chk[0][1] || "UNKNOWN";
    $chk_trail     = $chk[0][2] || "N/A";
    $chk_rba       = $chk[0][4] || "N/A";
    $chk_ts        = $chk[0][5] || "N/A";
    $chk_since_hms = $chk[0][7] || "N/A";
    $chk_since_s   = num($chk[0][14]);
}

# Read 15b_current_txn_detail.psv (T1):
# 0:SRVID|1:SID|2:SERIAL#|3:STATE|4:GG_TXN_ID|5:MSG_SEQ|6:TOT_MSGS_APPL|7:ELAP_APPLY_S|
# 8:DB_XID|9:TXN_START_TS|10:TXN_ELAP_SEC|11:USED_UREC|12:USED_UNDO_MB|13:TOT_BUF_LCRS|
# 14:SQL_ID|15:TABLE|16:EVENT|17:BLK_SID|18:BUFFER_GETS|19:ROWS_PROC|20:EXECS|
# 21:APPLY_TIME|22:APPL_MSG_CREATE_TS|23:DB_EPOCH_SEC
my @t1_rows = read_psv("$stats_dir/15b_current_txn_detail.psv");

# Read 15c_current_txn_probe2.psv (T2, ~5s later):
# 0:SRVID|1:SID|2:STATE|3:GG_TXN_ID|4:MSG_SEQ|5:TOT_MSGS_APPL|6:USED_UREC|7:USED_UNDO_MB|
# 8:SQL_ID|9:EVENT|10:BLK_SID|11:BUFFER_GETS|12:ROWS_PROC|13:EXECS|14:DB_EPOCH_SEC
my %t2_by_sid;
for my $r (read_psv("$stats_dir/15c_current_txn_probe2.psv")) {
    $t2_by_sid{$r->[1]} = $r;
}

# Read 15e_coord_last_commit.psv:
# 0:APPLY_NAME|1:STATE|2:LWM_TIME|3:LWM_MSG_CREATE|4:HWM_MSG_CREATE|5:TOT_APPLIED|6:STARTUP_TS|7:ELAP_SCHED_S
my @coord_c = read_psv("$stats_dir/15e_coord_last_commit.psv");

# Read 15d_last_txn_history.psv (ASH recent distinct TXNs on apply servers):
# 0:SRC|1:SID|2:SERIAL#|3:XID|4:SQL_ID|5:TABLE|6:FIRST_SEEN|7:LAST_SEEN|8:DUR_SEC|9:SAMPLES|10:ROWS_EST|11:TOP_EVENT
my @ash_txns = read_psv("$stats_dir/15d_last_txn_history.psv");

my @active_txns;
my %active_xid_set;
my %active_sid_set;
my $last_worker_commit_ts = "N/A";
my $last_worker_src_ts    = "N/A";
my $tot_worker_msgs       = 0;
my $tot_worker_elap_s     = 0;

for my $r (@t1_rows) {
    my $srvid   = $r->[0];
    my $sid     = $r->[1];
    my $ser     = $r->[2];
    my $state   = $r->[3];
    my $gg_txn  = $r->[4] || "-";
    my $mseq1   = num($r->[5]);
    my $totm1   = num($r->[6]);
    my $elap_a  = num($r->[7]);
    my $db_xid  = $r->[8] || "-";
    my $tstart  = $r->[9] || "N/A";
    my $telap_s = num($r->[10]);
    my $urec1   = num($r->[11]);
    my $umb1    = num($r->[12]);
    my $tbuf    = num($r->[13]);
    my $sql_id  = $r->[14] || "-";
    my $tbl     = $r->[15] || "N/A";
    my $ev      = $r->[16] || "-";
    my $blk     = $r->[17] || "-";
    my $bg1     = num($r->[18]);
    my $rp1     = num($r->[19]);
    my $ex1     = num($r->[20]);
    my $atime   = $r->[21] || "N/A";
    my $amsg_ts = $r->[22] || "N/A";
    my $ep1     = num($r->[23]);

    $tot_worker_msgs   += $totm1;
    $tot_worker_elap_s += $elap_a;
    if ($atime ne "N/A" && ($last_worker_commit_ts eq "N/A" || $atime gt $last_worker_commit_ts)) {
        $last_worker_commit_ts = $atime;
        $last_worker_src_ts    = $amsg_ts;
    }

    my $is_active = ($state =~ /EXECUTE/i || $urec1 > 0 || ($gg_txn ne "-" && $gg_txn ne "")) ? 1 : 0;
    next unless $is_active;

    $active_sid_set{$sid} = 1;
    $active_xid_set{uc($db_xid)} = 1 if $db_xid ne "-";

    # Compute 5-second micro-probe movement delta
    my ($dt, $d_lcr, $d_urec, $d_bg, $d_rows, $move_badge, $move_detail) = ($probe_sec, 0, 0, 0, 0, "ACTIVE (NO PROBE)", "Executing transaction");
    my ($cur_mseq, $cur_urec, $cur_umb, $cur_ev, $cur_blk) = ($mseq1, $urec1, $umb1, $ev, $blk);

    if (exists $t2_by_sid{$sid}) {
        my $r2 = $t2_by_sid{$sid};
        my $ep2 = num($r2->[14]);
        $dt = ($ep2 > $ep1 && ($ep2 - $ep1) >= 1) ? ($ep2 - $ep1) : $probe_sec;
        $dt = 1 if $dt <= 0;

        my $mseq2 = num($r2->[4]);
        my $totm2 = num($r2->[5]);
        my $urec2 = num($r2->[6]);
        my $umb2  = num($r2->[7]);
        my $sql2  = $r2->[8] || $sql_id;
        $cur_ev   = $r2->[9] || $ev;
        $cur_blk  = $r2->[10] || $blk;
        my $bg2   = num($r2->[11]);
        my $rp2   = num($r2->[12]);

        $cur_mseq = $mseq2 if $mseq2 > 0;
        $cur_urec = $urec2 if $urec2 > 0;
        $cur_umb  = $umb2  if $umb2  > 0;

        $d_lcr  = ($mseq2 > $mseq1) ? ($mseq2 - $mseq1) : (($totm2 > $totm1) ? ($totm2 - $totm1) : 0);
        $d_urec = ($urec2 >= $urec1) ? ($urec2 - $urec1) : $urec2;
        $d_bg   = ($sql2 eq $sql_id && $bg2 >= $bg1) ? ($bg2 - $bg1) : 0;
        $d_rows = ($sql2 eq $sql_id && $rp2 >= $rp1) ? ($rp2 - $rp1) : 0;

        my $lcr_s  = $d_lcr  / $dt;
        my $urec_s = $d_urec / $dt;
        my $bg_s   = $d_bg   / $dt;
        my $row_s  = $d_rows / $dt;

        if ($d_lcr > 0 || $d_urec > 0 || $d_rows > 0) {
            $move_badge  = "MOVING (ACTIVE)";
            $move_detail = sprintf(
                "Actively progressing over %.0fs probe: +%s LCRs (%.1f/s), +%s Undo Recs (%.1f/s), +%s SQL Rows (%.1f/s), %s BufGets/s",
                $dt, fmt_commas($d_lcr), $lcr_s, fmt_commas($d_urec), $urec_s, fmt_commas($d_rows), $row_s, fmt_commas($bg_s)
            );
        } elsif ($d_bg >= 500) {
            $move_badge  = "SLOW SQL SCAN (MOVING SLOWLY)";
            $move_detail = sprintf(
                "Burning %s Buffer Gets/sec on SQL_ID %s with 0 new Undo/LCRs in %.0fs (likely Full Table Scan or wide index scan inside a single array batch!)",
                fmt_commas($bg_s), $sql_id, $dt
            );
        } else {
            $move_badge  = "STALLED / WAITING (0 PROGRESS IN ${dt}s)";
            $move_detail = sprintf(
                "0 LCR, 0 Undo & 0 Buffer Get delta over %.0fs! Current Wait: %s%s",
                $dt, $cur_ev, ($cur_blk ne "-" && $cur_blk ne "0" ? " (BLOCKED BY SID $cur_blk!)" : "")
            );
        }
    }

    my $avg_row_s = ($telap_s > 0 && $cur_mseq > 0) ? ($cur_mseq / $telap_s) : 0;
    my $avg_ur_s  = ($telap_s > 0 && $cur_urec > 0) ? ($cur_urec / $telap_s) : 0;

    push @active_txns, {
        srvid       => $srvid,
        sid         => $sid,
        ser         => $ser,
        state       => $state,
        gg_txn      => $gg_txn,
        db_xid      => $db_xid,
        tstart      => $tstart,
        telap_s     => $telap_s,
        telap_hms   => fmt_hms($telap_s),
        mseq        => $cur_mseq,
        tbuf        => $tbuf,
        urec        => $cur_urec,
        umb         => $cur_umb,
        sql_id      => $sql_id,
        tbl         => $tbl,
        ev          => $cur_ev,
        blk         => $cur_blk,
        move_badge  => $move_badge,
        move_detail => $move_detail,
        avg_lcr_s   => $avg_row_s,
        avg_ur_s    => $avg_ur_s,
    };
}

# Build Last Completed Transaction(s) list (excluding currently executing XID)
my @last_txns;
my %seen_xid;
for my $r (@ash_txns) {
    my ($src, $sid, $ser, $xid, $sql_id, $tbl, $fseen, $lseen, $dur_s, $samps, $rows_est, $tev) = @$r;
    next if !defined($xid) || $xid eq "" || $xid eq "-";
    next if $active_xid_set{uc($xid)};
    next if $seen_xid{uc($xid)}++;
    my $eff_dur = num($dur_s);
    $eff_dur = num($samps) if $eff_dur <= 0;
    my $rows_disp = (num($rows_est) > 0) ? (fmt_commas(num($rows_est)) . " rows (SQL_ID total)") : ("~" . fmt_commas(num($samps)) . " active sample(s)");
    push @last_txns, [
        $xid, "$sid,$ser", $sql_id, $tbl, $fseen, $lseen, fmt_hms($eff_dur), $rows_disp, $src
    ];
    last if scalar(@last_txns) >= 5;
}

# Write 00_txn_movement.psv (Key-Value summary for Section [0e] & Excel Tab 1)
open(my $mfh, '>', "$stats_dir/00_txn_movement.psv") or die "Cannot write 00_txn_movement.psv: $!";
if (@active_txns) {
    # Sort largest/oldest active txn first
    @active_txns = sort { ($b->{urec} <=> $a->{urec}) || ($b->{telap_s} <=> $a->{telap_s}) } @active_txns;
    my $top = $active_txns[0];
    my $pct_str = ($top->{tbuf} > 0)
        ? sprintf(" (%.1f%% of %s buffered LCRs)", ($top->{mseq} / $top->{tbuf}) * 100.0, fmt_commas($top->{tbuf}))
        : "";
    print $mfh join("|", "Active Transaction Movement Check", $top->{move_badge}, $top->{move_detail}) . "\n";
    print $mfh join("|", "Active TXN# / Worker / Session",
        "TXN_ID=$top->{gg_txn} (DB XID=$top->{db_xid})",
        "APPLY_SRV_$top->{srvid} | SID=$top->{sid}, SERIAL#=$top->{ser} | State=$top->{state} | Wait=$top->{ev}") . "\n";
    print $mfh join("|", "Active SQL_ID & Table Being Processed",
        "$top->{sql_id} on $top->{tbl}",
        sprintf("Running since %s (%s / %.2f hrs elapsed)", $top->{tstart}, $top->{telap_hms}, $top->{telap_s} / 3600.0)) . "\n";
    print $mfh join("|", "Active TXN Work Completed So Far",
        sprintf("%s LCRs | %s Undo Recs (%.1f MB)", fmt_commas($top->{mseq}), fmt_commas($top->{urec}), $top->{umb}),
        sprintf("Avg pace since txn start: %.1f LCRs/s, %.1f Undo/s%s", $top->{avg_lcr_s}, $top->{avg_ur_s}, $pct_str)) . "\n";
} else {
    print $mfh join("|", "Active Transaction Movement Check", "NO LARGE OPEN TXN CURRENTLY EXECUTING",
        "All Apply Server workers for $apply_name are currently IDLE or between transactions (Checkpoint Status: $chk_status).") . "\n";
}

# Last Completed Transaction Summary
if (@last_txns) {
    my $lt = $last_txns[0];
    print $mfh join("|", "Last Completed TXN# (ASH/AWR History)",
        "XID=$lt->[0] | Duration=$lt->[6]",
        "SID=$lt->[1] | SQL_ID=$lt->[2] | Table=$lt->[3] | Window: $lt->[4] -> $lt->[5] | Processed: $lt->[7]") . "\n";
}
if (@coord_c) {
    my ($anm, $cst, $lwm_t, $lwm_src, $hwm_src, $tot_app, $st_ts, $elap_sc) = @{$coord_c[0]};
    print $mfh join("|", "Last Committed Watermark (Coordinator)",
        "Committed at $lwm_t (Total Txns: " . fmt_commas(num($tot_app)) . ")",
        "Last Source Commit TS: $lwm_src | HWM Source TS: $hwm_src | Cumulative Worker LCRs: " . fmt_commas($tot_worker_msgs) . " (Active Apply Time: " . fmt_hms($tot_worker_elap_s) . ")") . "\n";
}
close($mfh);

# Write 00_last_txns.psv
open(my $lfh, '>', "$stats_dir/00_last_txns.psv") or die "Cannot write 00_last_txns.psv: $!";
for my $lt (@last_txns) { print $lfh join("|", @$lt) . "\n"; }
close($lfh);

# Write 00_donot_restart.psv whenever a BIG / LONG-RUNNING transaction is in progress!
open(my $dfh, '>', "$stats_dir/00_donot_restart.psv") or die "Cannot write 00_donot_restart.psv: $!";
if (@active_txns) {
    my $top = $active_txns[0];
    my $is_big_txn = ($top->{telap_s} >= 600 || $top->{urec} >= 50000 || $top->{mseq} >= 50000 || ($chk_since_s >= 1800 && $chk_status eq "RUNNING")) ? 1 : 0;
    if ($is_big_txn) {
        my $hrs = sprintf("%.2f", $top->{telap_s} / 3600.0);
        my $reason = sprintf(
            "DO NOT STOP OR RESTART %s! Stopping it now will trigger a multi-hour ROLLBACK of %s uncommitted Undo records (%.1f MB undo; %s already invested) and force %s to replay TXN_ID %s from scratch starting at %s RBA %s (Checkpoint TS: %s)!",
            $rep_short, fmt_commas($top->{urec}), $top->{umb}, $top->{telap_hms},
            $rep_short, $top->{gg_txn}, $chk_trail, $chk_rba, $chk_ts
        );
        for my $s ($reason, $top->{move_badge}, $top->{move_detail}, $top->{ev}) { $s =~ s/\|/;/g if defined $s; }
        print $dfh join("|",
            "1",
            $top->{gg_txn},
            $top->{db_xid},
            $top->{sid},
            $top->{ser},
            $top->{sql_id},
            $top->{tbl},
            $top->{tstart},
            "$top->{telap_hms} (${hrs} hrs)",
            fmt_commas($top->{urec}),
            sprintf("%.1f MB", $top->{umb}),
            fmt_commas($top->{mseq}),
            ($top->{tbuf} > 0 ? fmt_commas($top->{tbuf}) : "N/A"),
            "$top->{move_badge} - $top->{move_detail}",
            $top->{ev},
            $top->{blk},
            $reason
        ) . "\n";
    }
}
close($dfh);
EOF_PERL_TXNPROG

# Native AIX Perl: ABEND / Restart Negative Impact Analyzer (v10.20)
# Computes full lost/replay work window from Last HB/Commit TS -> Restart TS -> Current Time
# Strict DML-only filtering (never reports SYS.X$* or read-only SELECTs as undo/DML!)
# Writes:
#   - 00_abend_impact_summary.psv (1 consolidated RED Impact Verdict row summarizing ALL impacted TXNs)
#   - 00_abend_impact.psv         (1 clear, un-truncated summary row per impacted DML transaction)
cat << 'EOF_PERL_ABIMP' > "${WORKDIR}/analyze_abend_impact.pl"
use strict;
use warnings;
use Time::Local qw(timelocal);
use POSIX qw(strftime);

my ($stats_dir, $rep_short, $apply_name, $lookback_hrs) = @ARGV;
$rep_short    = uc($rep_short || "");
$apply_name   = uc($apply_name || "");
$lookback_hrs = (defined($lookback_hrs) && $lookback_hrs =~ /^[0-9.]+$/ && ($lookback_hrs + 0) > 0) ? ($lookback_hrs + 0) : 36;

my %MON = (JAN=>1,FEB=>2,MAR=>3,APR=>4,MAY=>5,JUN=>6,JUL=>7,AUG=>8,SEP=>9,OCT=>10,NOV=>11,DEC=>12);

sub num {
    my ($v) = @_;
    return 0 unless defined $v;
    $v =~ s/^\s+//; $v =~ s/\s+$//; $v =~ s/^\./0./;
    return ($v =~ /^-?[0-9]+(\.[0-9]+)?$/) ? ($v + 0) : 0;
}

sub fmt_hms {
    my ($sec) = @_;
    return "N/A" if !defined($sec) || $sec < 0;
    my $s = int($sec + 0.5);
    return sprintf("%02d:%02d:%02d", int($s / 3600), int(($s % 3600) / 60), $s % 60);
}

sub fmt_hm_words {
    my ($sec) = @_;
    return "0m" if !defined($sec) || $sec <= 0;
    my $s = int($sec + 0.5);
    my $h = int($s / 3600);
    my $m = int(($s % 3600) / 60);
    my $r = $s % 60;
    return ($h > 0) ? sprintf("%02dh %02dm %02ds", $h, $m, $r) : sprintf("%02dm %02ds", $m, $r);
}

sub fmt_commas {
    my ($n) = @_;
    $n = 0 unless defined $n;
    my $s = sprintf("%d", int($n + 0.5));
    while ($s =~ s/^(-?\d+)(\d{3})/$1,$2/) {}
    return $s;
}

my @MON_ABBR = ("", "JAN","FEB","MAR","APR","MAY","JUN","JUL","AUG","SEP","OCT","NOV","DEC");

sub full_ts {
    my ($ts) = @_;
    return "N/A" unless defined($ts) && $ts ne "";
    (my $s = $ts) =~ s/^\s+|\s+$//g;
    $s =~ s/\.\d+$//;
    if ($s =~ /^(\d{4})-(\d{2})-(\d{2})[ T](\d{2}:\d{2}:\d{2})/) {
        my ($y, $m, $d, $t) = ($1, $2 + 0, $3, $4);
        my $ma = ($m >= 1 && $m <= 12) ? $MON_ABBR[$m] : "UNK";
        return sprintf("%02d-%s-%04d %s", $d, $ma, $y, $t);
    }
    if ($s =~ /^(\d{1,2})-([A-Za-z]{3})-(\d{2,4})[ T](\d{2}:\d{2}:\d{2})/) {
        my ($d, $ma, $y, $t) = ($1, uc($2), $3, $4);
        $y += 2000 if length($y) == 2;
        return sprintf("%02d-%s-%04d %s", $d, $ma, $y, $t);
    }
    return $s;
}

sub epoch_to_full_local {
    my ($ep) = @_;
    return "N/A" unless defined $ep;
    return full_ts(strftime("%Y-%m-%d %H:%M:%S", localtime($ep)));
}

sub is_internal_obj {
    my ($tbl) = @_;
    return 0 unless defined($tbl) && $tbl ne "" && $tbl ne "N/A";
    my $u = uc($tbl);
    return 1 if $u =~ /^(SYS|SYSTEM|XDB|AUDSYS)\./ || $u =~ /X\$/ || $u =~ /HEARTBEAT|GG_CHKPT|CHKPT|GGADMIN/;
    return 0;
}

sub parse_ts {
    my ($ts) = @_;
    return undef unless defined $ts;
    $ts =~ s/^\s+//; $ts =~ s/\s+$//;
    if ($ts =~ /^(\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2})(?::(\d{2}))?/) {
        return eval { timelocal(defined($6)?$6:0, $5, $4, $3, $2 - 1, $1) };
    }
    if ($ts =~ /^(\d{1,2})-([A-Za-z]{3})-(\d{2,4})[ T](\d{2}):(\d{2})(?::(\d{2}))?/) {
        my ($d, $ms, $y, $h, $mi, $s) = ($1, uc($2), $3, $4, $5, defined($6)?$6:0);
        my $m = $MON{$ms}; return undef unless defined $m;
        $y += 2000 if length($y) == 2;
        return eval { timelocal($s, $mi, $h, $d, $m - 1, $y) };
    }
    return undef;
}

sub read_psv {
    my ($f) = @_;
    my @rows;
    return @rows unless defined($f) && -s $f;
    open(my $fh, '<', $f) or return @rows;
    while (my $l = <$fh>) {
        $l =~ s/\r?\n$//;
        next if $l =~ /^\s*$/ || $l =~ /^(ORA-|SP2-)/ || $l !~ /\|/;
        my @c = split(/\|/, $l, -1);
        for my $v (@c) { $v =~ s/^\s+//; $v =~ s/\s+$//; }
        push @rows, \@c;
    }
    close($fh);
    return @rows;
}

sub clean_pipe {
    my ($s) = @_;
    return "" unless defined $s;
    $s =~ s/\|/;/g;
    return $s;
}

my @ab_events = read_psv("$stats_dir/00_abend_events.psv");
my @chk       = read_psv("$stats_dir/00_chkpt_assessment.psv");
my @cur_txns  = read_psv("$stats_dir/15b_current_txn_detail.psv");
my @ash_imp   = read_psv("$stats_dir/29_abend_txn_impact.psv");
my @sql_imp   = read_psv("$stats_dir/29b_abend_sqlstat.psv");
my @hb_rows   = read_psv("$stats_dir/29c_abend_hb_window.psv");

my ($chk_status, $chk_ts, $last_started, $started_after_chkpt, $chk_trail, $chk_rba, $chk_since_s, $chk_lag_str)
    = ("UNKNOWN", "N/A", "N/A", 0, "N/A", "N/A", 0, "N/A");
if (@chk) {
    $chk_status          = uc($chk[0][1] || "UNKNOWN");
    $chk_trail           = $chk[0][2]  || "N/A";
    $chk_rba             = $chk[0][4]  || "N/A";
    $chk_ts              = $chk[0][5]  || "N/A";
    $chk_lag_str         = $chk[0][6]  || "N/A";
    $last_started        = $chk[0][13] || "N/A";
    $chk_since_s         = num($chk[0][14]);
    $started_after_chkpt = num($chk[0][17]);
}

my $sys_now_ep = time();
my $chk_ep     = parse_ts($chk_ts);
my $now_ep     = (defined($chk_ep) && $chk_since_s > 0) ? ($chk_ep + $chk_since_s) : $sys_now_ep;
my $now_str    = epoch_to_full_local($now_ep);

# Build current active session & live V$TRANSACTION undo lookup
my (%cur_sids, %cur_live_by_sid, %cur_xids);
my @active_replay_rows;
my ($cur_gg_txn, $cur_sql, $cur_tbl, $cur_sid, $cur_ser, $cur_undo_per_row) = ("-", "-", "N/A", "-", "-", 0);
for my $r (@cur_txns) {
    $cur_sids{"$r->[1],$r->[2]"} = 1;
    $cur_xids{uc($r->[8])} = 1 if defined($r->[8]) && $r->[8] ne "-";
    if ($r->[3] =~ /EXECUTE/i || num($r->[11]) > 0) {
        $cur_sid    = $r->[1];
        $cur_ser    = $r->[2];
        $cur_gg_txn = $r->[4] || "-";
        $cur_sql    = $r->[14] || "-";
        $cur_tbl    = $r->[15] || "N/A";
        my $ur = num($r->[11]);
        my $ms = num($r->[5]);
        $cur_undo_per_row = ($ms > 0 && $ur > 0) ? ($ur / $ms) : 0;
        my $rec = {
            sid   => "$r->[1],$r->[2]",
            xid   => ($r->[4] && $r->[4] ne "-" ? $r->[4] : ($r->[8] || "-")),
            sql   => $cur_sql,
            tbl   => $cur_tbl,
            start => $r->[9] || $last_started,
            elap  => num($r->[10]),
            urec  => $ur,
            umb   => num($r->[12]),
            msgs  => $ms,
        };
        $cur_live_by_sid{"$r->[1],$r->[2]"} = $rec;
        push @active_replay_rows, $rec;
    }
}

if ($cur_sql eq "-" || $cur_tbl eq "N/A") {
    for my $as (read_psv("$stats_dir/18_active_sessions.psv")) {
        $cur_sid = $as->[0] if $cur_sid eq "-" && defined($as->[0]) && $as->[0] ne "";
        $cur_ser = $as->[1] if $cur_ser eq "-" && defined($as->[1]) && $as->[1] ne "";
        $cur_sql = $as->[4] if $cur_sql eq "-" && defined($as->[4]) && $as->[4] ne "" && $as->[4] ne "-";
        $cur_tbl = $as->[5] if $cur_tbl eq "N/A" && defined($as->[5]) && $as->[5] ne "" && $as->[5] ne "N/A";
        last if $cur_sql ne "-" && $cur_tbl ne "N/A";
    }
}

# Index AWR SQLSTAT rows_processed & elapsed_sec by SQL_ID
my %awr_by_sql;
for my $r (@sql_imp) {
    next if is_internal_obj($r->[7]);
    $awr_by_sql{$r->[0]} = {
        first_snap => $r->[1], last_snap => $r->[2],
        execs      => num($r->[3]), rows => num($r->[4]),
        elap_s     => num($r->[5]), bgets => num($r->[6]), tbl => $r->[7] || "N/A",
    };
}

# Collect restart/ABEND events
my @restart_pts;
for my $ab (@ab_events) {
    my $ts_ref = ($ab->[2] ne "" && $ab->[2] ne "N/A") ? $ab->[2] : $ab->[3];
    my $ep     = parse_ts($ts_ref);
    push @restart_pts, { ev_type => $ab->[1], ts => $ts_ref, up_ts => $ab->[3], ep => $ep, err => "$ab->[6]: $ab->[7]" } if defined $ep;
}
if (!@restart_pts && $started_after_chkpt && $last_started ne "N/A") {
    my $ep = parse_ts($last_started);
    push @restart_pts, { ev_type => "RESTART", ts => $last_started, up_ts => $last_started, ep => $ep, err => "Restarted at $last_started with Checkpoint TS still at $chk_ts" } if defined $ep;
}
@restart_pts = sort { $a->{ep} <=> $b->{ep} } @restart_pts;

open(my $ofh, '>', "$stats_dir/00_abend_impact.psv")         or die "Cannot write 00_abend_impact.psv: $!";
open(my $sfh, '>', "$stats_dir/00_abend_impact_summary.psv") or die "Cannot write 00_abend_impact_summary.psv: $!";

if (!@restart_pts && !$started_after_chkpt) {
    close($ofh);
    close($sfh);
    exit 0;
}

my $primary_rp = $restart_pts[-1];
my $rp_ev_type = defined($primary_rp) ? $primary_rp->{ev_type} : "RESTART";
my $rp_ts_str  = defined($primary_rp) ? $primary_rp->{ts}      : $last_started;
my $rp_ep      = defined($primary_rp) ? $primary_rp->{ep}      : parse_ts($last_started);

# CRITICAL DISTINCTION (v10.29):
#   ACTIVE_IMPACT        : Replicat is STILL behind the restart point right now (Checkpoint TS < Restart TS)
#                          OR currently ABENDED/STOPPED.
#   HISTORICAL_RECOVERED : Current Checkpoint TS is ALREADY AFTER the restart AND Replicat is RUNNING
#                          (the restart is in the past and the Replicat has already caught up!).
my $is_active_impact = 0;
if ($chk_status eq "ABENDED" || $chk_status eq "STOPPED") {
    $is_active_impact = 1;
} elsif ($started_after_chkpt) {
    $is_active_impact = 1;
} elsif (defined($chk_ep) && defined($rp_ep) && ($rp_ep - $chk_ep) >= 120) {
    $is_active_impact = 1;
}

# Parse HEARTBEAT_HISTORY lag episodes (>300s) overlapping the restart point (for historical post-mortem accuracy!)
# Format: Source_HB_EST_ISO|Recv_EST_ISO|Total_Lag_Sec|Rep_Lag_Sec
my ($hb_ep_found, $hb_start_ep, $hb_clear_ep, $hb_peak_lag) = (0, undef, undef, 0);
if (defined($rp_ep) && @hb_rows) {
    my @hpts;
    for my $hr (@hb_rows) {
        next if scalar(@$hr) < 3;
        my $sep = parse_ts($hr->[0]);
        my $rep = parse_ts($hr->[1]);
        my $tl  = num($hr->[2]);
        next unless defined($sep) && defined($rep);
        push @hpts, { src_ep => $sep, recv_ep => $rep, tot_lag => $tl };
    }
    @hpts = sort { $a->{src_ep} <=> $b->{src_ep} } @hpts;

    my @hb_eps;
    my $cur_ep;
    for my $p (@hpts) {
        if (!defined($cur_ep)) {
            $cur_ep = { start_ep => $p->{src_ep}, last_src => $p->{src_ep}, clear_ep => $p->{recv_ep}, peak => $p->{tot_lag} };
        } elsif (($p->{src_ep} - $cur_ep->{last_src}) > 5400 && $p->{src_ep} > ($cur_ep->{clear_ep} + 5400)) {
            push @hb_eps, $cur_ep;
            $cur_ep = { start_ep => $p->{src_ep}, last_src => $p->{src_ep}, clear_ep => $p->{recv_ep}, peak => $p->{tot_lag} };
        } else {
            $cur_ep->{last_src} = $p->{src_ep};
            $cur_ep->{clear_ep} = $p->{recv_ep} if $p->{recv_ep} > $cur_ep->{clear_ep};
            $cur_ep->{peak}     = $p->{tot_lag} if $p->{tot_lag} > $cur_ep->{peak};
        }
    }
    push @hb_eps, $cur_ep if defined $cur_ep;

    # Find the episode that spans/overlaps the restart timestamp $rp_ep
    for my $e (@hb_eps) {
        if ($e->{start_ep} <= ($rp_ep + 3600) && $e->{clear_ep} >= ($rp_ep - 3600)) {
            $hb_ep_found = 1;
            $hb_start_ep = $e->{start_ep};
            $hb_clear_ep = $e->{clear_ep};
            $hb_peak_lag = $e->{peak};
            last;
        }
    }
}

my ($mode_tag, $start_disp, $end_disp, $trail_or_ctx);
my ($pre_restart_lost_s, $post_recov_s, $total_window_s) = (0, 0, 0);
my ($win_start_ep, $win_end_ep);

if ($is_active_impact) {
    $mode_tag = "ACTIVE_IMPACT";
    $pre_restart_lost_s = (defined($chk_ep) && defined($rp_ep) && $rp_ep > $chk_ep) ? ($rp_ep - $chk_ep) : 0;
    $post_recov_s       = (defined($rp_ep)  && $now_ep > $rp_ep) ? ($now_ep - $rp_ep) : 0;
    $total_window_s     = (defined($chk_ep) && $now_ep > $chk_ep) ? ($now_ep - $chk_ep) : $chk_since_s;
    $total_window_s     = $chk_since_s        if $chk_since_s > $total_window_s;
    $total_window_s     = $pre_restart_lost_s if $pre_restart_lost_s > $total_window_s;
    $start_disp         = full_ts($chk_ts);
    $end_disp           = $now_str;
    $trail_or_ctx       = "$chk_trail RBA $chk_rba";
    $win_start_ep       = defined($chk_ep) ? ($chk_ep - 300) : (defined($rp_ep) ? ($rp_ep - 86400) : ($now_ep - 86400));
    $win_end_ep         = (($now_ep > $sys_now_ep) ? $now_ep : $sys_now_ep) + 600;
} else {
    $mode_tag = "HISTORICAL_RECOVERED";
    if ($hb_ep_found) {
        $pre_restart_lost_s = ($rp_ep > $hb_start_ep) ? ($rp_ep - $hb_start_ep) : 0;
        $post_recov_s       = ($hb_clear_ep > $rp_ep) ? ($hb_clear_ep - $rp_ep) : 0;
        $total_window_s     = ($hb_clear_ep > $hb_start_ep) ? ($hb_clear_ep - $hb_start_ep) : 0;
        $start_disp         = epoch_to_full_local($hb_start_ep);
        $end_disp           = epoch_to_full_local($hb_clear_ep);
        $trail_or_ctx       = sprintf("Current Chkpt: %s (%s RBA %s) - CAUGHT UP", full_ts($chk_ts), $chk_trail, $chk_rba);
        $win_start_ep       = $hb_start_ep - 300;
        $win_end_ep         = $hb_clear_ep + 600;
    } else {
        # No overlapping >5m lag episode in HEARTBEAT_HISTORY around this historical restart
        $start_disp   = "No overlapping lag (>5m) in HEARTBEAT_HISTORY";
        $end_disp     = "Already Recovered (Live Chkpt: " . full_ts($chk_ts) . ")";
        $trail_or_ctx = sprintf("Current Chkpt: %s (%s RBA %s) - CAUGHT UP", full_ts($chk_ts), $chk_trail, $chk_rba);
        $win_start_ep = defined($rp_ep) ? ($rp_ep - 43200) : ($now_ep - ($lookback_hrs * 3600));
        $win_end_ep   = defined($rp_ep) ? (($rp_ep + 43200 < $now_ep) ? ($rp_ep + 43200) : $now_ep) : $now_ep;
    }
}

my $pre_lost_hms   = ($pre_restart_lost_s > 0) ? fmt_hms($pre_restart_lost_s) : ($is_active_impact ? "N/A" : "00:00:00");
my $post_recov_hms = ($post_recov_s > 0)       ? fmt_hms($post_recov_s)       : ($is_active_impact ? "N/A" : "00:00:00");
my $total_win_hms  = ($total_window_s > 0)     ? fmt_hms($total_window_s)     : "00:00:00";
my $total_win_hrs  = sprintf("%.1f", $total_window_s / 3600.0);

my @impact_rows;
my %seen_imp;
my (%sql_seen, %tbl_seen);
my $total_rows_lost = 0;
my $total_est_urec  = 0;
my $killed_cnt      = 0;
my $replay_cnt      = 0;

for my $a (@ash_imp) {
    my ($sid, $ser, $xid, $sql_id, $tbl, $fseen, $lseen, $dur_s, $act_s, $rbk_s, $tev) = @$a;
    next if !defined($xid) || $xid eq "" || $xid eq "-";
    next if is_internal_obj($tbl);

    my $fs_ep = parse_ts($fseen);
    my $ls_ep = parse_ts($lseen);
    next unless defined $ls_ep;
    next if $ls_ep < $win_start_ep || (defined($fs_ep) && $fs_ep > $win_end_ep);

    # In HISTORICAL_RECOVERED mode without HB bounds, keep only transactions close to the restart (+-12h)
    # and skip unrelated live transactions from today!
    if (!$is_active_impact && defined($rp_ep) && !$hb_ep_found) {
        next if defined($fs_ep) && $fs_ep > ($rp_ep + 43200);
        next if $ls_ep < ($rp_ep - 43200);
    }

    my $sid_ser = "$sid,$ser";
    my $key = "$sid|$ser|$xid|$sql_id";
    next if $seen_imp{$key}++;

    my $awr = $awr_by_sql{$sql_id};
    my $rows_val = defined($awr) ? $awr->{rows} : 0;
    $tbl = $awr->{tbl} if ($tbl eq "N/A" || $tbl eq "") && defined($awr) && $awr->{tbl} ne "N/A";
    $tbl = $cur_tbl    if $is_active_impact && ($tbl eq "N/A" || $tbl eq "") && $sql_id eq $cur_sql;
    next if is_internal_obj($tbl);
    $tbl = "N/A" if !defined($tbl) || $tbl eq "";

    my $live_rec  = $is_active_impact ? $cur_live_by_sid{$sid_ser} : undef;
    my $is_replay = (defined($live_rec) || ($is_active_impact && $cur_sids{$sid_ser}) || (defined($rp_ep) && defined($fs_ep) && $fs_ep >= ($rp_ep - 30))) ? 1 : 0;

    my $phase_lbl;
    if ($is_replay) {
        if ($is_active_impact) {
            $phase_lbl = defined($live_rec) ? "REPLAYING NOW (LIVE)" : "POST-RESTART REPLAY";
        } else {
            $phase_lbl = "POST-RESTART RECOVERY (COMPLETED)";
        }
        $replay_cnt++;
    } else {
        $phase_lbl = $is_active_impact ? "KILLED @ $rp_ev_type (ROLLED BACK)" : "PRE-RESTART DML (INTERRUPTED @ $rp_ev_type)";
        $killed_cnt++;
    }

    my $eff_dur = (defined($fs_ep) && $ls_ep >= $fs_ep) ? ($ls_ep - $fs_ep) : num($dur_s);
    my $win_disp = sprintf("%s  -->  %s  (Duration: %s)", full_ts($fseen), full_ts($lseen), fmt_hm_words($eff_dur));

    my ($rows_disp, $undo_disp);
    if (defined($live_rec) && $live_rec->{urec} > 0) {
        $rows_disp = ($live_rec->{msgs} > 0)
            ? fmt_commas($live_rec->{msgs}) . " live LCRs"
            : (($rows_val > 0) ? fmt_commas($rows_val) . " rows (AWR SQL_ID total)" : "In progress");
        $undo_disp = sprintf("LIVE Undo: %s recs (%.1f MB) [DO NOT RESTART]", fmt_commas($live_rec->{urec}), $live_rec->{umb});
    } elsif ($rows_val > 0) {
        my $ratio = ($cur_undo_per_row >= 1.0 && $sql_id eq $cur_sql) ? $cur_undo_per_row : 2.0;
        my $est_u = int($rows_val * $ratio + 0.5);
        if (!$is_replay) {
            $total_rows_lost += $rows_val;
            $total_est_urec  += $est_u;
            $rows_disp = fmt_commas($rows_val) . " rows (AWR SQL_ID total)";
            $undo_disp = sprintf("Est. ~%s undo recs (%.1fx/row)", fmt_commas($est_u), $ratio);
        } else {
            $rows_disp = fmt_commas($rows_val) . sprintf(" rows (AWR %.0fh SQL_ID total)", $lookback_hrs);
            $undo_disp = $is_active_impact
                ? sprintf("Replaying uncommitted txn (Est. ~%s undo recs at %.1fx/row)", fmt_commas($est_u), $ratio)
                : sprintf("Completed post-restart recovery DML (Est. ~%s undo recs at %.1fx/row)", fmt_commas($est_u), $ratio);
        }
    } elsif (num($rbk_s) > 0) {
        $rows_disp = "See AWR";
        $undo_disp = sprintf("Rollback active time observed: %s", fmt_hm_words(num($rbk_s)));
    } else {
        $rows_disp = $is_replay ? ($is_active_impact ? "Replaying (see live section [0e])" : "Completed recovery") : "Pre-restart DML";
        $undo_disp = $is_replay ? ($is_active_impact ? "Active uncommitted replay in progress" : "Post-restart recovery DML (already committed)") : "Uncommitted DML rolled back on restart";
    }

    $sql_seen{$sql_id} = 1 if defined($sql_id) && $sql_id ne "" && $sql_id ne "-";
    $tbl_seen{$tbl}    = 1 if $tbl ne "N/A" && $tbl ne "";

    push @impact_rows, [
        $phase_lbl,
        $sid_ser,
        $xid,
        ($sql_id ne "" ? $sql_id : "-"),
        $tbl,
        $win_disp,
        $rows_disp,
        $undo_disp,
        ($is_active_impact ? "Active lost/replay window: $start_disp -> $end_disp ($total_win_hms)" : "Historical window: $start_disp -> $end_disp ($total_win_hms)")
    ];
}

# Include live V$GG_APPLY_SERVER replay worker ONLY when actively replaying behind the restart!
if ($is_active_impact) {
    for my $ar (@active_replay_rows) {
        next if is_internal_obj($ar->{tbl});
        my $already = 0;
        for my $ir (@impact_rows) {
            if ($ir->[1] eq $ar->{sid} && ($ir->[3] eq $ar->{sql} || $ar->{sql} eq "-")) { $already = 1; last; }
        }
        next if $already;
        $replay_cnt++;
        $sql_seen{$ar->{sql}} = 1 if $ar->{sql} ne "-";
        $tbl_seen{$ar->{tbl}} = 1 if $ar->{tbl} ne "N/A";
        my $dur_w = ($ar->{elap} > 0) ? fmt_hm_words($ar->{elap}) : "live";
        push @impact_rows, [
            "REPLAYING NOW (LIVE)",
            $ar->{sid},
            $ar->{xid},
            $ar->{sql},
            $ar->{tbl},
            sprintf("%s  -->  %s  (Duration: %s)", full_ts($ar->{start}), full_ts($now_str), $dur_w),
            ($ar->{msgs} > 0 ? fmt_commas($ar->{msgs}) . " live LCRs" : "In progress"),
            ($ar->{urec} > 0 ? sprintf("LIVE Undo: %s recs (%.1f MB) [DO NOT RESTART]", fmt_commas($ar->{urec}), $ar->{umb}) : "Replaying uncommitted work"),
            "Active post-restart replay from $chk_ts ($chk_trail RBA $chk_rba)"
        ];
    }

    # Fallback row ONLY when genuinely stuck behind the restart (ACTIVE_IMPACT) and ASH/AWR returned 0 rows
    if (scalar(@impact_rows) == 0) {
        my $sid_disp = ($cur_sid ne "-")    ? "$cur_sid,$cur_ser" : "Not in ASH/AWR";
        my $txn_disp = ($cur_gg_txn ne "-") ? $cur_gg_txn         : "Not in ASH/AWR";
        my $sql_disp = ($cur_sql ne "-")    ? $cur_sql            : "Not in ASH/AWR";
        my $tbl_disp = ($cur_tbl ne "N/A" && !is_internal_obj($cur_tbl)) ? $cur_tbl : "Not in ASH/AWR";
        my $awr      = ($cur_sql ne "-") ? $awr_by_sql{$cur_sql} : undef;
        my $rows_l   = defined($awr) ? $awr->{rows} : 0;
        $total_rows_lost += $rows_l;
        push @impact_rows, [
            "KILLED @ $rp_ev_type (ROLLED BACK)",
            $sid_disp,
            $txn_disp,
            $sql_disp,
            $tbl_disp,
            sprintf("%s  -->  %s  (Duration: %s)", full_ts($chk_ts), full_ts($now_str), fmt_hm_words($total_window_s)),
            ($rows_l > 0 ? fmt_commas($rows_l) . " rows (AWR)" : "Rolled back"),
            "All uncommitted work since $chk_ts rolled back & replaying from $chk_trail RBA $chk_rba",
            "Active lost/replay window: $chk_ts -> $now_str ($total_win_hms)"
        ];
    }
}

for my $ir (@impact_rows) {
    print $ofh join("|", map { clean_pipe($_) } @$ir) . "\n";
}
close($ofh);

my @sql_list = sort keys %sql_seen;
my @tbl_list = sort keys %tbl_seen;
my $sql_disp_sum = @sql_list ? join(", ", @sql_list[0 .. ($#sql_list > 4 ? 4 : $#sql_list)]) . (scalar(@sql_list) > 5 ? " (+" . (scalar(@sql_list) - 5) . " more)" : "") : ($is_active_impact ? "See live section [0e]" : "None captured in AWR/ASH");
my $tbl_disp_sum = @tbl_list ? join(", ", @tbl_list[0 .. ($#tbl_list > 3 ? 3 : $#tbl_list)]) . (scalar(@tbl_list) > 4 ? " (+" . (scalar(@tbl_list) - 4) . " more)" : "") : "N/A";

my ($txn_breakdown, $rows_sum_str, $undo_sum_str, $verdict_one, $cur_status_line);
if ($is_active_impact) {
    $txn_breakdown = ($killed_cnt > 0 && $replay_cnt > 0)
        ? "$killed_cnt killed pre-restart + $replay_cnt replaying post-restart"
        : ($killed_cnt > 0 ? "$killed_cnt killed pre-restart" : "$replay_cnt active post-restart replay txn(s)");
    $rows_sum_str = ($total_rows_lost > 0) ? (fmt_commas($total_rows_lost) . " pre-restart rows") : "See details below";
    $undo_sum_str = ($total_est_urec > 0)  ? ("~" . fmt_commas($total_est_urec) . " est. undo recs rolled back") : "All uncommitted work since $chk_ts rolled back & replaying";
    $cur_status_line = "ACTIVE REPLAY IN PROGRESS (Status: $chk_status | Checkpoint TS: " . full_ts($chk_ts) . ")";
    $verdict_one = sprintf(
        "NEGATIVE IMPACT (%s @ %s): ALL uncommitted work from Last HB/Commit (%s) to Current Time (%s) is LOST / FORCED TO REPLAY (%s / %s hrs total window; %s lost before restart)! Impacted %s [SQL_IDs: %s - Tables: %s] -> full replay forced from %s RBA %s.",
        $rp_ev_type, full_ts($rp_ts_str), full_ts($chk_ts), $now_str, $total_win_hms, $total_win_hrs, $pre_lost_hms,
        $txn_breakdown, $sql_disp_sum, $tbl_disp_sum, $chk_trail, $chk_rba
    );
} else {
    $txn_breakdown = ($killed_cnt > 0 || $replay_cnt > 0)
        ? "$killed_cnt pre-restart DML + $replay_cnt post-restart recovery DML (historical AWR/ASH)"
        : "0 interrupted DML transactions found in AWR/ASH around restart";
    $rows_sum_str = ($total_rows_lost > 0) ? (fmt_commas($total_rows_lost) . " pre-restart AWR rows") : "No active rollback (already recovered)";
    $undo_sum_str = ($total_est_urec > 0)  ? ("~" . fmt_commas($total_est_urec) . " est. historical undo recs") : "NO ACTIVE IMPACT - Replicat already moved past restart";
    $cur_status_line = sprintf("RECOVERED / CAUGHT UP (Status: %s | Live Chkpt: %s | Chkpt Lag: %s | No active lag/issue)", $chk_status, full_ts($chk_ts), $chk_lag_str);
    if ($hb_ep_found) {
        $verdict_one = sprintf(
            "NO ACTIVE IMPACT NOW (HISTORICAL POST-MORTEM): %s restarted at %s during a lag episode that ran %s -> %s (Total Lag: %s / %s hrs; Pre-Restart: %s; Post-Restart Recovery: %s; Peak Lag: %s). Replicat has ALREADY RECOVERED and is caught up (Live Chkpt: %s).",
            $rep_short, full_ts($rp_ts_str), $start_disp, $end_disp, $total_win_hms, $total_win_hrs,
            $pre_lost_hms, $post_recov_hms, fmt_hms($hb_peak_lag), full_ts($chk_ts)
        );
    } else {
        $verdict_one = sprintf(
            "NO ACTIVE IMPACT NOW (HISTORICAL RESTART): %s last restarted at %s, and has ALREADY moved past that point (Live Chkpt: %s; Status: %s; Lag: %s). No ongoing rollback or replay is occurring.",
            $rep_short, full_ts($rp_ts_str), full_ts($chk_ts), $chk_status, $chk_lag_str
        );
    }
}

# 14 pipe-delimited columns (backward-compatible cols 1-11 + cols 12-14: MODE, POST_RECOV_HMS, CUR_STATUS)
print $sfh join("|", map { clean_pipe($_) } (
    "$rp_ev_type @ $rp_ts_str",
    $start_disp,
    full_ts($rp_ts_str),
    $end_disp,
    $pre_lost_hms,
    ($total_window_s > 0 ? "$total_win_hms ($total_win_hrs hrs)" : "N/A (No active lag)"),
    "$txn_breakdown (SQL_IDs: $sql_disp_sum; Tables: $tbl_disp_sum)",
    $rows_sum_str,
    $undo_sum_str,
    $verdict_one,
    $trail_or_ctx,
    $mode_tag,
    $post_recov_hms,
    $cur_status_line
)) . "\n";
close($sfh);
EOF_PERL_ABIMP

# Native AIX Perl: Investigate Replicat ABEND Logs (Active/Rolled Reports + Admin Server + ggserr.log + REST/SSH)
cat << 'EOF_PERL_ABINV' > "${WORKDIR}/investigate_abend_logs.pl"
use strict;
use warnings;

my ($rep_name, $deployment, $info_file, $view_rpt_file, $rpt_dir, $log_dir, $ggserr_file, $out_report, $rest_dir, $source_desc) = @ARGV;
$rep_name    = uc($rep_name || "UNKNOWN");
$deployment  ||= "N/A";
$rest_dir    ||= "";
$source_desc ||= "";

my %ERROR_HINTS = (
    'ORA-00942' => 'Table or view does not exist on target (often DDL/TRUNCATE on unmapped or missing table).',
    'ORA-01403' => 'No data found on UPDATE/DELETE (target row missing / out-of-sync; verify supplemental logging or resync table).',
    'ORA-00001' => 'Unique constraint violated on INSERT (duplicate row on target; check duplicate apply or HANDLECOLLISIONS).',
    'ORA-26787' => 'Inbound apply row mismatch (target row missing or key columns differ from trail LCR).',
    'ORA-26786' => 'Inbound apply column value mismatch (concurrent modification or out-of-sync data on target).',
    'ORA-01653' => 'Unable to extend table in tablespace (add datafile / enable autoextend on target tablespace).',
    'ORA-01654' => 'Unable to extend index in tablespace (add datafile / enable autoextend on target index tablespace).',
    'ORA-04031' => 'Unable to allocate shared/streams pool memory (check STREAMS_POOL_SIZE & MAX_SGA_SIZE).',
    'ORA-01555' => 'Snapshot too old (increase UNDO_RETENTION / UNDO tablespace).',
    'ORA-00060' => 'Deadlock detected while waiting for resource (check concurrent target workload / APPLY dependencies).',
    'ORA-02291' => 'Integrity constraint violated - parent key not found (check FK constraints or table mapping order).',
    'OGG-01296' => 'Error mapping source to target table (inspect immediately preceding ORA-/OGG- error & discard file).',
    'OGG-00665' => 'OCI database error executing SQL on target (inspect accompanying ORA- error code & SQL).',
    'OGG-01163' => 'Bad column length / data mismatch in trail record.',
    'OGG-01028' => 'Formatting / trail read error or unexpected trail EOF.',
    'OGG-01971' => 'Replicat lost connection to database or inbound server terminated unexpectedly.',
    'OGG-02544' => 'Unhandled error while processing record in Integrated Replicat.',
);

sub extract_error_blocks {
    my ($file, $ctx_before, $ctx_after, $max_blocks, $filter_rep) = @_;
    $ctx_before ||= 2;
    $ctx_after  ||= 4;
    $max_blocks ||= 25;
    my @blocks;
    return @blocks unless defined($file) && -s $file;
    open(my $fh, '<', $file) or return @blocks;
    my @all = <$fh>;
    close($fh);
    chomp @all;

    my @hit_idx;
    for my $i (0 .. $#all) {
        my $l = $all[$i];
        next if $l =~ /HEARTBEAT|GG_CHKPT|CHKPT/i;
        if ($filter_rep) {
            next unless $l =~ /\b\Q$rep_name\E\b/i;
            next unless $l =~ /(ERROR|FATAL|ABEND|OGG-\d+|ORA-\d+|FAIL|STOPPED|STARTED|STARTING)/i;
        } else {
            next unless $l =~ /(ERROR\s+OGG-|ORA-\d{4,5}|ABEND|FATAL|OCI Error|Mapping error|Discarding record|Cannot open|Could not)/i;
        }
        push @hit_idx, $i;
    }

    my @ranges;
    for my $idx (@hit_idx) {
        my $s = ($idx - $ctx_before < 0) ? 0 : ($idx - $ctx_before);
        my $e = ($idx + $ctx_after > $#all) ? $#all : ($idx + $ctx_after);
        if (@ranges && $s <= $ranges[-1][1] + 1) {
            $ranges[-1][1] = $e if $e > $ranges[-1][1];
        } else {
            push @ranges, [$s, $e];
        }
    }
    if (scalar(@ranges) > $max_blocks) {
        @ranges = @ranges[ (scalar(@ranges) - $max_blocks) .. $#ranges ];
    }
    for my $rg (@ranges) {
        my @chunk;
        for my $i ($rg->[0] .. $rg->[1]) {
            next if $all[$i] =~ /HEARTBEAT|GG_CHKPT|CHKPT/i;
            push @chunk, sprintf("L%-6d %s", $i + 1, $all[$i]);
        }
        push @blocks, join("\n", @chunk);
    }
    return (@blocks);
}

# Collect Replicat report files (AdminClient active report + local/SSH rolled .rpt + REST rolled .rpt)
my @rpt_files;
my %seen_rpt_base;
push @rpt_files, $view_rpt_file if defined($view_rpt_file) && -s $view_rpt_file;

if (defined($rpt_dir) && $rpt_dir ne "" && -d $rpt_dir) {
    opendir(my $dh, $rpt_dir);
    my @found = grep { /^\Q$rep_name\E\d*\.rpt$/i && -f "$rpt_dir/$_" } readdir($dh);
    closedir($dh);
    @found = sort { (stat("$rpt_dir/$b"))[9] <=> (stat("$rpt_dir/$a"))[9] } @found;
    my $lim = (scalar(@found) > 4) ? 3 : $#found;
    for my $i (0 .. $lim) {
        $seen_rpt_base{ uc($found[$i]) } = 1;
        push @rpt_files, "$rpt_dir/$found[$i]";
    }
}

if ($rest_dir ne "" && -d $rest_dir) {
    opendir(my $dh, $rest_dir);
    my @found = grep { /^rest_\Q$rep_name\E\d*\.rpt$/i && -f "$rest_dir/$_" } readdir($dh);
    closedir($dh);
    @found = sort @found;
    for my $rf (@found) {
        (my $base = $rf) =~ s/^rest_//i;
        next if $seen_rpt_base{ uc($base) }++;
        push @rpt_files, "$rest_dir/$rf";
    }
}

# Collect Admin Server logs
my @admin_logs;
if (defined($log_dir) && $log_dir ne "" && -d $log_dir) {
    opendir(my $dh, $log_dir);
    my @found = grep { /^adminsrvr.*\.log$/i && -f "$log_dir/$_" } readdir($dh);
    closedir($dh);
    @found = sort { (stat("$log_dir/$b"))[9] <=> (stat("$log_dir/$a"))[9] } @found;
    my $lim = (scalar(@found) > 3) ? 2 : $#found;
    for my $i (0 .. $lim) {
        push @admin_logs, "$log_dir/$found[$i]";
    }
}

# Collect ggserr.log + REST /messages
my @ggserr_files;
push @ggserr_files, $ggserr_file if defined($ggserr_file) && $ggserr_file ne "" && -s $ggserr_file;
if (defined($log_dir) && $log_dir ne "" && -d $log_dir) {
    for my $gf ("$log_dir/ggserr.log", "$log_dir/ggserr.log.1") {
        next unless -s $gf;
        push @ggserr_files, $gf unless grep { $_ eq $gf } @ggserr_files;
    }
}
if ($rest_dir ne "" && -s "$rest_dir/rest_messages.log") {
    push @ggserr_files, "$rest_dir/rest_messages.log";
}

# Scan reports + ggserr/messages + adminsrvr logs for ORA-/OGG- codes, tables & ABEND timeline
my (%err_counts, %err_sample, %tables_hit, @timeline);
sub scan_for_summary {
    my ($file, $require_rep) = @_;
    return unless defined($file) && -s $file;
    open(my $fh, '<', $file) or return;
    while (my $l = <$fh>) {
        $l =~ s/\r?\n$//;
        $l =~ s/^OGG \([^)]+\)\s+\d+>\s*//;
        next if $l =~ /HEARTBEAT|GG_CHKPT|CHKPT/i;
        next if $require_rep && $l !~ /\b\Q$rep_name\E\b/i;

        while ($l =~ /\b((?:ORA|OGG)-\d{4,5})\b/g) {
            my $code = $1;
            next if $code =~ /^OGG-009(87|95|96)$/;
            if ($l =~ /ERROR|ABEND|FATAL|ORA-/i) {
                $err_counts{$code}++;
                if (!exists $err_sample{$code}) {
                    (my $snip = $l) =~ s/^\s+//;
                    $err_sample{$code} = substr($snip, 0, 140);
                }
            }
        }
        if ($l =~ /(?:mapping from|mapping to|table|truncate|into|from|update)\s+["]?([A-Za-z0-9_\$#]+\.[A-Za-z0-9_\$#]+)["]?/i) {
            my $t = uc($1);
            $tables_hit{$t}++ unless $t =~ /HEARTBEAT|GG_CHKPT|CHKPT|GGADMIN/i;
        }
        if ($l =~ /(\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:\s*(?:Z|[+-]\d{2}:?\d{2}))?).*(PROCESS ABENDING|ABENDED|OGG-01668|OGG-00991|OGG-00995|OGG-00996|REPLICAT\s+\S+\s+(?:starting|started|stopped)|Opened trail file)/i) {
            push @timeline, "$1 | $2 | " . substr($l, 0, 110);
        }
    }
    close($fh);
}

for my $rf (@rpt_files)    { scan_for_summary($rf, 0); }
for my $gf (@ggserr_files) { scan_for_summary($gf, 1); }
for my $al (@admin_logs)   { scan_for_summary($al, 1); }

# Build full consolidated report
my @out;
my $now_str = scalar(localtime());
push @out, "==========================================================================";
push @out, " ORACLE GOLDENGATE REPLICAT ABEND & LOG INVESTIGATION REPORT";
push @out, "==========================================================================";
push @out, " Deployment          : $deployment";
push @out, " Target Replicat     : $rep_name";
push @out, " Log Source          : $source_desc" if $source_desc ne "";
push @out, " Generated At        : $now_str";
push @out, " Report Files Scanned: " . (scalar(@rpt_files)    ? join(", ", @rpt_files)    : "(None)");
push @out, " Admin Server Logs   : " . (scalar(@admin_logs)   ? join(", ", @admin_logs)   : "(Not found / skipped)");
push @out, " ggserr / Messages   : " . (scalar(@ggserr_files) ? join(", ", @ggserr_files) : "(Not found / skipped)");
push @out, "==========================================================================";
push @out, "";

# Section 1: Current Replicat Status & Checkpoint
push @out, ">>> [1] CURRENT REPLICAT STATUS & CHECKPOINT (info replicat $rep_name detail):";
if (defined($info_file) && -s $info_file && open(my $ifh, '<', $info_file)) {
    while (my $l = <$ifh>) {
        $l =~ s/\r?\n$//;
        next if $l =~ /^(Oracle GoldenGate|Copyright|Version|OGG \(|connect |set pager|exit$)/i;
        next if $l =~ /^\s*$/;
        push @out, "    $l";
    }
    close($ifh);
} else {
    push @out, "    (No info detail output captured)";
}
push @out, "";

# Section 2: Root Cause Error Summary
push @out, ">>> [2] IDENTIFIED ROOT-CAUSE ERRORS (OGG / ORA CODES):";
if (keys %err_counts) {
    for my $code (sort { $err_counts{$b} <=> $err_counts{$a} || $a cmp $b } keys %err_counts) {
        push @out, sprintf("    %-10s (Count: %3d) : %s", $code, $err_counts{$code}, $err_sample{$code});
        if (exists $ERROR_HINTS{$code}) {
            push @out, "               [HINT] $ERROR_HINTS{$code}";
        }
    }
} else {
    push @out, "    [OK] No ERROR OGG- or ORA- abend errors found in scanned reports/logs.";
}
if (keys %tables_hit) {
    push @out, "";
    push @out, "    Tables Referenced Near Errors (Heartbeat Tables Excluded):";
    for my $t (sort { $tables_hit{$b} <=> $tables_hit{$a} } keys %tables_hit) {
        push @out, sprintf("      - %-38s (mentions: %d)", $t, $tables_hit{$t});
    }
}
push @out, "";

# Section 3: ABEND / STOP / START Timeline
push @out, ">>> [3] ABEND / STOP / START TIMELINE (Last 25 Events):";
if (@timeline) {
    my %seen_tl;
    my @uniq_tl = grep { !$seen_tl{$_}++ } @timeline;
    @uniq_tl = @uniq_tl[ (scalar(@uniq_tl) - 25) .. $#uniq_tl ] if scalar(@uniq_tl) > 25;
    for my $t (@uniq_tl) { push @out, "    $t"; }
} else {
    push @out, "    (No ABEND/STOP/START transition timestamps found in scanned reports/logs.)";
}
push @out, "";

# Section 4: Replicat Report File Extracts
push @out, ">>> [4] REPLICAT REPORT FILE ERROR EXTRACTS:";
for my $rf (@rpt_files) {
    my @blks = extract_error_blocks($rf, 2, 4, 15, 0);
    push @out, "  --- Source: $rf (" . scalar(@blks) . " error block(s)) ---";
    if (@blks) {
        for my $b (@blks) {
            push @out, $b;
            push @out, "  ------------------------------------------------------------------------";
        }
    } else {
        push @out, "    (No error blocks found in $rf)";
    }
}
if (defined($view_rpt_file) && -s $view_rpt_file && open(my $tfh, '<', $view_rpt_file)) {
    my @rlines = <$tfh>;
    close($tfh);
    chomp @rlines;
    my $st = (scalar(@rlines) > 35) ? (scalar(@rlines) - 35) : 0;
    push @out, "  --- Tail of Active Report ($rep_name - Last 35 Lines) ---";
    for my $i ($st .. $#rlines) {
        next if $rlines[$i] =~ /HEARTBEAT|GG_CHKPT|CHKPT/i;
        push @out, "    $rlines[$i]";
    }
}
push @out, "";

# Section 5: Admin Server Log Extracts
push @out, ">>> [5] ADMIN SERVER LOG EXTRACTS (adminsrvr*.log for $rep_name):";
if (@admin_logs) {
    for my $al (@admin_logs) {
        my @blks = extract_error_blocks($al, 1, 2, 20, 1);
        push @out, "  --- Source: $al (" . scalar(@blks) . " matching block(s)) ---";
        if (@blks) {
            for my $b (@blks) {
                push @out, $b;
                push @out, "  ------------------------------------------------------------------------";
            }
        } else {
            push @out, "    (No matching $rep_name error/state lines in $al)";
        }
    }
} else {
    push @out, "    (No adminsrvr*.log files retrieved or found.)";
}
push @out, "";

# Section 6: ggserr.log / REST /messages Extracts
push @out, ">>> [6] GGSERR.LOG / DEPLOYMENT MESSAGES EXTRACTS (for $rep_name):";
if (@ggserr_files) {
    for my $gf (@ggserr_files) {
        my @blks = extract_error_blocks($gf, 1, 2, 25, 1);
        push @out, "  --- Source: $gf (" . scalar(@blks) . " matching block(s)) ---";
        if (@blks) {
            for my $b (@blks) {
                push @out, $b;
                push @out, "  ------------------------------------------------------------------------";
            }
        } else {
            push @out, "    (No matching $rep_name error/state lines in $gf)";
        }
    }
} else {
    push @out, "    (ggserr.log / REST messages not found or empty.)";
}
push @out, "==========================================================================";

open(my $ofh, '>', $out_report) or die "Cannot write $out_report: $!";
for my $l (@out) { print $ofh "$l\n"; }
close($ofh);

for my $l (@out) {
    print "$l\n";
}
EOF_PERL_ABINV

# Native AIX Perl 4-Tab Formatted Excel (.xlsx) Exporter for Option 12 (Current LAG & Memory Stats)
# Tabs: [1] Overview & Memory  [2] Apply Processes  [3] Table & Stale Stats  [4] Sessions & Txns
# Uses core IO::Compress::Zip (zero external packages), with zip CLI fallback
cat << 'EOF_PERL_CUR' > "${WORKDIR}/cur_stats_to_excel.pl"
use strict;
use warnings;

my ($stats_dir, $output_file, $deployment, $replicat, $apply_name, $lookback_hrs, $rep_mode) = @ARGV;
$rep_mode ||= "UNKNOWN";
$deployment   ||= "N/A";
$replicat     ||= "N/A";
$apply_name   ||= "N/A";
$lookback_hrs ||= "24";

sub xml_esc {
    my ($v) = @_;
    $v = "" unless defined $v;
    $v =~ s/&/&amp;/g;
    $v =~ s/</&lt;/g;
    $v =~ s/>/&gt;/g;
    $v =~ s/"/&quot;/g;
    $v =~ s/'/&apos;/g;
    return $v;
}

sub norm_num {
    my ($v) = @_;
    return "" unless defined $v;
    $v =~ s/^\s+//;
    $v =~ s/\s+$//;
    $v =~ s/^\./0./;
    $v =~ s/^-\./-0./;
    return $v;
}

sub col_letter {
    my ($idx) = @_;
    my $str = "";
    $idx++;
    while ($idx > 0) {
        my $rem = ($idx - 1) % 26;
        $str = chr(65 + $rem) . $str;
        $idx = int(($idx - 1) / 26);
    }
    return $str;
}

sub cell_str {
    my ($col, $row, $val, $style) = @_;
    my $ref = col_letter($col) . $row;
    return qq(<c r="$ref" t="inlineStr" s="$style"><is><t>) . xml_esc($val) . qq(</t></is></c>);
}

sub cell_num {
    my ($col, $row, $val, $style) = @_;
    my $ref = col_letter($col) . $row;
    my $nv = norm_num($val);
    if ($nv =~ /^-?[0-9]+(\.[0-9]+)?$/) {
        return qq(<c r="$ref" t="n" s="$style"><v>$nv</v></c>);
    }
    return qq(<c r="$ref" t="inlineStr" s="$style"><is><t>) . xml_esc($val) . qq(</t></is></c>);
}

sub read_psv {
    my ($file, $min_cols) = @_;
    $min_cols ||= 1;
    my @out;
    return @out unless -s $file;
    open(my $fh, '<', $file) or return @out;
    while (my $line = <$fh>) {
        $line =~ s/\r?\n$//;
        next if $line =~ /^\s*$/;
        next if $line =~ /^(ORA-|SP2-|ERROR:|old\s+\d+|new\s+\d+)/;
        my @c = split(/\|/, $line, -1);
        next if scalar(@c) < $min_cols;
        for my $v (@c) {
            $v = "" unless defined $v;
            $v =~ s/^\s+//;
            $v =~ s/\s+$//;
        }
        push @out, \@c;
    }
    close($fh);
    return @out;
}

# Load all collected PSV sections
my @mem_waits    = read_psv("$stats_dir/01_mem_waits.psv", 5);
my @total_sga    = read_psv("$stats_dir/02_total_sga.psv", 2);
my @sga_comps    = read_psv("$stats_dir/03_sga_components.psv", 4);
my @sp_stats     = read_psv("$stats_dir/04_streams_pool.psv", 4);
my @sp_top       = read_psv("$stats_dir/05_streams_sgastat.psv", 4);
my @rep_params   = read_psv("$stats_dir/06_rep_params.psv", 3);
my @rep_pga      = read_psv("$stats_dir/07_rep_pga.psv", 7);
my @buf_queues   = read_psv("$stats_dir/08_buf_queues.psv", 5);
my @peer_trails  = read_psv("$stats_dir/00_peer_trails.psv", 9);
my @chkpt_assess = read_psv("$stats_dir/00_chkpt_assessment.psv", 13);
my @abend_hist   = read_psv("$stats_dir/00_abend_events.psv", 8);
my @sp_rec       = read_psv("$stats_dir/04b_streams_recommendation.psv", 3);
my @all_gg_sga   = read_psv("$stats_dir/06b_all_gg_sga.psv", 3);
my @coord_wm     = read_psv("$stats_dir/09_coord_watermark.psv", 6);
my @apply_errs   = read_psv("$stats_dir/10_apply_errors.psv", 6);
my @recv_target  = read_psv("$stats_dir/11_receiver_target.psv", 6);
my @recv_active  = read_psv("$stats_dir/12_receiver_active.psv", 6);
my @coord_target = read_psv("$stats_dir/13_coord_target.psv", 10);
my @coord_all    = read_psv("$stats_dir/14_coord_all.psv", 4);
my @srv_workers  = read_psv("$stats_dir/15_apply_servers.psv", 9);
my @tbl_stats    = read_psv("$stats_dir/16_table_stats.psv", 9);
my @stale_stats  = read_psv("$stats_dir/17_stale_stats.psv", 9);
my @active_sess  = read_psv("$stats_dir/18_active_sessions.psv", 11);
my @uncomm_txns  = read_psv("$stats_dir/19_uncommitted_txns.psv", 8);
my @longops      = read_psv("$stats_dir/20_longops.psv", 8);
my @hist_summary = read_psv("$stats_dir/00_hist_vel_summary.psv", 3);
my @hist_hourly  = read_psv("$stats_dir/00_hist_hourly.psv", 8);
my @vel_summary  = read_psv("$stats_dir/00_velocity_summary.psv", 3);
my @vel_workers  = read_psv("$stats_dir/00_velocity_workers.psv", 12);
my @vel_tables   = read_psv("$stats_dir/00_velocity_tables.psv", 6);
my @active_alrts = read_psv("$stats_dir/00_active_alerts.psv", 3);
my @spill_txns   = read_psv("$stats_dir/01b_apply_spill_txn.psv", 4);
my @db_mem_cmp   = read_psv("$stats_dir/27_prod_db_mem_cmp.psv", 6);
my @rep_prm_cmp  = read_psv("$stats_dir/28_prod_rep_prm_cmp.psv", 6);
my @act_backups  = read_psv("$stats_dir/20b_active_backups.psv", 5);
my @dnr_rows     = read_psv("$stats_dir/00_donot_restart.psv", 17);
my @txn_move     = read_psv("$stats_dir/00_txn_movement.psv", 3);
my @last_txns    = read_psv("$stats_dir/00_last_txns.psv", 9);
my @abend_imp_s  = read_psv("$stats_dir/00_abend_impact_summary.psv", 10);
my @abend_imp    = read_psv("$stats_dir/00_abend_impact.psv", 9);

my $styles_xml = <<'EOF_STYLES';
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <numFmts count="2">
    <numFmt numFmtId="164" formatCode="#,##0.00"/>
    <numFmt numFmtId="165" formatCode="#,##0"/>
  </numFmts>
  <fonts count="7">
    <font><sz val="10"/><color rgb="FF1F2933"/><name val="Calibri"/></font>
    <font><b/><sz val="14"/><color rgb="FFFFFFFF"/><name val="Calibri"/></font>
    <font><b/><sz val="11"/><color rgb="FFFFFFFF"/><name val="Calibri"/></font>
    <font><b/><sz val="10"/><color rgb="FFFFFFFF"/><name val="Calibri"/></font>
    <font><b/><sz val="10"/><color rgb="FF8A5300"/><name val="Calibri"/></font>
    <font><b/><sz val="10"/><color rgb="FF9B1C1C"/><name val="Calibri"/></font>
    <font><b/><sz val="10"/><color rgb="FF065F46"/><name val="Calibri"/></font>
  </fonts>
  <fills count="9">
    <fill><patternFill patternType="none"/></fill>
    <fill><patternFill patternType="gray125"/></fill>
    <fill><patternFill patternType="solid"><fgColor rgb="FF1B365D"/></patternFill></fill>
    <fill><patternFill patternType="solid"><fgColor rgb="FF2C5282"/></patternFill></fill>
    <fill><patternFill patternType="solid"><fgColor rgb="FFF4F7FA"/></patternFill></fill>
    <fill><patternFill patternType="solid"><fgColor rgb="FFFFF3CD"/></patternFill></fill>
    <fill><patternFill patternType="solid"><fgColor rgb="FFF8D7DA"/></patternFill></fill>
    <fill><patternFill patternType="solid"><fgColor rgb="FFD9E2EC"/></patternFill></fill>
    <fill><patternFill patternType="solid"><fgColor rgb="FFECFDF5"/></patternFill></fill>
  </fills>
  <borders count="2">
    <border><left/><right/><top/><bottom/><diagonal/></border>
    <border>
      <left style="thin"><color rgb="FFD0D7DE"/></left>
      <right style="thin"><color rgb="FFD0D7DE"/></right>
      <top style="thin"><color rgb="FFD0D7DE"/></top>
      <bottom style="thin"><color rgb="FFD0D7DE"/></bottom>
      <diagonal/>
    </border>
  </borders>
  <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
  <cellXfs count="17">
    <xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>
    <xf numFmtId="0" fontId="1" fillId="2" borderId="0" xfId="0" applyFont="1" applyFill="1" applyAlignment="1"><alignment horizontal="left" vertical="center"/></xf>
    <xf numFmtId="0" fontId="2" fillId="3" borderId="0" xfId="0" applyFont="1" applyFill="1" applyAlignment="1"><alignment horizontal="left" vertical="center"/></xf>
    <xf numFmtId="0" fontId="3" fillId="2" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="center" vertical="center" wrapText="1"/></xf>
    <xf numFmtId="0" fontId="0" fillId="0" borderId="1" xfId="0" applyFont="1" applyBorder="1" applyAlignment="1"><alignment horizontal="left" vertical="center"/></xf>
    <xf numFmtId="0" fontId="0" fillId="4" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="left" vertical="center"/></xf>
    <xf numFmtId="164" fontId="0" fillId="0" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>
    <xf numFmtId="164" fontId="0" fillId="4" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>
    <xf numFmtId="164" fontId="4" fillId="5" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>
    <xf numFmtId="164" fontId="5" fillId="6" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>
    <xf numFmtId="0" fontId="0" fillId="7" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="left" vertical="center"/></xf>
    <xf numFmtId="165" fontId="0" fillId="0" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>
    <xf numFmtId="165" fontId="0" fillId="4" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>
    <xf numFmtId="0" fontId="6" fillId="8" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="left" vertical="center"/></xf>
    <xf numFmtId="0" fontId="5" fillId="6" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="left" vertical="center"/></xf>
    <xf numFmtId="0" fontId="4" fillId="5" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="left" vertical="center"/></xf>
    <xf numFmtId="0" fontId="0" fillId="7" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="left" vertical="center"/></xf>
  </cellXfs>
  <cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>
</styleSheet>
EOF_STYLES

# Generic table builder helper for sheets
sub add_section_table {
    my ($rows_ref, $merges_ref, $r_ref, $title, $headers_ref, $data_ref, $col_types_ref, $empty_msg, $span_cols) = @_;
    my $ncols = scalar(@$headers_ref);
    my $m_end = ($span_cols && $span_cols > $ncols) ? $span_cols : $ncols;
    my $end_col = col_letter($m_end - 1);

    # Section Banner
    push @$rows_ref, qq(<row r="$$r_ref" ht="22" customHeight="1">)
        . cell_str(0, $$r_ref, $title, 2)
        . join("", map { cell_str($_, $$r_ref, "", 2) } (1 .. $m_end - 1)) . qq(</row>);
    push @$merges_ref, "A$$r_ref:${end_col}$$r_ref";
    $$r_ref++;

    # Header Row
    my $hxml = qq(<row r="$$r_ref" ht="24" customHeight="1">);
    for my $i (0 .. $ncols - 1) {
        $hxml .= cell_str($i, $$r_ref, $headers_ref->[$i], 3);
    }
    $hxml .= qq(</row>);
    push @$rows_ref, $hxml;
    $$r_ref++;

    if (scalar(@$data_ref) == 0) {
        push @$rows_ref, qq(<row r="$$r_ref" ht="19" customHeight="1">)
            . cell_str(0, $$r_ref, $empty_msg, 4)
            . join("", map { cell_str($_, $$r_ref, "", 4) } (1 .. $m_end - 1)) . qq(</row>);
        push @$merges_ref, "A$$r_ref:${end_col}$$r_ref";
        $$r_ref++;
    } else {
        my $idx = 0;
        for my $d (@$data_ref) {
            my $zebra = ($idx % 2 == 1);
            my $rxml  = qq(<row r="$$r_ref" ht="19" customHeight="1">);
            for my $i (0 .. $ncols - 1) {
                my $val  = defined($d->[$i]) ? $d->[$i] : "";
                my $type = $col_types_ref->[$i] || "s";
                if ($type eq "f") {
                    my $st = $zebra ? 7 : 6;
                    $rxml .= cell_num($i, $$r_ref, $val, $st);
                } elsif ($type eq "i") {
                    my $st = $zebra ? 12 : 11;
                    $rxml .= cell_num($i, $$r_ref, $val, $st);
                } elsif ($type eq "pct") {
                    my $nv = norm_num($val);
                    my $st = ($nv =~ /^[0-9.]+$/ && $nv >= 85) ? 9 : (($nv =~ /^[0-9.]+$/ && $nv >= 70) ? 8 : ($zebra ? 7 : 6));
                    $rxml .= cell_num($i, $$r_ref, $val, $st);
                } elsif ($type eq "stale") {
                    my $st = (uc($val) eq "YES") ? 14 : 13;
                    $rxml .= cell_str($i, $$r_ref, $val, $st);
                } elsif ($type eq "stalepct") {
                    my $nv = norm_num($val);
                    my $st = ($nv =~ /^[0-9.]+$/ && $nv >= 20) ? 9 : (($nv =~ /^[0-9.]+$/ && $nv >= 10) ? 8 : ($zebra ? 7 : 6));
                    $rxml .= cell_num($i, $$r_ref, $val, $st);
                } elsif ($type eq "wait") {
                    my $st = ($val =~ /Waiting for memory/i) ? 14 : ($zebra ? 5 : 4);
                    $rxml .= cell_str($i, $$r_ref, $val, $st);
                } elsif ($type eq "cmpst") {
                    my $uv = uc($val);
                    my $st = ($uv eq "ALERT_MISMATCH" || $uv eq "WARN_DIFF") ? 15 : (($uv eq "OK_MATCH") ? 13 : ($zebra ? 5 : 4));
                    $rxml .= cell_str($i, $$r_ref, $val, $st);
                } else {
                    my $st = $zebra ? 5 : 4;
                    $rxml .= cell_str($i, $$r_ref, $val, $st);
                }
            }
            $rxml .= qq(</row>);
            push @$rows_ref, $rxml;
            $$r_ref++;
            $idx++;
        }
    }
    $$r_ref++; # blank spacer row
}

sub build_sheet_xml {
    my ($rows_ref, $merges_ref, $col_widths_ref, $is_selected) = @_;
    my $sel = $is_selected ? qq( tabSelected="1") : "";
    my @cols_xml;
    for my $i (0 .. $#$col_widths_ref) {
        my $c = $i + 1;
        push @cols_xml, qq(    <col min="$c" max="$c" width="$col_widths_ref->[$i]" customWidth="1"/>);
    }
    my $m_xml = "";
    if (scalar(@$merges_ref) > 0) {
        $m_xml = qq(  <mergeCells count=") . scalar(@$merges_ref) . qq(">\n)
               . join("\n", map { qq(    <mergeCell ref="$_"/>) } @$merges_ref)
               . qq(\n  </mergeCells>);
    }
    return qq(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <sheetViews><sheetView$sel workbookViewId="0"/></sheetViews>
  <cols>
) . join("\n", @cols_xml) . qq(
  </cols>
  <sheetData>
) . join("\n", @$rows_ref) . qq(
  </sheetData>
$m_xml
</worksheet>);
}

# ==============================================================================
# TAB 1: Overview & Memory
# ==============================================================================
my (@s1_rows, @s1_merges);
my $r1 = 1;
my $gen_time = scalar(localtime());
push @s1_rows, qq(<row r="1" ht="28" customHeight="1">)
    . cell_str(0, 1, "Oracle GoldenGate Current LAG & Memory Diagnostics Report", 1)
    . join("", map { cell_str($_, 1, "", 1) } (1..9)) . qq(</row>);
push @s1_merges, "A1:J1";
$r1 = 3;

my $tot_sga_gb  = (@total_sga && defined($total_sga[0][0])) ? $total_sga[0][0] : "N/A";
my $sga_tgt_gb  = (@total_sga && defined($total_sga[0][1])) ? $total_sga[0][1] : "N/A";
my $mem_w_cnt   = scalar(@mem_waits);
my $mem_w_badge = ($mem_w_cnt > 0) ? "ALERT: $mem_w_cnt Receiver(s) Waiting for Memory!" : "OK - No Receivers Waiting for Memory";

my $chk_status  = (@chkpt_assess && defined($chkpt_assess[0][1]))  ? $chkpt_assess[0][1]  : "N/A";
my $chk_verdict = (@chkpt_assess && defined($chkpt_assess[0][12])) ? $chkpt_assess[0][12] : "N/A";
my $chk_st_code = ($chk_status eq "ABENDED" || $chk_status eq "STOPPED") ? 14 : (($chk_verdict =~ /^ALL CAUGHT UP/) ? 13 : 15);
my $ab_cnt      = scalar(@abend_hist);
my $ab_badge    = ($ab_cnt > 0) ? "ALERT: $ab_cnt ABEND/STOP Event(s) Detected in Report (Lag may be outage catch-up, NOT a big transaction!)" : "OK - No Recent ABEND/STOP Events in Active Report";

my $hvel_badge   = (@hist_summary && defined($hist_summary[0][1])) ? "$hist_summary[0][1] -- $hist_summary[0][2]" : "Unavailable";
my $hvel_st_code = ($hvel_badge =~ /^(REAL-TIME|CATCHING UP|CUMULATIVE)/) ? 13 : (($hvel_badge =~ /^(FALLING)/) ? 14 : 15);
my $vel_badge    = (@vel_summary && defined($vel_summary[0][1])) ? "$vel_summary[0][1] -- $vel_summary[0][2]" : "Not run yet (available via post-export Live Capture)";
my $vel_st_code  = ($vel_badge =~ /^(ALL CAUGHT UP|CATCHING UP|MOVING)/) ? 13 : (($vel_badge =~ /^(STALLED|NOT MOVING|SLOW SQL|FALLING)/) ? 14 : 15);

my $bkp_cnt   = scalar(@act_backups);
my $bkp_badge = ($bkp_cnt > 0) ? "ALERT: $bkp_cnt Backup Operation(s) Currently In Progress (Competes with Redo/Apply I/O!)" : "OK - No Active RMAN / Hot Backup Detected";
my $spl_cnt   = scalar(@spill_txns);
my $spl_badge = ($spl_cnt > 0) ? "ALERT: $spl_cnt Spilled Transaction(s) on Disk (SYSAUX)!" : "OK - No Integrated Apply Disk Spill Rows in DBA_APPLY_SPILL_TXN";

my @meta_s1 = (
    ["Deployment", $deployment, 4],
    ["Target Replicat / Mode", "$replicat ($apply_name) | Mode: $rep_mode", 4],
    ["Lookback Window (Hours)", "$lookback_hrs hr(s)", 4],
    ["Active Alerts Count", (scalar(@active_alrts) > 0 ? "ALERT: " . scalar(@active_alrts) . " Active Alert(s) / Warning(s) - See Section 00 Below" : "OK - 0 Critical Alerts"), (scalar(@active_alrts) > 0 ? 14 : 13)],
    ["Backup In Progress Check", $bkp_badge, ($bkp_cnt > 0 ? 14 : 13)],
    ["Wait-on-Memory Disk Spill Check", $spl_badge, ($spl_cnt > 0 ? 14 : 13)],
    ["DO-NOT-RESTART Safety Guard", (scalar(@dnr_rows) > 0 ? "CRITICAL: DO NOT RESTART $replicat! " . $dnr_rows[0][16] : "OK - No multi-hour uncommitted transaction at rollback risk"), (scalar(@dnr_rows) > 0 ? 14 : 13)],
    ["Time Since Chkpt / True Lag", (@chkpt_assess && defined($chkpt_assess[0][7]) ? "Time Since Chkpt: $chkpt_assess[0][7] | True Lag: " . ($chkpt_assess[0][15] || $chkpt_assess[0][7]) . " (Last Commit TS: $chkpt_assess[0][5])" : "N/A"), $chk_st_code],
    ["Heartbeat Delay Explanation", (@chkpt_assess && defined($chkpt_assess[0][14]) && $chkpt_assess[0][14] >= 300 ? sprintf("No heartbeat from Source for %s (~%.2f hrs since %s). Because trails are read serially, the current big transaction must be processed first and blocks newer heartbeats; once it commits, CHECKPOINT_TS will move forward.", $chkpt_assess[0][7], $chkpt_assess[0][14]/3600.0, $chkpt_assess[0][5]) : "OK - Heartbeats arriving normally from Source"), (@chkpt_assess && defined($chkpt_assess[0][14]) && $chkpt_assess[0][14] >= 300 ? 14 : 13)],
    ["Replicat Checkpoint Status", $chk_verdict, $chk_st_code],
    ["Historical Speed (Zero-Wait)", $hvel_badge, $hvel_st_code],
    ["Live Stopwatch Speed Verdict", $vel_badge, $vel_st_code],
    ["ABEND / Outage Check", $ab_badge, ($ab_cnt > 0 ? 14 : 13)],
    ["Memory Wait Status", $mem_w_badge, ($mem_w_cnt > 0 ? 14 : 13)],
    ["Total SGA Size (GB)", $tot_sga_gb, 6],
    ["SGA Target (GB)", $sga_tgt_gb, 6],
    ["Report Generated", $gen_time, 4],
);
for my $m (@meta_s1) {
    if ($m->[2] == 6) {
        push @s1_rows, qq(<row r="$r1" ht="20" customHeight="1">) . cell_str(0, $r1, $m->[0], 10) . cell_num(1, $r1, $m->[1], 6) . qq(</row>);
    } else {
        push @s1_rows, qq(<row r="$r1" ht="20" customHeight="1">)
            . cell_str(0, $r1, $m->[0], 10)
            . cell_str(1, $r1, $m->[1], $m->[2])
            . join("", map { cell_str($_, $r1, "", $m->[2]) } (2..6)) . qq(</row>);
        push @s1_merges, "B${r1}:G${r1}";
    }
    $r1++;
}
$r1++;

if (scalar(@active_alrts) > 0) {
    add_section_table(\@s1_rows, \@s1_merges, \$r1,
        "00. ACTIVE ALERTS & WARNINGS SUMMARY (Highlighted Issues Requiring Attention)",
        ["Severity", "Category", "Alert / Warning Details"],
        \@active_alrts, ["wait", "s", "s"],
        "No active alerts.", 10
    );
}

if (scalar(@act_backups) > 0) {
    add_section_table(\@s1_rows, \@s1_merges, \$r1,
        "00b. ALERT: ACTIVE DATABASE BACKUP IN PROGRESS (RMAN / Hot Backup)",
        ["Source", "SID / ID", "Backup Operation", "Progress / Status", "Start / Est End"],
        \@act_backups, ["s", "s", "s", "s", "s"],
        "No active backups.", 10
    );
}

if (scalar(@db_mem_cmp) > 0) {
    add_section_table(\@s1_rows, \@s1_merges, \$r1,
        "00c. Prod vs. Current DB Memory Parameters Comparison",
        ["Parameter", "Prod Value", "Current Config", "Dynamic SGA", "Status", "Comparison Note"],
        \@db_mem_cmp, ["s", "s", "s", "s", "s", "s"],
        "DB memory comparison not run.", 10
    );
}

if (scalar(@rep_prm_cmp) > 0) {
    add_section_table(\@s1_rows, \@s1_merges, \$r1,
        "00d. Prod vs. Current Replicat Parameter (.prm) Comparison ($replicat)",
        ["Category", "Parameter / Table", "Prod Value", "Current Value", "Status", "Comparison Note"],
        \@rep_prm_cmp, ["s", "s", "s", "s", "cmpst", "s"],
        "Replicat parameter comparison not run.", 10
    );
}

add_section_table(\@s1_rows, \@s1_merges, \$r1,
    "0a. Trail Processing & Peer Replicat Comparison (How Far Behind vs. Other Replicats)",
    ["Replicat", "Status", "Trail File", "Seqno", "RBA", "Checkpoint TS", "Chkpt Lag", "Since Chkpt", "Files Behind", "Role"],
    \@peer_trails, ["s", "s", "s", "i", "i", "s", "s", "s", "i", "s"],
    "No trail file info parsed from adminclient.", 10
);

if (scalar(@txn_move) > 0) {
    add_section_table(\@s1_rows, \@s1_merges, \$r1,
        "0a2. Active Transaction Movement Check & Last Completed Transaction Summary",
        ["Transaction Metric", "Status / Value", "TXN#, SQL_ID, Table & Movement Details"],
        \@txn_move, ["s", "s", "s"],
        "No transaction movement data captured.", 10
    );
}

if (scalar(@last_txns) > 0) {
    add_section_table(\@s1_rows, \@s1_merges, \$r1,
        "0a3. Recent Completed Transactions Processed (TXN# / XID, Duration & Volume)",
        ["TXN# (XID)", "SID,SERIAL#", "SQL_ID", "Table Involved", "Start TS", "End TS", "Duration", "Rows / Activity", "Source"],
        \@last_txns, ["s", "s", "s", "s", "s", "s", "s", "s", "s"],
        "No prior completed transactions found in ASH/AWR.", 10
    );
}

if (scalar(@abend_imp_s) > 0) {
    my $ab_mode = $abend_imp_s[0][11] || "ACTIVE_IMPACT";
    my @sum_kv;
    my $sec_hdr;
    if ($ab_mode eq "HISTORICAL_RECOVERED") {
        $sec_hdr = "0b2a. HISTORICAL RESTART / ABEND POST-MORTEM (NO ACTIVE IMPACT - ALREADY RECOVERED)";
        @sum_kv = (
            ["Current Live Status",           "RECOVERED / NO ACTIVE IMPACT", ($abend_imp_s[0][13] || $abend_imp_s[0][10] || "Caught up")],
            ["Lag Started (Pre-Restart)",     $abend_imp_s[0][1], "Pre-Restart Window (Lag Start -> Restart): " . $abend_imp_s[0][4]],
            ["ABEND / Restart Time",          $abend_imp_s[0][2], "Post-Restart Recovery (Restart -> Cleared): " . ($abend_imp_s[0][12] || "N/A")],
            ["Lag Cleared (Recovered)",       $abend_imp_s[0][3], "Total Lag Episode Span (Start -> Cleared): " . $abend_imp_s[0][5]],
            ["Historical DML Summary",        $abend_imp_s[0][6], "Rows/Undo: " . $abend_imp_s[0][7] . " | " . $abend_imp_s[0][8]],
            ["POST-MORTEM VERDICT",           $abend_imp_s[0][0], $abend_imp_s[0][9]],
        );
    } else {
        $sec_hdr = "0b2a. ABEND / RESTART CONSOLIDATED IMPACT VERDICT (Full Lost/Replay Window: Last HB/Commit -> Current Time)";
        @sum_kv = (
            ["Last HB / Commit TS (Start)",   $abend_imp_s[0][1], "Trail position: " . ($abend_imp_s[0][10] || "N/A")],
            ["ABEND / Restart Time",          $abend_imp_s[0][2], "Pre-Restart Work Lost: " . $abend_imp_s[0][4]],
            ["Current Report Time",           $abend_imp_s[0][3], "Total Lost / Replay Window (Last Commit -> Now): " . $abend_imp_s[0][5]],
            ["Impacted Transactions Summary", $abend_imp_s[0][6], "Est. Rows: " . $abend_imp_s[0][7] . " | " . $abend_imp_s[0][8]],
            ["CONSOLIDATED IMPACT VERDICT",   $abend_imp_s[0][0], $abend_imp_s[0][9]],
        );
    }
    add_section_table(\@s1_rows, \@s1_merges, \$r1,
        $sec_hdr,
        ["Impact Metric", "Timestamp / Value", "Consolidated Summary & Details"],
        \@sum_kv, ["s", "s", "s"],
        "No ABEND/Restart impact detected.", 10
    );
}
if (scalar(@abend_imp) > 0) {
    my $ab_mode_t = (scalar(@abend_imp_s) > 0 && ($abend_imp_s[0][11] || "") eq "HISTORICAL_RECOVERED")
        ? "0b2b. HISTORICAL DML TRANSACTIONS AROUND LAST RESTART (ALREADY RECOVERED)"
        : "0b2b. CONSOLIDATED LIST OF IMPACTED TRANSACTIONS (Last HB/Commit -> Current Time)";
    add_section_table(\@s1_rows, \@s1_merges, \$r1,
        $ab_mode_t,
        ["Phase / Event", "SID,SERIAL#", "TXN_ID / XID", "SQL_ID", "Table Involved", "Activity Window (Start -> End)", "Rows / LCRs", "Undo / Rollback", "Window Context"],
        \@abend_imp, ["s", "s", "s", "s", "s", "s", "s", "s", "s"],
        "No impacted transactions found.", 10
    );
}

add_section_table(\@s1_rows, \@s1_merges, \$r1,
    "0b. Recent Replicat ABEND / STOP -> START Events (Distinguishes Outage Catch-up vs. Big Transaction)",
    ["Replicat", "Event", "Down Time", "Restart Time", "Down (s)", "Downtime", "Error Code", "Error Summary"],
    \@abend_hist, ["s", "s", "s", "s", "i", "s", "s", "s"],
    "OK: No recent ABEND or STOP events detected in active Replicat report.", 10
);

add_section_table(\@s1_rows, \@s1_merges, \$r1,
    "0c. Streams Pool Capacity, Room Left & Replicat Memory Allocation Recommendation (GB)",
    ["Metric", "Value", "Details & Sizing Recommendation"],
    \@sp_rec, ["s", "s", "s"],
    "Streams Pool recommendation unavailable.", 10
);

if (scalar(@hist_summary) > 0) {
    add_section_table(\@s1_rows, \@s1_merges, \$r1,
        "0d. Historical Replicat Speed & Catch-Up Rate (Zero-Wait: Cumulative DB + Last ${lookback_hrs}h History)",
        ["Historical Velocity Metric", "Rate / Value", "Diagnostic Details"],
        \@hist_summary, ["s", "s", "s"],
        "Historical speed unavailable.", 10
    );
}
if (scalar(@hist_hourly) > 0) {
    add_section_table(\@s1_rows, \@s1_merges, \$r1,
        "0e. Historical Hourly Lag Burn Rate Breakdown (Last ${lookback_hrs}h, Up to 12 Active Hours)",
        ["Hour (EST)", "Samples", "Start Lag (s)", "End Lag (s)", "Max Lag (s)", "Net Burn (s/min)", "Speed (x RT)", "Trend"],
        \@hist_hourly, ["s", "i", "i", "i", "i", "s", "s", "s"],
        "No historical heartbeat hourly rows found.", 10
    );
}
if (scalar(@vel_summary) > 0) {
    add_section_table(\@s1_rows, \@s1_merges, \$r1,
        "0f. Live Replicat Speed, Velocity & Catch-Up ETA (Post-Export Stopwatch; Immune to OGG-25116)",
        ["Live Velocity Metric", "Live Rate / Value", "Diagnostic Details"],
        \@vel_summary, ["s", "s", "s"],
        "Live capture not executed.", 10
    );
}
if (scalar(@vel_workers) > 0) {
    add_section_table(\@s1_rows, \@s1_merges, \$r1,
        "0g. Per-Worker Apply Server Live Throughput (LCRs/sec, Open Txn Undo/sec & Buffer Gets/sec)",
        ["Srv ID", "SID", "State", "LCR Delta", "LCRs/sec", "Undo Delta", "Undo/sec", "BufGets Delta", "Gets/sec", "SQL_ID"],
        \@vel_workers, ["i", "i", "s", "i", "f", "i", "f", "i", "i", "s"],
        "No apply workers sampled.", 10
    );
}
if (scalar(@vel_tables) > 0) {
    add_section_table(\@s1_rows, \@s1_merges, \$r1,
        "0h. Live Table DML Velocity During Sample Window (V\$GOLDENGATE_TABLE_STATS Delta - Heartbeat Excluded)",
        ["Owner.Table", "Ins Delta", "Upd Delta", "Del Delta", "Total Delta", "Live Rows/sec"],
        \@vel_tables, ["s", "i", "i", "i", "i", "f"],
        "No table DML deltas recorded during sample window.", 10
    );
}

add_section_table(\@s1_rows, \@s1_merges, \$r1,
    "1. Memory Waits Check (V\$GG_APPLY_RECEIVER WHERE STATE = 'Waiting for memory')",
    ["SID", "SERIAL#", "Apply Name", "Startup Time", "State", "Current Position"],
    \@mem_waits, ["i", "i", "s", "s", "wait", "s"],
    "OK: No GoldenGate Apply Receivers are currently waiting for memory.", 7
);

add_section_table(\@s1_rows, \@s1_merges, \$r1,
    "2. Streams Pool Size, Allocation & Current Usage (V\$STREAMS_POOL_STATISTICS)",
    ["Current Size (GB)", "Allocated / Used (GB)", "Usage (%)", "SGA Target (GB)", "Shrink Phase"],
    \@sp_stats, ["f", "f", "pct", "f", "i"],
    "No rows returned from V\$STREAMS_POOL_STATISTICS.", 7
);

add_section_table(\@s1_rows, \@s1_merges, \$r1,
    "3. Replicat Memory Allocation Parameters (DBA_APPLY_PARAMETERS for $apply_name)",
    ["Parameter", "Configured Value", "Set By User"],
    \@rep_params, ["s", "s", "s"],
    "No apply parameters found for $apply_name (Classic/Non-Integrated Replicat or insufficient privileges).", 7
);

add_section_table(\@s1_rows, \@s1_merges, \$r1,
    "4. Replicat Process Memory Usage - PGA Used vs Allocated (V\$PROCESS + V\$SESSION for $apply_name)",
    ["Role", "SID", "SERIAL#", "Process", "PGA Used (MB)", "PGA Alloc (MB)", "PGA Max (MB)"],
    \@rep_pga, ["s", "i", "i", "s", "f", "f", "f"],
    "No active Integrated Apply processes found in V\$PROCESS/V\$SESSION for $apply_name.", 7
);

add_section_table(\@s1_rows, \@s1_merges, \$r1,
    "5. SGA Dynamic Components Breakdown (V\$SGA_DYNAMIC_COMPONENTS)",
    ["Component", "Current Size (GB)", "Min Size (GB)", "Max Size (GB)"],
    \@sga_comps, ["s", "f", "f", "f"],
    "No rows returned from V\$SGA_DYNAMIC_COMPONENTS.", 7
);

add_section_table(\@s1_rows, \@s1_merges, \$r1,
    "6. Top Streams Pool Consumers (V\$SGASTAT WHERE POOL = 'streams pool')",
    ["Pool", "Allocation Name", "Size (MB)", "Size (GB)"],
    \@sp_top, ["s", "s", "f", "f"],
    "No allocations found in V\$SGASTAT for streams pool.", 7
);

add_section_table(\@s1_rows, \@s1_merges, \$r1,
    "7a. Integrated Apply Disk Spill Check (DBA_APPLY_SPILL_TXN - Wait-on-Memory Pressure)",
    ["Apply Name", "Transaction XID", "First Msg Time", "Spilled Msg Count", "Spill Creation Time"],
    \@spill_txns, ["s", "s", "s", "i", "s"],
    "OK: No transactions currently spilled to SYSAUX in DBA_APPLY_SPILL_TXN for $apply_name.", 7
);

my $bufq_empty = ($rep_mode =~ /PARALLEL/i)
    ? "No active buffered queues / spill records found."
    : "[BYPASSED] Buffered Queue & Spill Status (V\$BUFFERED_QUEUES) skipped because $replicat is $rep_mode (not a PARALLEL Replicat).";
add_section_table(\@s1_rows, \@s1_merges, \$r1,
    "7b. Buffered Queues / Spill Activity (V\$BUFFERED_QUEUES - Parallel Replicats Only)",
    ["Queue Schema", "Queue Name", "Buffered Msgs", "Spill Msgs", "Cumulative Spill Msgs"],
    ($rep_mode =~ /PARALLEL/i ? \@buf_queues : []), ["s", "s", "i", "i", "i"],
    $bufq_empty, 7
);

add_section_table(\@s1_rows, \@s1_merges, \$r1,
    "8. All Configured GG MAX_SGA_SIZE Allocations (DBA_APPLY_PARAMETERS & DBA_CAPTURE_PARAMETERS)",
    ["Role", "Process Name", "Configured MAX_SGA_SIZE"],
    \@all_gg_sga, ["s", "s", "s"],
    "No MAX_SGA_SIZE rows returned.", 10
);

add_section_table(\@s1_rows, \@s1_merges, \$r1,
    "9. Apply Coordinator Watermark & Last Applied Timestamp (V\$GG_APPLY_COORDINATOR - No Heartbeat Tables)",
    ["Apply Name", "State", "Low Watermark Msg Create (EST)", "High Watermark Msg Create (EST)", "Last Applied Time (EST)", "Watermark Lag (s)"],
    \@coord_wm, ["s", "s", "s", "s", "s", "f"],
    "No coordinator watermark timestamps found for $apply_name.", 10
);

add_section_table(\@s1_rows, \@s1_merges, \$r1,
    "10. Recent Database Apply Errors (DBA_APPLY_ERROR for $apply_name)",
    ["Apply Name", "Error Creation Time", "Error Number", "Local Txn ID", "Msg Count", "Error Message"],
    \@apply_errs, ["s", "s", "i", "s", "i", "s"],
    "OK: No errors logged in DBA_APPLY_ERROR for $apply_name.", 10
);

my $sheet1_xml = build_sheet_xml(\@s1_rows, \@s1_merges, [28, 22, 30, 14, 16, 22, 14, 14, 14, 24], 1);

# ==============================================================================
# TAB 2: Apply Processes
# ==============================================================================
my (@s2_rows, @s2_merges);
my $r2 = 1;
push @s2_rows, qq(<row r="1" ht="28" customHeight="1">)
    . cell_str(0, 1, "GoldenGate Inbound Apply Processes ($apply_name & Instance Overview)", 1)
    . join("", map { cell_str($_, 1, "", 1) } (1..9)) . qq(</row>);
push @s2_merges, "A1:J1";
$r2 = 3;

add_section_table(\@s2_rows, \@s2_merges, \$r2,
    "1. Apply Receiver Status & Current Position ($apply_name)",
    ["SID", "SERIAL#", "Apply Name", "Startup Time", "State", "Current Position"],
    \@recv_target, ["i", "i", "s", "s", "wait", "s"],
    "No receiver found in V\$GG_APPLY_RECEIVER for $apply_name.", 10
);

add_section_table(\@s2_rows, \@s2_merges, \$r2,
    "2. All Non-Idle Apply Receivers (Excluding 'Waiting for message from client')",
    ["SID", "SERIAL#", "Apply Name", "Startup Time", "State", "Current Position"],
    \@recv_active, ["i", "i", "s", "s", "wait", "s"],
    "All Apply Receivers are currently idle ('Waiting for message from client').", 10
);

add_section_table(\@s2_rows, \@s2_merges, \$r2,
    "3. Apply Coordinator Details ($apply_name)",
    ["SID", "SERIAL#", "Apply Name", "State", "Total Received", "Total Assigned", "Total Applied", "Total Errors", "Wait Deps", "Wait Commits"],
    \@coord_target, ["i", "i", "s", "s", "i", "i", "i", "i", "i", "i"],
    "No coordinator found in V\$GG_APPLY_COORDINATOR for $apply_name.", 10
);

add_section_table(\@s2_rows, \@s2_merges, \$r2,
    "4. All Apply Coordinators Overview",
    ["Apply Name", "State", "Total Applied", "Total Errors"],
    \@coord_all, ["s", "s", "i", "i"],
    "No rows returned from V\$GG_APPLY_COORDINATOR.", 10
);

add_section_table(\@s2_rows, \@s2_merges, \$r2,
    "5. Apply Server Workers ($apply_name - V\$GG_APPLY_SERVER)",
    ["SID", "SERIAL#", "Server ID", "Apply Name", "State", "Msg Seq", "Msgs Applied", "Elapsed Apply (s)", "Transaction ID"],
    \@srv_workers, ["i", "i", "i", "s", "s", "i", "i", "f", "s"],
    "No worker rows returned from V\$GG_APPLY_SERVER for $apply_name.", 10
);

my $sheet2_xml = build_sheet_xml(\@s2_rows, \@s2_merges, [14, 14, 22, 22, 26, 20, 16, 16, 18, 16], 0);

# ==============================================================================
# TAB 3: Table & Stale Stats
# ==============================================================================
my (@s3_rows, @s3_merges);
my $r3 = 1;
push @s3_rows, qq(<row r="1" ht="28" customHeight="1">)
    . cell_str(0, 1, "GoldenGate Table DML Activity & Optimizer Stats Freshness ($apply_name - Last ${lookback_hrs}h)", 1)
    . join("", map { cell_str($_, 1, "", 1) } (1..8)) . qq(</row>);
push @s3_merges, "A1:I1";
$r3 = 3;

add_section_table(\@s3_rows, \@s3_merges, \$r3,
    "1. GoldenGate Table DML & Wait Dependency Stats (V\$GOLDENGATE_TABLE_STATS - Last ${lookback_hrs} Hours)",
    ["Table Owner", "Table Name", "Total Inserts", "Total Updates", "Total Deletes", "Total DMLs", "Wait Deps", "Collisions/Errs", "Last Update"],
    \@tbl_stats, ["s", "s", "i", "i", "i", "i", "i", "i", "s"],
    "No table activity found in V\$GOLDENGATE_TABLE_STATS for $apply_name in the last ${lookback_hrs} hour(s).", 9
);

add_section_table(\@s3_rows, \@s3_merges, \$r3,
    "2. Optimizer Statistics Freshness & Stale % for Active Replicat Tables (DBA_TABLES / DBA_TAB_STATISTICS / DBA_TAB_MODIFICATIONS)",
    ["Owner", "Table Name", "Stats Num Rows", "Last Analyzed", "Stale Stats", "Mod Inserts", "Mod Updates", "Mod Deletes", "% Change"],
    \@stale_stats, ["s", "s", "i", "s", "stale", "i", "i", "i", "stalepct"],
    "No active table statistics found (or no tables matched in V\$GOLDENGATE_TABLE_STATS).", 9
);

my $sheet3_xml = build_sheet_xml(\@s3_rows, \@s3_merges, [18, 32, 16, 22, 16, 16, 16, 16, 22], 0);

# ==============================================================================
# TAB 4: Sessions & Txns
# ==============================================================================
my (@s4_rows, @s4_merges);
my $r4 = 1;
push @s4_rows, qq(<row r="1" ht="28" customHeight="1">)
    . cell_str(0, 1, "Active GoldenGate Sessions, Uncommitted Transactions & Long Operations", 1)
    . join("", map { cell_str($_, 1, "", 1) } (1..10)) . qq(</row>);
push @s4_merges, "A1:K1";
$r4 = 3;

add_section_table(\@s4_rows, \@s4_merges, \$r4,
    "1. Active GoldenGate / Apply Sessions w/ Table Involved (V\$SESSION + V\$SQL + V\$SQL_PLAN)",
    ["SID", "SERIAL#", "Username", "Program", "SQL_ID", "Table Involved", "Event", "Wait Class", "Wait (s)", "Elapsed (s)", "SQL Text Snippet"],
    \@active_sess, ["i", "i", "s", "s", "s", "s", "s", "s", "i", "i", "s"],
    "No active GoldenGate / Apply sessions currently executing SQL.", 11
);

add_section_table(\@s4_rows, \@s4_merges, \$r4,
    "2. Open / Uncommitted Transactions w/ Locked Table (V\$SESSION + V\$TRANSACTION)",
    ["SID", "SERIAL#", "Username", "Action", "Locked Table", "Txn Start Time", "Status", "Undo Recs"],
    \@uncomm_txns, ["i", "i", "s", "s", "s", "s", "s", "i"],
    "No open uncommitted user transactions found.", 11
);

add_section_table(\@s4_rows, \@s4_merges, \$r4,
    "3. Running Long Operations (V\$SESSION_LONGOPS WHERE TOTALWORK > SOFAR)",
    ["SQL_ID", "SID", "Operation", "Start Time", "Total Work", "So Far", "% Done", "Est End Time"],
    \@longops, ["s", "i", "s", "s", "i", "i", "s", "s"],
    "No running SYS/GG long operations currently active.", 11
);

my $sheet4_xml = build_sheet_xml(\@s4_rows, \@s4_merges, [12, 12, 16, 24, 16, 32, 24, 15, 12, 14, 48], 0);

my $content_types = <<'EOF_CT';
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
  <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
  <Default Extension="xml" ContentType="application/xml"/>
  <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
  <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
  <Override PartName="/xl/worksheets/sheet2.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
  <Override PartName="/xl/worksheets/sheet3.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
  <Override PartName="/xl/worksheets/sheet4.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
  <Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>
</Types>
EOF_CT

my $root_rels = <<'EOF_RR';
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
</Relationships>
EOF_RR

my $wb_xml = <<'EOF_WB';
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <sheets>
    <sheet name="Overview &amp; Memory" sheetId="1" r:id="rId1"/>
    <sheet name="Apply Processes" sheetId="2" r:id="rId2"/>
    <sheet name="Table &amp; Stale Stats" sheetId="3" r:id="rId3"/>
    <sheet name="Sessions &amp; Txns" sheetId="4" r:id="rId4"/>
  </sheets>
  <calcPr calcId="124519" fullCalcOnLoad="1"/>
</workbook>
EOF_WB

my $wb_rels = <<'EOF_WBR';
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
  <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/>
  <Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet3.xml"/>
  <Relationship Id="rId4" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet4.xml"/>
  <Relationship Id="rId5" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
</Relationships>
EOF_WBR

my %entries = (
    '[Content_Types].xml'        => $content_types,
    '_rels/.rels'                => $root_rels,
    'xl/workbook.xml'            => $wb_xml,
    'xl/_rels/workbook.xml.rels' => $wb_rels,
    'xl/styles.xml'              => $styles_xml,
    'xl/worksheets/sheet1.xml'   => $sheet1_xml,
    'xl/worksheets/sheet2.xml'   => $sheet2_xml,
    'xl/worksheets/sheet3.xml'   => $sheet3_xml,
    'xl/worksheets/sheet4.xml'   => $sheet4_xml,
);

my $written = 0;
eval {
    require IO::Compress::Zip;
    my @keys = sort keys %entries;
    my $first_name = shift @keys;
    my $z = IO::Compress::Zip->new(
        $output_file,
        Name => $first_name,
    ) or die "Zip error: $IO::Compress::Zip::ZipError\n";
    $z->print($entries{$first_name});
    for my $name (@keys) {
        $z->newStream(Name => $name) or die "Zip stream error: $IO::Compress::Zip::ZipError\n";
        $z->print($entries{$name});
    }
    $z->close() or die "Zip close error: $IO::Compress::Zip::ZipError\n";
    $written = 1;
};

if (!$written) {
    my $stage_dir = "$output_file.stage_$$";
    for my $sub ("", "/_rels", "/xl", "/xl/_rels", "/xl/worksheets") {
        mkdir "$stage_dir$sub";
    }
    for my $name (keys %entries) {
        open(my $efh, '>', "$stage_dir/$name") or die "Cannot write $stage_dir/$name: $!";
        print $efh $entries{$name};
        close($efh);
    }
    my $rc = system("cd \"$stage_dir\" && zip -q -r \"$output_file\" . >/dev/null 2>&1");
    system("rm -rf \"$stage_dir\"");
    $written = 1 if $rc == 0 && -s $output_file;
}

if ($written) {
    print "CUR_STATS_EXCEL_OK|$output_file\n";
    exit 0;
} else {
    die "ERROR: Could not create Excel file $output_file (neither IO::Compress::Zip nor zip CLI available).\n";
}
EOF_PERL_CUR

# Native AIX Perl: ANSI-Color-Safe Page-by-Page Spacebar Pager (v10.17)
# Stops after each screenful; SPACE = Next Page, b = Prev Page, Enter = +1 Line, q = Continue to Prompts
cat << 'EOF_PERL_PAGER' > "${WORKDIR}/page_report.pl"
use strict;
use warnings;
use POSIX qw(:termios_h);

my ($file_path, $title) = @ARGV;
$title ||= "LIVE DIAGNOSTICS REPORT";

exit 0 unless defined($file_path) && -f $file_path;
open(my $fh, '<', $file_path) or die "Cannot open $file_path: $!\n";
my @lines = <$fh>;
close($fh);

my $total = scalar(@lines);
exit 0 if $total == 0;

# Non-interactive / piped stdout fallback: print entire file cleanly without blocking
if (!-t STDOUT) {
    print @lines;
    exit 0;
}

# Acquire interactive TTY handle (/dev/tty preferred; fallback to STDIN if STDIN is a TTY)
my ($tty, $close_tty) = (undef, 0);
if (open(my $tfh, '<', '/dev/tty')) {
    $tty = $tfh;
    $close_tty = 1;
} elsif (-t STDIN) {
    $tty = \*STDIN;
    $close_tty = 0;
} else {
    print @lines;
    exit 0;
}

# Detect terminal height (AIX-safe: stty size -> tput lines -> $LINES -> 24)
my $rows = 0;
my $stty_sz = `{ stty size < /dev/tty; } 2>/dev/null`;
if (defined($stty_sz) && $stty_sz =~ /^\s*(\d+)\s+(\d+)/) {
    $rows = $1 + 0;
}
if ($rows <= 0) {
    my $tp = `tput lines 2>/dev/null`;
    $rows = $1 + 0 if defined($tp) && $tp =~ /(\d+)/;
}
if ($rows <= 0 && defined($ENV{LINES}) && $ENV{LINES} =~ /^(\d+)$/) {
    $rows = $1 + 0;
}
$rows = 24 if $rows < 12;
my $page_sz = $rows - 2;
$page_sz = 10 if $page_sz < 10;

# If report already fits in a single screen, print directly without pausing
if ($total <= $page_sz) {
    print @lines;
    close($tty) if $close_tty;
    exit 0;
}

# Use POSIX::Termios directly on the TTY fd (zero external stty calls, 100% AIX 7 core Perl)
my $tty_fd   = fileno($tty);
my $termios  = POSIX::Termios->new();
my $orig_lfl = undef;
my $orig_min = undef;
my $orig_tim = undef;
my $tty_mod  = 0;

if (defined($tty_fd) && $termios->getattr($tty_fd)) {
    $orig_lfl = $termios->getlflag();
    $orig_min = $termios->getcc(VMIN);
    $orig_tim = $termios->getcc(VTIME);
    $termios->setlflag($orig_lfl & ~(ICANON | ECHO));
    $termios->setcc(VMIN, 1);
    $termios->setcc(VTIME, 0);
    $tty_mod = 1 if $termios->setattr($tty_fd, TCSANOW);
}

my $restored = 0;
sub restore_tty {
    return if $restored || !$tty_mod;
    $restored = 1;
    $termios->setlflag($orig_lfl);
    $termios->setcc(VMIN,  $orig_min);
    $termios->setcc(VTIME, $orig_tim);
    $termios->setattr($tty_fd, TCSANOW);
}

sub enable_raw_tty {
    return unless $tty_mod;
    $restored = 0;
    $termios->setlflag($orig_lfl & ~(ICANON | ECHO));
    $termios->setcc(VMIN, 1);
    $termios->setcc(VTIME, 0);
    $termios->setattr($tty_fd, TCSANOW);
}
$SIG{INT}  = sub { restore_tty(); print STDOUT "\r\033[2K\n"; exit 130; };
$SIG{TERM} = sub { restore_tty(); print STDOUT "\r\033[2K\n"; exit 143; };
$SIG{HUP}  = sub { restore_tty(); exit 129; };
$SIG{QUIT} = sub { restore_tty(); print STDOUT "\r\033[2K\n"; exit 131; };
$SIG{TSTP} = sub { restore_tty(); $SIG{TSTP} = 'DEFAULT'; kill 'TSTP', $$; };
$SIG{CONT} = sub { $SIG{TSTP} = sub { restore_tty(); $SIG{TSTP} = 'DEFAULT'; kill 'TSTP', $$; }; enable_raw_tty(); };
END { restore_tty(); }

local $| = 1;
my $idx = 0;
my $total_pages = int(($total + $page_sz - 1) / $page_sz);

while ($idx < $total) {
    my $end = $idx + $page_sz - 1;
    $end = $total - 1 if $end >= $total;

    for my $i ($idx .. $end) {
        print STDOUT $lines[$i];
    }

    last if $end >= $total - 1;

    my $cur_page = int($end / $page_sz) + 1;
    my $pct      = int((($end + 1) / $total) * 100);
    printf STDOUT "\033[1;37;44m -- %s | Page %d/%d (Lines %d-%d of %d, %d%%) | [SPACE] Next  [b] Back  [Enter] +1 Line  [q] Continue  [Ctrl+C/Ctrl+X] Exit -- \033[0m",
        $title, $cur_page, $total_pages, $idx + 1, $end + 1, $total, $pct;

    my $ch = "";
    my $nread = sysread($tty, $ch, 1);
    print STDOUT "\r\033[2K";

    last if !defined($nread) || $nread <= 0;

    if ($ch eq ' ' || $ch eq 'f' || $ch eq 'F') {
        $idx = $end + 1;
    } elsif ($ch eq "\r" || $ch eq "\n" || $ch eq 'j' || $ch eq 'J') {
        my $nxt = $end + 1;
        if ($nxt < $total) {
            print STDOUT $lines[$nxt];
            $idx = $nxt + 1;
            while ($idx < $total) {
                my $cp2 = int(($idx - 1) / $page_sz) + 1;
                my $p2  = int(($idx / $total) * 100);
                printf STDOUT "\033[1;37;44m -- %s | Page %d/%d (Line %d of %d, %d%%) | [SPACE] Next  [b] Back  [Enter] +1 Line  [q] Continue  [Ctrl+C/Ctrl+X] Exit -- \033[0m",
                    $title, $cp2, $total_pages, $idx, $total, $p2;
                my $ch2 = "";
                my $nr2 = sysread($tty, $ch2, 1);
                print STDOUT "\r\033[2K";
                last if !defined($nr2) || $nr2 <= 0;
                if ($ch2 eq "\r" || $ch2 eq "\n" || $ch2 eq 'j' || $ch2 eq 'J') {
                    print STDOUT $lines[$idx];
                    $idx++;
                } elsif ($ch2 eq ' ' || $ch2 eq 'f' || $ch2 eq 'F') {
                    last;
                } elsif ($ch2 eq 'b' || $ch2 eq 'B') {
                    $idx = $idx - (2 * $page_sz);
                    $idx = 0 if $idx < 0;
                    print STDOUT "\033[2J\033[H";
                    last;
                } elsif ($ch2 eq "\x03") {
                    restore_tty();
                    print STDOUT "\n";
                    exit 130;
                } elsif ($ch2 eq "\x18") {
                    restore_tty();
                    print STDOUT "\n";
                    exit 131;
                } elsif ($ch2 eq 'q' || $ch2 eq 'Q' || $ch2 eq "\x04" || $ch2 eq "\x1b") {
                    print STDOUT "    (Skipped remaining report pages -- full report saved at: $file_path)\n";
                    $idx = $total;
                    last;
                }
            }
        } else {
            last;
        }
    } elsif ($ch eq 'b' || $ch eq 'B') {
        $idx = $idx - $page_sz;
        $idx = 0 if $idx < 0;
        print STDOUT "\033[2J\033[H";
    } elsif ($ch eq "\x03") {
        restore_tty();
        print STDOUT "\n";
        exit 130;
    } elsif ($ch eq "\x18") {
        restore_tty();
        print STDOUT "\n";
        exit 131;
    } elsif ($ch eq 'q' || $ch eq 'Q' || $ch eq "\x04" || $ch eq "\x1b") {
        print STDOUT "    (Skipped remaining report pages -- full report saved at: $file_path)\n";
        last;
    } else {
        $idx = $end + 1;
    }
}

restore_tty();
close($tty) if $close_tty;
exit 0;
EOF_PERL_PAGER

# ------------------------------------------------------------------------------
# 3. HELPER FUNCTIONS: Run OGG CLI & REST Commands safely
# ------------------------------------------------------------------------------
# Write OGG AdminClient connect line safely (supports passwords with @, #, $, !, _, \, ")
# Auto-switches between QUOTED and UNQUOTED if AdminClient build treats quotes literally!
OGG_OBY_PASS_MODE="QUOTED"

function write_ogg_connect_line {
    _OUT_OBY="$1"
    _DEP_ARG="$2"
    if [ "${OGG_OBY_PASS_MODE}" = "UNQUOTED" ]; then
        if [ -n "${_DEP_ARG}" ]; then
            printf 'connect %s deployment %s as %s password %s\n' "${OGG_URL}" "${_DEP_ARG}" "${OGG_USER}" "${OGG_PASS}" > "${_OUT_OBY}"
        else
            printf 'connect %s as %s password %s\n' "${OGG_URL}" "${OGG_USER}" "${OGG_PASS}" > "${_OUT_OBY}"
        fi
    else
        _OGG_PASS_Q=$(printf '%s' "${OGG_PASS}" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')
        if [ -n "${_DEP_ARG}" ]; then
            printf 'connect %s deployment %s as %s password "%s"\n' "${OGG_URL}" "${_DEP_ARG}" "${OGG_USER}" "${_OGG_PASS_Q}" > "${_OUT_OBY}"
        else
            printf 'connect %s as %s password "%s"\n' "${OGG_URL}" "${OGG_USER}" "${_OGG_PASS_Q}" > "${_OUT_OBY}"
        fi
    fi
}

function run_ogg_sm_cmd {
    _LOG_FILE="$1"

    rm -f "${WORKDIR}/_exec.oby"
    touch "${WORKDIR}/_exec.oby"
    chmod 600 "${WORKDIR}/_exec.oby"
    write_ogg_connect_line "${WORKDIR}/_exec.oby" ""
    printf 'info deployment *\n' >> "${WORKDIR}/_exec.oby"
    printf 'exit\n' >> "${WORKDIR}/_exec.oby"

    cat "${WORKDIR}/_exec.oby" | "${ADMINCLIENT}" > "${_LOG_FILE}" 2>&1

    # Automatic fallback: some OGG 19c AdminClient builds pass literal quotes in `password "..."`
    # when special chars like # or @ are present. Retry once UNQUOTED if auth failed & password has no whitespace.
    if [ "${OGG_OBY_PASS_MODE}" = "QUOTED" ] && grep -i "password is incorrect" "${_LOG_FILE}" >/dev/null 2>&1; then
        case "${OGG_PASS}" in
            *" "*|*"	"*) ;;
            *)
                _ALT_LOG="${_LOG_FILE}.unq"
                OGG_OBY_PASS_MODE="UNQUOTED"
                rm -f "${WORKDIR}/_exec.oby"
                touch "${WORKDIR}/_exec.oby"
                chmod 600 "${WORKDIR}/_exec.oby"
                write_ogg_connect_line "${WORKDIR}/_exec.oby" ""
                printf 'info deployment *\n' >> "${WORKDIR}/_exec.oby"
                printf 'exit\n' >> "${WORKDIR}/_exec.oby"
                cat "${WORKDIR}/_exec.oby" | "${ADMINCLIENT}" > "${_ALT_LOG}" 2>&1
                if ! grep -i "password is incorrect" "${_ALT_LOG}" >/dev/null 2>&1; then
                    mv "${_ALT_LOG}" "${_LOG_FILE}"
                else
                    rm -f "${_ALT_LOG}"
                    OGG_OBY_PASS_MODE="QUOTED"
                fi
                ;;
        esac
    fi
}

function run_ogg_cmd {
    _LOG_FILE="$1"
    shift

    rm -f "${WORKDIR}/_exec.oby"
    touch "${WORKDIR}/_exec.oby"
    chmod 600 "${WORKDIR}/_exec.oby"
    write_ogg_connect_line "${WORKDIR}/_exec.oby" "${DEPLOYMENT}"
    printf 'set pager cat\n' >> "${WORKDIR}/_exec.oby"

    while [ $# -gt 0 ]; do
        printf '%s\n' "$1" >> "${WORKDIR}/_exec.oby"
        shift
    done

    printf 'exit\n' >> "${WORKDIR}/_exec.oby"

    if [ "${_LOG_FILE}" = "STDOUT" ]; then
        cat "${WORKDIR}/_exec.oby" | "${ADMINCLIENT}"
    else
        cat "${WORKDIR}/_exec.oby" | "${ADMINCLIENT}" > "${_LOG_FILE}" 2>&1
    fi
}

function page_report_file {
    _PR_FILE="$1"
    _PR_TITLE="$2"
    [ -s "${_PR_FILE}" ] || return 0
    if [ -x "/usr/bin/perl" ] && [ -f "${WORKDIR}/page_report.pl" ]; then
        /usr/bin/perl "${WORKDIR}/page_report.pl" "${_PR_FILE}" "${_PR_TITLE}"
        _PR_RC=$?
        restore_terminal_state
        if [ ${_PR_RC} -eq 130 ] || [ ${_PR_RC} -eq 131 ]; then
            printf '\n>>> Script cancelled -- terminal restored to standard prompt.\n' > /dev/tty 2>/dev/null
            exit ${_PR_RC}
        fi
        [ -c /dev/tty ] && stty quit '^X' < /dev/tty 2>/dev/null
    elif [ -t 1 ] && [ -x "/usr/bin/more" ]; then
        /usr/bin/more "${_PR_FILE}"
        _PR_RC=$?
        restore_terminal_state
        if [ ${_PR_RC} -eq 130 ] || [ ${_PR_RC} -eq 131 ]; then
            exit ${_PR_RC}
        fi
        [ -c /dev/tty ] && stty quit '^X' < /dev/tty 2>/dev/null
    else
        cat "${_PR_FILE}"
    fi
}

# Native REST caller for AIX (uses curl if installed, otherwise native AIX Perl)
function run_ogg_rest {
    _METHOD="$1"
    _ENDPOINT="$2"
    _PAYLOAD="$3"
    _FULL_URL="${OGG_URL}${_ENDPOINT}"

    if [ -x "/opt/freeware/bin/curl" ]; then
        if [ -n "${_PAYLOAD}" ]; then
            /opt/freeware/bin/curl -s -k -u "${OGG_USER}:${OGG_PASS}" -X "${_METHOD}" -H "Content-Type: application/json" -d "${_PAYLOAD}" "${_FULL_URL}"
        else
            /opt/freeware/bin/curl -s -k -u "${OGG_USER}:${OGG_PASS}" -X "${_METHOD}" "${_FULL_URL}"
        fi
        echo ""
    elif [ -x "/usr/bin/curl" ] || [ -x "/usr/local/bin/curl" ]; then
        if [ -n "${_PAYLOAD}" ]; then
            curl -s -k -u "${OGG_USER}:${OGG_PASS}" -X "${_METHOD}" -H "Content-Type: application/json" -d "${_PAYLOAD}" "${_FULL_URL}"
        else
            curl -s -k -u "${OGG_USER}:${OGG_PASS}" -X "${_METHOD}" "${_FULL_URL}"
        fi
        echo ""
    elif [ -x "/usr/bin/perl" ]; then
        /usr/bin/perl "${WORKDIR}/ogg_rest.pl" "${_METHOD}" "${_FULL_URL}" "${OGG_USER}" "${OGG_PASS}" "${_PAYLOAD}"
    else
        echo "WARNING: Neither curl nor /usr/bin/perl found for REST API call."
    fi
}
cat << 'EOF_AWK' > "${WORKDIR}/parse_chkpt.awk"
/^(REPLICAT|EXTRACT)[[:space:]]+/ ||
/Status[[:space:]]*:/ ||
/Checkpoint Lag/ ||
/Time Since Chkpt/ ||
/Checkpoint table/ ||
/Low Watermark CSN/ ||
/High Watermark CSN/ ||
/Log Read Checkpoint/ ||
/Log Write Checkpoint/ ||
/Recovery Checkpoint/ ||
/Current Checkpoint/ ||
/Input Checkpoint/ ||
/Output Checkpoint/ ||
/Current Read Position/ ||
/Current Write Position/ ||
/^[[:space:]]*(First Record|[0-9]{4}-[0-9]{2}-[0-9]{2}|Seq|Sequence|RBA).*RBA/ {
    print "    " $0
}
EOF_AWK

cat << 'EOF_AWK' > "${WORKDIR}/get_chkpt_seq.awk"
/Log Read Checkpoint.*File/ || /Log Write Checkpoint.*File/ || /Current Checkpoint.*File/ {
    for (i=1; i<=NF; i++) {
        if ($i == "File") {
            val = $(i+1)
            sub(/^.*[A-Za-z_\/]/, "", val)
            if (val ~ /^[0-9]+$/) {
                print val + 0
                exit
            }
        }
    }
}
/Sequence[[:space:]]+[0-9]+/ {
    for (i=1; i<=NF; i++) {
        if ($i ~ /^Sequence/) {
            val = $(i+1)
            gsub(/[,;]/, "", val)
            if (val ~ /^[0-9]+$/) {
                print val + 0
                exit
            }
        }
    }
}
EOF_AWK

cat << 'EOF_AWK' > "${WORKDIR}/get_chkpt_rba.awk"
/RBA[[:space:]]+[0-9]+/ {
    for (i=1; i<=NF; i++) {
        if ($i == "RBA") {
            val = $(i+1)
            gsub(/[,;]/, "", val)
            if (val ~ /^[0-9]+$/) {
                print val
                exit
            }
        }
    }
}
EOF_AWK

cat << 'EOF_AWK' > "${WORKDIR}/get_chkpt_lag.awk"
/Checkpoint Lag/ {
    print $3
    exit
}
/Lag[[:space:]]*:/ {
    sub(/^.*:[[:space:]]*/, "")
    print $1
    exit
}
EOF_AWK

# Pre-Drop Consistency Check & Warning Banner (Prevents Transaction Loss)
function verify_before_drop {
    _PROC_TYPE="$1"
    _PROC_NAME="$2"
    _CACHED_DETAIL="$3"

    echo ""
    print_alert_banner "!!! CRITICAL WARNING: DROPPING ${_PROC_TYPE} [ ${_PROC_NAME} ] !!!"
    echo "  Dropping and recreating a ${_PROC_TYPE} (especially with BEGIN NOW)"
    echo "  WILL SKIP TRANSACTIONS in the pipeline if there is ANY lag!"
    echo ""
    echo "  1. VERIFY ZERO LAG (00:00:00) BEFORE DROPPING:"
    echo "     Wait for lag to drain completely before dropping/recreating."
    echo "  2. IF LAG OR TABLE DISCREPANCIES EXIST (Prevent Missing/Failed Txns):"
    echo "     Use MAPEXCLUDE or HANDLECOLLISIONS in your .prm file BEFORE wildcard"
    echo "     MAP statements, then remove them once lag catches up to 00:00:00:"
    echo "       Example 1 (Skip lagging table temporarily):"
    echo "         MAPEXCLUDE APP_OWNER.SOME_TABLE;"
    echo "       Example 2 (Absorb duplicate/missing row collisions on recreate):"
    echo "         MAP APP_OWNER.SOME_TABLE, TARGET APP_OWNER.SOME_TABLE, HANDLECOLLISIONS;"
    echo "  3. RECORD EXACT RBA & SEQUENCE BELOW FOR ZERO-DATA-LOSS RECOVERY:"
    echo "     Use EXTSEQNO and EXTRBA instead of BEGIN NOW if repositioning."
    echo "=========================================================================="

    _SNAPSHOT_FILE="${WORKDIR}/chkpt_snapshot_${_PROC_NAME}_${TIMESTAMP}.txt"
    if [ -n "${_CACHED_DETAIL}" ] && [ -s "${_CACHED_DETAIL}" ]; then
        cp "${_CACHED_DETAIL}" "${_SNAPSHOT_FILE}"
    else
        if [ "${_PROC_TYPE}" = "distpath" ] || [ "${_PROC_TYPE}" = "DISTPATH" ]; then
            run_ogg_cmd "${_SNAPSHOT_FILE}" "info distpath ${_PROC_NAME} detail"
        else
            run_ogg_cmd "${_SNAPSHOT_FILE}" "info ${_PROC_TYPE} ${_PROC_NAME} detail"
        fi
    fi

    awk -f "${WORKDIR}/get_chkpt_lag.awk" "${_SNAPSHOT_FILE}" > "${WORKDIR}/_clag.tmp"
    read _CHK_LAG < "${WORKDIR}/_clag.tmp"

    awk -f "${WORKDIR}/get_chkpt_seq.awk" "${_SNAPSHOT_FILE}" > "${WORKDIR}/_cseq.tmp"
    read _CHK_SEQ < "${WORKDIR}/_cseq.tmp"

    awk -f "${WORKDIR}/get_chkpt_rba.awk" "${_SNAPSHOT_FILE}" > "${WORKDIR}/_crba.tmp"
    read _CHK_RBA < "${WORKDIR}/_crba.tmp"

    awk -f "${WORKDIR}/get_rep_trail.awk" "${_SNAPSHOT_FILE}" > "${WORKDIR}/_ctrail.tmp"
    read _CHK_TRAIL < "${WORKDIR}/_ctrail.tmp"

    echo ">>> TRANSACTION CONSISTENCY & CHECKPOINT SNAPSHOT [${_PROC_NAME}]:"
    echo "    Current Lag      : ${_CHK_LAG:-<Check details below>}"
    echo "    Trail Prefix     : ${_CHK_TRAIL:-<Check details below>}"
    echo "    Sequence (SEQNO) : ${_CHK_SEQ:-<Check details below>}"
    echo "    Current RBA      : ${_CHK_RBA:-<Check details below>}"
    echo "    Snapshot File    : ${_SNAPSHOT_FILE}"
    echo "--------------------------------------------------------------------------"
    echo ">>> FULL CHECKPOINT DETAILS:"
    awk -f "${WORKDIR}/parse_chkpt.awk" "${_SNAPSHOT_FILE}"
    if [ ! -s "${_SNAPSHOT_FILE}" ]; then
        echo "    [No active detail output returned - process may already be stopped/missing]"
    fi
    echo "--------------------------------------------------------------------------"
    echo ">>> EXACT REPOSITIONING COMMANDS (To Avoid Missing Transactions):"
    if [ -n "${_CHK_SEQ}" ] && [ -n "${_CHK_RBA}" ]; then
        echo "    ALTER ${_PROC_TYPE} ${_PROC_NAME}, EXTSEQNO ${_CHK_SEQ}, EXTRBA ${_CHK_RBA}"
        if [ -n "${_CHK_TRAIL}" ]; then
            echo "    (Or recreate with: EXTTRAIL ${_CHK_TRAIL}, EXTSEQNO ${_CHK_SEQ}, EXTRBA ${_CHK_RBA})"
        fi
    else
        echo "    ALTER ${_PROC_TYPE} ${_PROC_NAME}, EXTSEQNO <seq_no>, EXTRBA <rba_no>"
    fi
    echo "=========================================================================="

    printf "Confirm ZERO LAG & proceed to DROP %s %s? [Type YES to confirm]: " "${_PROC_TYPE}" "${_PROC_NAME}"
    read RAW_CONFIRM < /dev/tty
    CONFIRM_ACT=`echo "${RAW_CONFIRM}" | tr -d '\015 \t '`
    if [ "${CONFIRM_ACT}" != "YES" ]; then
        echo ">>> Aborted drop for ${_PROC_NAME} (did not enter YES)."
        return 1
    fi
    return 0
}


# Reusable Target Database SQL*Plus Discovery & Connection Prompt (Shared by Options 11 & 12)
function init_target_db_conn {
    _CONN_PURPOSE="$1"
    _EXPECT_APPLY="$2"
    _ALIAS_HINT="$3"

    # Locate SQL*Plus binary
    if [ -z "${SQLPLUS_BIN}" ] || [ ! -x "${SQLPLUS_BIN}" ]; then
        if [ -n "${SQLPLUS}" ] && [ -x "${SQLPLUS}" ]; then
            SQLPLUS_BIN="${SQLPLUS}"
        elif [ -n "${ORACLE_HOME}" ] && [ -x "${ORACLE_HOME}/bin/sqlplus" ]; then
            SQLPLUS_BIN="${ORACLE_HOME}/bin/sqlplus"
        else
            _WHICH_SQLP=`whence sqlplus 2>/dev/null`
            [ -z "${_WHICH_SQLP}" ] && _WHICH_SQLP=`which sqlplus 2>/dev/null | grep -v "no sqlplus"`
            if [ -n "${_WHICH_SQLP}" ] && [ -x "${_WHICH_SQLP}" ]; then
                SQLPLUS_BIN="${_WHICH_SQLP}"
            fi
        fi
    fi

    if [ -z "${SQLPLUS_BIN}" ] || [ ! -x "${SQLPLUS_BIN}" ]; then
        printf "Enter full path to sqlplus binary [e.g. /u01/app/oracle/product/19c/bin/sqlplus]: "
        read RAW_SQLP < /dev/tty
        SQLPLUS_BIN=`echo "${RAW_SQLP}" | tr -d '\015 \t '`
        if [ -z "${SQLPLUS_BIN}" ] || [ ! -x "${SQLPLUS_BIN}" ]; then
            print_alert "sqlplus executable not found at [${SQLPLUS_BIN}]. Returning to menu."
            return 1
        fi
    fi

    while true; do
        echo "--------------------------------------------------------------------------"
        echo "Target DB Connection (${_CONN_PURPOSE}):"
        if [ -n "${_ALIAS_HINT}" ]; then
            printf '  %s>>> Replicat OGG Credential Alias (from .prm): [%s]%s\n' "${C_CYN}" "${_ALIAS_HINT}" "${C_RST}"
        fi

        # Step 1: ALWAYS ask for Target DB TNS / Service FIRST (never skipped silently!)
        if [ -n "${LAG_DB_TNS}" ]; then
            printf "  1) Enter Target DB TNS / Service (or 'LOCAL' for \$ORACLE_SID) [Default: %s]: " "${LAG_DB_TNS}"
        else
            printf "  1) Enter Target DB TNS / Service [e.g. TGTDB2, TGTDB1, host:1521/svc, or LOCAL]: "
        fi
        read RAW_TNS < /dev/tty
        TMP_TNS=`echo "${RAW_TNS}" | tr -d '\015 \t '`
        [ -n "${TMP_TNS}" ] && LAG_DB_TNS="${TMP_TNS}"

        if [ -z "${LAG_DB_TNS}" ]; then
            print_alert "Target DB TNS / Service is required (enter TNS alias, host:port/service, or LOCAL)."
            printf "  Try again? [y/n, Default: y]: "
            read RAW_RT1 < /dev/tty
            case "`echo "${RAW_RT1}" | tr -d '\015 \t '`" in
                [nN]) return 1 ;;
                *)    continue ;;
            esac
        fi

        _TNS_UPPER=`echo "${LAG_DB_TNS}" | tr '[:lower:]' '[:upper:]'`

        # Step 2: Prompt for DB User (handles 'sys', 'sys as sysdba', 'user as sysdba', '/ as sysdba')
        if [ "${_TNS_UPPER}" = "LOCAL" ]; then
            _DEF_U="${LAG_DB_USER:-/ as sysdba}"
            printf "  2) Enter Local DB User (e.g. '/ as sysdba' or c##ggadmin) [Default: %s]: " "${_DEF_U}"
        else
            # Never default to '/ as sysdba' when connecting over TNS to a remote Target DB!
            _DEF_U="${LAG_DB_USER}"
            case "${_DEF_U}" in
                /*) _DEF_U="" ;;
            esac
            if [ -n "${_DEF_U}" ]; then
                printf "  2) Enter DB User (e.g. c##ggadmin or 'sys as sysdba') [Default: %s]: " "${_DEF_U}"
            else
                printf "  2) Enter DB User (e.g. c##ggadmin or 'sys as sysdba'): "
            fi
        fi
        read RAW_DBU < /dev/tty
        TMP_DBU=`echo "${RAW_DBU}" | tr -d '\015'`
        if [ -n "${TMP_DBU}" ]; then
            LAG_DB_USER="${TMP_DBU}"
        elif [ -n "${_DEF_U}" ]; then
            LAG_DB_USER="${_DEF_U}"
        else
            LAG_DB_USER=""
        fi

        if [ -z "${LAG_DB_USER}" ]; then
            print_alert "Database user is required."
            continue
        fi

        # Parse optional 'AS SYSDBA' / 'AS SYSOPER' suffix cleanly so CONNECT syntax never breaks!
        _DB_ROLE=""
        _DB_USER_CLEAN="${LAG_DB_USER}"
        _U_LOW=`echo "${LAG_DB_USER}" | tr '[:upper:]' '[:lower:]'`
        case "${_U_LOW}" in
            *" as sysdba"*)
                _DB_ROLE=" AS SYSDBA"
                _DB_USER_CLEAN=`echo "${LAG_DB_USER}" | sed -e 's/[[:space:]]*[Aa][Ss][[:space:]]*[Ss][Yy][Ss][Dd][Bb][Aa][[:space:]]*$//'`
                ;;
            *" as sysoper"*)
                _DB_ROLE=" AS SYSOPER"
                _DB_USER_CLEAN=`echo "${LAG_DB_USER}" | sed -e 's/[[:space:]]*[Aa][Ss][[:space:]]*[Ss][Yy][Ss][Oo][Pp][Ee][Rr][[:space:]]*$//'`
                ;;
            sys)
                _DB_ROLE=" AS SYSDBA"
                _DB_USER_CLEAN="sys"
                ;;
        esac

        # Guard: '/ as sysdba' cannot connect to a remote TNS alias
        if [ "${_TNS_UPPER}" != "LOCAL" ]; then
            case "${_DB_USER_CLEAN}" in
                /*)
                    print_warn "'/' OS authentication only works locally (not with remote TNS [${LAG_DB_TNS}]). Please enter a DB username (e.g. c##ggadmin or sys as sysdba)."
                    continue
                    ;;
            esac
        fi

        # Step 3: Prompt for DB Password (unless LOCAL '/' OS auth)
        case "${_DB_USER_CLEAN}" in
            /*)
                LAG_CONN_STR="${_DB_USER_CLEAN}${_DB_ROLE}"
                ;;
            *)
                if [ -n "${LAG_DB_PASS}" ]; then
                    if [ "${CFG_HAS_LAG_DB_PASS}" -eq 1 ] && [ "${LAG_DB_PASS}" = "${CFG_LAG_DB_PASS_SAVED}" ]; then
                        printf "  3) DB Password for %s@%s [Press Enter to use LAG_DB_PASS from ogg_config.cfg]: " "${_DB_USER_CLEAN}" "${LAG_DB_TNS}"
                    else
                        printf "  3) Enter DB Password for %s@%s [Press Enter to keep current]: " "${_DB_USER_CLEAN}" "${LAG_DB_TNS}"
                    fi
                else
                    printf "  3) Enter DB Password for %s@%s: " "${_DB_USER_CLEAN}" "${LAG_DB_TNS}"
                fi
                stty -echo < /dev/tty 2>/dev/null
                IFS='' read -r RAW_DBP < /dev/tty
                stty echo < /dev/tty 2>/dev/null
                echo ""
                TMP_DBP=`printf '%s' "${RAW_DBP}" | tr -d '\015'`
                [ -n "${TMP_DBP}" ] && LAG_DB_PASS="${TMP_DBP}"

                if [ "${_TNS_UPPER}" = "LOCAL" ]; then
                    LAG_CONN_STR="${_DB_USER_CLEAN}/\"${LAG_DB_PASS}\"${_DB_ROLE}"
                else
                    LAG_CONN_STR="${_DB_USER_CLEAN}/\"${LAG_DB_PASS}\"@${LAG_DB_TNS}${_DB_ROLE}"
                fi
                ;;
        esac

        # Step 4: Live 1-Second Pre-Flight DB Verification (Catches bad TNS/pass, idle instance, missing V$SGA grant, or WRONG PDB!)
        echo "  >>> Verifying live Target DB connection & V\$ dictionary access..."
        _VFY_SQL="${WORKDIR}/_db_verify_$$.sql"
        _VFY_OUT="${WORKDIR}/_db_verify_$$.out"
        _APP_CHK_EXPR="0"
        if [ -n "${_EXPECT_APPLY}" ]; then
            _APP_CHK_EXPR="NVL((SELECT COUNT(*) FROM dba_apply WHERE UPPER(apply_name) = UPPER('${_EXPECT_APPLY}')), 0)"
        fi

        cat << EOF_VFY_SQL > "${_VFY_SQL}"
WHENEVER OSERROR EXIT FAILURE
WHENEVER SQLERROR EXIT FAILURE
SET ECHO OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 2000 TRIMSPOOL ON TAB OFF TERMOUT ON DEFINE OFF
CONNECT ${LAG_CONN_STR}
SELECT 'DB_CONN_OK|' ||
       SYS_CONTEXT('USERENV','INSTANCE_NAME') || '|' ||
       SYS_CONTEXT('USERENV','CON_NAME') || '|' ||
       SYS_CONTEXT('USERENV','SESSION_USER') || '|' ||
       (SELECT status FROM v\$instance)
FROM dual;
WHENEVER SQLERROR CONTINUE
SELECT 'DB_SGA_OK|' ||
       ROUND(NVL((SELECT SUM(value) FROM v\$sga), 0) / 1024 / 1024 / 1024, 2) || '|' ||
       ${_APP_CHK_EXPR}
FROM dual;
EXIT
EOF_VFY_SQL
        chmod 600 "${_VFY_SQL}"
        "${SQLPLUS_BIN}" -s /nolog @"${_VFY_SQL}" > "${_VFY_OUT}" 2>&1
        _VFY_RC=$?
        rm -f "${_VFY_SQL}"

        _CONN_LINE=`grep "^DB_CONN_OK|" "${_VFY_OUT}" | head -n 1`
        _SGA_LINE=`grep "^DB_SGA_OK|" "${_VFY_OUT}" | head -n 1`

        if [ ${_VFY_RC} -ne 0 ] || [ -z "${_CONN_LINE}" ]; then
            print_alert "TARGET DB CONNECTION FAILED! (Cannot run DB diagnostics without a valid OPEN DB session)"
            grep -E "ORA-|SP2-|TNS-|Connected to an idle instance|ERROR" "${_VFY_OUT}" | head -n 12 | sed "s/^/    /"
            if [ ! -s "${_VFY_OUT}" ]; then
                echo "    (No output returned by ${SQLPLUS_BIN})"
            fi
            _BAD_PWD=0
            grep -i "ORA-01017" "${_VFY_OUT}" >/dev/null 2>&1 && _BAD_PWD=1
            rm -f "${_VFY_OUT}"
            printf "  Retry Target DB connection? [y/n, Default: y]: "
            read RAW_RTRY < /dev/tty
            case "`echo "${RAW_RTRY}" | tr -d '\015 \t '`" in
                [nN]) return 1 ;;
                *)    [ "${_BAD_PWD}" -eq 1 ] && LAG_DB_PASS=""; continue ;;
            esac
        fi

        DB_VFY_INST=`echo "${_CONN_LINE}" | awk -F'|' '{print $2}'`
        DB_VFY_CON=`echo "${_CONN_LINE}"  | awk -F'|' '{print $3}'`
        DB_VFY_USER=`echo "${_CONN_LINE}" | awk -F'|' '{print $4}'`
        DB_VFY_STAT=`echo "${_CONN_LINE}" | awk -F'|' '{print $5}'`
        DB_VFY_SGA=`echo "${_SGA_LINE}"   | awk -F'|' '{print $2}'`
        DB_VFY_APP=`echo "${_SGA_LINE}"   | awk -F'|' '{print $3+0}'`
        rm -f "${_VFY_OUT}"

        if [ -z "${_SGA_LINE}" ] || [ "${DB_VFY_SGA}" = "0" ] || [ "${DB_VFY_SGA}" = "0.00" ]; then
            print_warn "Connected to Instance=[${DB_VFY_INST}] PDB=[${DB_VFY_CON}] as [${DB_VFY_USER}], BUT V\$SGA / DBA_APPLY could NOT be read!"
            print_warn "This user likely lacks SELECT_CATALOG_ROLE / SELECT ANY DICTIONARY (which causes Total SGA=0.00 GB & empty sections!)."
            printf "  Connect as a different privileged user (e.g. c##ggadmin or sys as sysdba)? [y/n, Default: y]: "
            read RAW_PRIV < /dev/tty
            case "`echo "${RAW_PRIV}" | tr -d '\015 \t '`" in
                [nN]) break ;;
                *)    LAG_DB_PASS=""; continue ;;
            esac
        fi

        print_ok "Target DB Verified: Instance=${DB_VFY_INST} | Container/PDB=${DB_VFY_CON} | User=${DB_VFY_USER} | Status=${DB_VFY_STAT} | Total SGA=${DB_VFY_SGA} GB"

        # If Option 12 passed an expected Integrated Apply name (e.g. OGG$REP02), warn if NOT found on this DB!
        if [ -n "${_EXPECT_APPLY}" ] && [ "${DB_VFY_APP}" -eq 0 ]; then
            print_warn "Apply process [${_EXPECT_APPLY}] was NOT found in DBA_APPLY on Instance=[${DB_VFY_INST}] / PDB=[${DB_VFY_CON}]!"
            print_warn "You may be connected to the WRONG database (e.g., Staging DB instead of Target DB, or CDB\$ROOT instead of the PDB)."
            printf "  Re-enter Target DB connection for %s? [y/n, Default: y]: " "${_EXPECT_APPLY}"
            read RAW_WRDB < /dev/tty
            case "`echo "${RAW_WRDB}" | tr -d '\015 \t '`" in
                [nN]) break ;;
                *)    continue ;;
            esac
        fi
        break
    done
    return 0
}

# Reusable Deployment Detail Path Discovery (Reads GoldenGate Var Home from Service Manager)
# Populates: DEP_VAR_HOME, DEP_RPT_DIR, DEP_LOG_DIR, DEP_GGSERR, DEP_OGG_HOME, DEP_SM_HOST, DEP_PATH_SRC
function resolve_deployment_paths {
    if [ "${DEP_RESOLVED_NAME}" = "${DEPLOYMENT}" ] && [ -n "${DEP_VAR_HOME}" ]; then
        return 0
    fi

    DEP_RESOLVED_NAME="${DEPLOYMENT}"
    DEP_VAR_HOME=""
    DEP_RPT_DIR=""
    DEP_LOG_DIR=""
    DEP_GGSERR=""
    DEP_OGG_HOME=""
    DEP_SM_HOST=""
    DEP_PATH_SRC="NONE"

    # Extract hostname from OGG_URL as baseline default (e.g. ogg-host.example.com)
    DEP_SM_HOST=`echo "${OGG_URL}" | sed -e 's|^https\{0,1\}://||' -e 's|[:/].*$||'`

    if [ -x "/usr/bin/perl" ]; then
        _INFO_DEP_RAW="${WORKDIR}/_info_dep_${DEPLOYMENT}.raw"
        # First query Service Manager REST API (GET /services/v2/deployments/<DEPLOYMENT>)
        _DET_LINE=`/usr/bin/perl "${WORKDIR}/ogg_deploy_detail.pl" \
            "${OGG_URL}" "${DEPLOYMENT}" "${OGG_USER}" "${OGG_PASS}" "${WORKDIR}" "" 2>/dev/null`
        DEP_VAR_HOME=`echo "${_DET_LINE}" | awk -F'|' '{print $2}'`

        # If REST did not return Var Home, fall back to AdminClient "info deployment <DEPLOYMENT>"
        if [ -z "${DEP_VAR_HOME}" ]; then
            rm -f "${WORKDIR}/_depdet.oby"
            touch "${WORKDIR}/_depdet.oby"
            chmod 600 "${WORKDIR}/_depdet.oby"
            write_ogg_connect_line "${WORKDIR}/_depdet.oby" ""
            printf 'info deployment %s\n' "${DEPLOYMENT}" >> "${WORKDIR}/_depdet.oby"
            printf 'exit\n' >> "${WORKDIR}/_depdet.oby"
            cat "${WORKDIR}/_depdet.oby" | "${ADMINCLIENT}" > "${_INFO_DEP_RAW}" 2>&1
            rm -f "${WORKDIR}/_depdet.oby"

            _DET_LINE=`/usr/bin/perl "${WORKDIR}/ogg_deploy_detail.pl" \
                "" "${DEPLOYMENT}" "" "" "${WORKDIR}" "${_INFO_DEP_RAW}" 2>/dev/null`
        fi

        DEP_VAR_HOME=`echo "${_DET_LINE}" | awk -F'|' '{print $2}'`
        DEP_RPT_DIR=`echo "${_DET_LINE}"  | awk -F'|' '{print $3}'`
        DEP_LOG_DIR=`echo "${_DET_LINE}"  | awk -F'|' '{print $4}'`
        DEP_GGSERR=`echo "${_DET_LINE}"   | awk -F'|' '{print $5}'`
        DEP_OGG_HOME=`echo "${_DET_LINE}" | awk -F'|' '{print $6}'`
        _SMH=`echo "${_DET_LINE}"         | awk -F'|' '{print $7}'`
        DEP_PATH_SRC=`echo "${_DET_LINE}" | awk -F'|' '{print $8}'`
        [ -n "${_SMH}" ] && DEP_SM_HOST="${_SMH}"
    fi

    # Allow config override OGG_VAR_HOME if Service Manager didn't expose it
    if [ -z "${DEP_VAR_HOME}" ] && [ -n "${OGG_VAR_HOME}" ]; then
        DEP_VAR_HOME="${OGG_VAR_HOME}"
        DEP_RPT_DIR="${DEP_VAR_HOME}/lib/report"
        DEP_LOG_DIR="${DEP_VAR_HOME}/log"
        DEP_GGSERR="${DEP_VAR_HOME}/log/ggserr.log"
        DEP_PATH_SRC="CONFIG"
    fi

    return 0
}

# Reusable Remote OGG Server Log Fetcher (SSH as oogguser@ogg-host -> Single Connection)
# Usage: fetch_remote_ogg_logs "<REP_CSV>" "<LOCAL_STAGE_DIR>" "<PROMPT_MODE: ALWAYS|AUTO>"
# Sets:  REMOTE_FETCH_RC (0=ok, 1=skipped/failed), REMOTE_RPT_STAGE, REMOTE_LOG_STAGE,
#        REMOTE_SAVED_FILES (comma-separated), REMOTE_RPT_CNT, REMOTE_ADMIN_CNT, REMOTE_GGSERR_CNT,
#        REMOTE_SOURCE_DESC
function fetch_remote_ogg_logs {
    _FR_REPS="$1"
    _FR_STAGE="$2"
    _FR_MODE="$3"

    REMOTE_FETCH_RC=1
    REMOTE_RPT_STAGE=""
    REMOTE_LOG_STAGE=""
    REMOTE_SAVED_FILES=""
    REMOTE_RPT_CNT=0
    REMOTE_ADMIN_CNT=0
    REMOTE_GGSERR_CNT=0
    REMOTE_SOURCE_DESC=""

    resolve_deployment_paths

    # Determine default host (prefer session/config OGG_REMOTE_HOST -> Service Manager host -> ogg-host.example.com)
    _DEF_RHOST="${OGG_REMOTE_HOST}"
    [ -z "${_DEF_RHOST}" ] && _DEF_RHOST="${DEP_SM_HOST}"
    [ -z "${_DEF_RHOST}" ] && _DEF_RHOST="ogg-host.example.com"
    _DEF_RUSER="${OGG_REMOTE_USER:-ogguser}"

    # Determine default remote paths from Service Manager Deployment Detail
    _DEF_RRPT="${DEP_RPT_DIR}"
    _DEF_RLOG="${DEP_LOG_DIR}"
    if [ -z "${_DEF_RRPT}" ]; then
        _DEF_RRPT="/u01/app/ogg/deployments/${DEPLOYMENT}/var/lib/report"
    fi
    if [ -z "${_DEF_RLOG}" ]; then
        _DEF_RLOG="/u01/app/ogg/deployments/${DEPLOYMENT}/var/log"
    fi

    if [ "${_FR_MODE}" = "ALWAYS" ]; then
        echo ""
        echo ">>> Remote OGG Server Log Access [Deployment: ${DEPLOYMENT}]:"
        if [ -n "${DEP_VAR_HOME}" ]; then
            echo "    Auto-discovered from Service Manager (${DEP_PATH_SRC}):"
            echo "      GoldenGate Var Home : ${DEP_VAR_HOME}"
            echo "      Rolled Reports Path : ${_DEF_RRPT}"
            echo "      Logs / ggserr Path  : ${_DEF_RLOG}"
        else
            echo "    [INFO] Could not auto-read GoldenGate Var Home from Service Manager Detail."
        fi
        echo ""
        printf "  Fetch rolled reports & logs from remote OGG server? [y/n, Default: y]: "
        read RAW_DO_REM < /dev/tty
        _DO_REM=`echo "${RAW_DO_REM}" | tr -d '\015 \t '`
        case "${_DO_REM}" in
            [nN]) return 1 ;;
        esac

        printf "  Remote OGG Server [Default: %s]: " "${_DEF_RHOST}"
        read RAW_RH < /dev/tty
        _IN_RH=`echo "${RAW_RH}" | tr -d '\015 \t '`
        [ -n "${_IN_RH}" ] && OGG_REMOTE_HOST="${_IN_RH}" || OGG_REMOTE_HOST="${_DEF_RHOST}"

        printf "  Remote Username   [Default: %s]: " "${_DEF_RUSER}"
        read RAW_RU < /dev/tty
        _IN_RU=`echo "${RAW_RU}" | tr -d '\015 \t '`
        [ -n "${_IN_RU}" ] && OGG_REMOTE_USER="${_IN_RU}" || OGG_REMOTE_USER="${_DEF_RUSER}"

        if [ -n "${OGG_REMOTE_PASS}" ]; then
            printf "  Password for %s@%s [Press Enter to keep cached password]: " "${OGG_REMOTE_USER}" "${OGG_REMOTE_HOST}"
        else
            printf "  Password for %s@%s [Press Enter to try SSH key]: " "${OGG_REMOTE_USER}" "${OGG_REMOTE_HOST}"
        fi
        stty -echo < /dev/tty 2>/dev/null
        IFS='' read -r RAW_RP < /dev/tty
        stty echo < /dev/tty 2>/dev/null
        echo ""
        _IN_RP=`printf '%s' "${RAW_RP}" | tr -d '\015'`
        [ -n "${_IN_RP}" ] && OGG_REMOTE_PASS="${_IN_RP}"

        printf "  Remote Report Dir [Default: %s]: " "${_DEF_RRPT}"
        read RAW_RRPT < /dev/tty
        _IN_RRPT=`echo "${RAW_RRPT}" | tr -d '\015 \t '`
        [ -n "${_IN_RRPT}" ] && DEP_RPT_DIR="${_IN_RRPT}" || DEP_RPT_DIR="${_DEF_RRPT}"

        printf "  Remote Log Dir    [Default: %s]: " "${_DEF_RLOG}"
        read RAW_RLOG < /dev/tty
        _IN_RLOG=`echo "${RAW_RLOG}" | tr -d '\015 \t '`
        [ -n "${_IN_RLOG}" ] && DEP_LOG_DIR="${_IN_RLOG}" || DEP_LOG_DIR="${_DEF_RLOG}"
    else
        # AUTO mode (used by Options 11 & 12): reuse cached credentials silently if available, else prompt once
        _NEED_REM_PROMPT=0
        if [ -z "${OGG_REMOTE_HOST}" ] || [ -z "${OGG_REMOTE_USER}" ]; then
            _NEED_REM_PROMPT=1
        elif [ -z "${OGG_REMOTE_PASS}" ] && [ "${_SSH_KEY_OK}" != "1" ]; then
            _NEED_REM_PROMPT=1
        fi
        if [ "${_NEED_REM_PROMPT}" -eq 1 ]; then
            echo ""
            printf ">>> Pull rolled reports & logs from remote OGG server %s@%s (%s)? [y/n, Default: y]: " \
                "${_DEF_RUSER}" "${_DEF_RHOST}" "${_DEF_RLOG}"
            read RAW_DO_REM < /dev/tty
            _DO_REM=`echo "${RAW_DO_REM}" | tr -d '\015 \t '`
            case "${_DO_REM}" in
                [nN]) return 1 ;;
            esac
            OGG_REMOTE_HOST="${_DEF_RHOST}"
            OGG_REMOTE_USER="${_DEF_RUSER}"
            DEP_RPT_DIR="${_DEF_RRPT}"
            DEP_LOG_DIR="${_DEF_RLOG}"

            printf "    Remote OGG Server [Default: %s]: " "${OGG_REMOTE_HOST}"
            read RAW_RH < /dev/tty
            _IN_RH=`echo "${RAW_RH}" | tr -d '\015 \t '`
            [ -n "${_IN_RH}" ] && OGG_REMOTE_HOST="${_IN_RH}"

            printf "    Remote Username   [Default: %s]: " "${OGG_REMOTE_USER}"
            read RAW_RU < /dev/tty
            _IN_RU=`echo "${RAW_RU}" | tr -d '\015 \t '`
            [ -n "${_IN_RU}" ] && OGG_REMOTE_USER="${_IN_RU}"

            if [ -z "${OGG_REMOTE_PASS}" ]; then
                printf "    Password for %s@%s [Press Enter to try SSH key]: " "${OGG_REMOTE_USER}" "${OGG_REMOTE_HOST}"
                stty -echo < /dev/tty 2>/dev/null
                IFS='' read -r RAW_RP < /dev/tty
                stty echo < /dev/tty 2>/dev/null
                echo ""
                _IN_RP=`printf '%s' "${RAW_RP}" | tr -d '\015'`
                [ -n "${_IN_RP}" ] && OGG_REMOTE_PASS="${_IN_RP}"
            fi
        else
            [ -z "${DEP_RPT_DIR}" ] && DEP_RPT_DIR="${_DEF_RRPT}"
            [ -z "${DEP_LOG_DIR}" ] && DEP_LOG_DIR="${_DEF_RLOG}"
        fi
    fi

    mkdir -p "${_FR_STAGE}"
    _PASS_TMP="${_FR_STAGE}/.ssh_pass_$$.tmp"
    rm -f "${_PASS_TMP}"
    if [ -n "${OGG_REMOTE_PASS}" ]; then
        touch "${_PASS_TMP}"
        chmod 600 "${_PASS_TMP}"
        printf '%s\n' "${OGG_REMOTE_PASS}" > "${_PASS_TMP}"
    fi

    echo ">>> Fetching rolled reports & logs from ${OGG_REMOTE_USER}@${OGG_REMOTE_HOST} (${DEP_RPT_DIR} & ${DEP_LOG_DIR})..."
    _SSH_OUT=`/usr/bin/perl "${WORKDIR}/ogg_ssh_fetch.pl" \
        "${OGG_REMOTE_HOST}" "${OGG_REMOTE_USER}" "${_PASS_TMP}" \
        "${DEP_RPT_DIR}" "${DEP_LOG_DIR}" "${_FR_REPS}" "${_FR_STAGE}" 2>/dev/null`
    _SSH_RC=$?
    rm -f "${_PASS_TMP}"

    _SSH_TAG=`echo "${_SSH_OUT}" | awk -F'|' '{print $1}'`
    if [ ${_SSH_RC} -eq 0 ] && [ "${_SSH_TAG}" = "SSH_FETCH_OK" ]; then
        REMOTE_RPT_CNT=`echo "${_SSH_OUT}"    | awk -F'|' '{print $2+0}'`
        REMOTE_ADMIN_CNT=`echo "${_SSH_OUT}"  | awk -F'|' '{print $3+0}'`
        REMOTE_GGSERR_CNT=`echo "${_SSH_OUT}" | awk -F'|' '{print $4+0}'`
        REMOTE_RPT_STAGE=`echo "${_SSH_OUT}"  | awk -F'|' '{print $5}'`
        REMOTE_LOG_STAGE=`echo "${_SSH_OUT}"  | awk -F'|' '{print $6}'`
        REMOTE_SAVED_FILES=`echo "${_SSH_OUT}" | awk -F'|' '{print $7}'`
        REMOTE_SOURCE_DESC="${OGG_REMOTE_USER}@${OGG_REMOTE_HOST} (${DEP_RPT_DIR} & ${DEP_LOG_DIR})"
        REMOTE_FETCH_RC=0
        [ -z "${OGG_REMOTE_PASS}" ] && _SSH_KEY_OK=1
        echo "    [OK] Retrieved from ${OGG_REMOTE_HOST}: Reports=${REMOTE_RPT_CNT} | adminsrvr*.log=${REMOTE_ADMIN_CNT} | ggserr.log=${REMOTE_GGSERR_CNT}"
        return 0
    else
        _SSH_ERR=`echo "${_SSH_OUT}" | awk -F'|' '{print $2}'`
        echo "    [WARN] ${_SSH_ERR:-Remote SSH log fetch did not succeed. Continuing with REST / local logs.}"
        return 1
    fi
}


# Reusable Interactive Prod vs Current DB Memory Parameters Comparison
# Usage: run_db_memory_comparison "<DEFAULT_TIER_OR_EMPTY>" "<EXISTING_OUT_DIR_OR_EMPTY>"
function run_db_memory_comparison {
    _DEF_TIER="$1"
    _CMP_DIR="$2"
    [ -z "${_CMP_DIR}" ] && _CMP_DIR="${WORKDIR}/prod_cmp_`date +%H%M%S`"
    mkdir -p "${_CMP_DIR}"

    ensure_prod_config_files

    echo ""
    echo ">>> Select Production Pipeline DB Tier to Compare Against (${PROD_DB_MEM_FILE}):"
    echo "    1] PROD_SOURCE   (Production Source DB)"
    echo "    2] PROD_STAGING  (Production Staging DB - e.g., *ST Replicats)"
    echo "    3] PROD_TARGET   (Production Target DB  - e.g., *TR Replicats)"
    if [ "${_DEF_TIER}" = "PROD_STAGING" ]; then
        printf "  Selection [1-3, Default: 2 (PROD_STAGING)]: "
    elif [ "${_DEF_TIER}" = "PROD_TARGET" ]; then
        printf "  Selection [1-3, Default: 3 (PROD_TARGET)]: "
    else
        printf "  Selection [1-3, Default: 2 (PROD_STAGING)]: "
    fi
    read RAW_TIER < /dev/tty
    _IN_TIER=`echo "${RAW_TIER}" | tr -d '\015 \t '`
    if [ -z "${_IN_TIER}" ]; then
        _CMP_TIER="${_DEF_TIER:-PROD_STAGING}"
    elif [ "${_IN_TIER}" = "1" ]; then
        _CMP_TIER="PROD_SOURCE"
    elif [ "${_IN_TIER}" = "3" ]; then
        _CMP_TIER="PROD_TARGET"
    else
        _CMP_TIER="PROD_STAGING"
    fi

    if [ -z "${LAG_CONN_STR}" ]; then
        init_target_db_conn "Current NON-PROD DB (Prod values are read locally from ${PROD_DB_MEM_FILE})"
        if [ $? -ne 0 ]; then
            return 1
        fi
    fi

    _MEM_SQL="${_CMP_DIR}/_db_mem_cmp.sql"
    _MEM_ERR="${_CMP_DIR}/_db_mem_cmp.log"
    cat << EOF_MEMCMP_SQL > "${_MEM_SQL}"
WHENEVER OSERROR EXIT FAILURE
WHENEVER SQLERROR EXIT SQL.SQLCODE
SET ECHO OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 4000
SET TRIMSPOOL ON TAB OFF TERMOUT OFF COLSEP '|' NUMWIDTH 20
SET DEFINE OFF SQLBLANKLINES ON
CONNECT ${LAG_CONN_STR}
WHENEVER SQLERROR CONTINUE

SPOOL ${_CMP_DIR}/27_cur_db_mem_raw.psv
SELECT name || '|' || NVL(value, '0') || '|' || NVL(display_value, NVL(value, '0'))
FROM v\$parameter
WHERE LOWER(name) IN (
    'sga_max_size','sga_target','streams_pool_size','db_cache_size',
    'shared_pool_size','large_pool_size','pga_aggregate_target',
    'pga_aggregate_limit','memory_target','memory_max_target',
    'processes','open_cursors','undo_retention'
)
ORDER BY name;
SPOOL OFF

SPOOL ${_CMP_DIR}/03_sga_components.psv
SELECT component || '|' ||
       ROUND(current_size / 1024 / 1024 / 1024, 2) || '|' ||
       ROUND(min_size / 1024 / 1024 / 1024, 2) || '|' ||
       ROUND(max_size / 1024 / 1024 / 1024, 2)
FROM v\$sga_dynamic_components
WHERE current_size > 0 OR LOWER(component) = 'streams pool'
ORDER BY current_size DESC;
SPOOL OFF

EXIT
EOF_MEMCMP_SQL
    chmod 600 "${_MEM_SQL}"
    "${SQLPLUS_BIN}" -s /nolog @"${_MEM_SQL}" > "${_MEM_ERR}" 2>&1
    _MRC=$?
    rm -f "${_MEM_SQL}"

    if [ ${_MRC} -ne 0 ]; then
        print_alert "Failed to connect to current DB for memory parameter comparison."
        cat "${_MEM_ERR}"
        return 1
    fi

    for _PFM in "${_CMP_DIR}/27_cur_db_mem_raw.psv" "${_CMP_DIR}/03_sga_components.psv"; do
        if [ -f "${_PFM}" ]; then
            awk 'NF > 0 && /\|/ && !/^(ORA-|SP2-)/' "${_PFM}" > "${_PFM}.clean"
            mv "${_PFM}.clean" "${_PFM}"
        fi
    done

    if [ -x "/usr/bin/perl" ]; then
        _CMP_RES=`/usr/bin/perl "${WORKDIR}/compare_db_memory.pl" \
            "${PROD_DB_MEM_FILE}" "${_CMP_TIER}" \
            "${_CMP_DIR}/27_cur_db_mem_raw.psv" \
            "${_CMP_DIR}/03_sga_components.psv" \
            "${_CMP_DIR}/27_prod_db_mem_cmp.psv" 2>&1`
        display_db_memory_comparison "${_CMP_DIR}/27_prod_db_mem_cmp.psv" "${_CMP_TIER}"
    fi
    return 0
}

function display_db_memory_comparison {
    _CMP_PSV="$1"
    _CMP_T="$2"
    [ -s "${_CMP_PSV}" ] || return 0
    echo ""
    echo ">>> PROD [${_CMP_T}] vs. CURRENT DB MEMORY PARAMETERS COMPARISON:"
    if grep "^CONFIG_EMPTY|" "${_CMP_PSV}" >/dev/null 2>&1; then
        print_warn "No Prod DB memory values found under [${_CMP_T}] in: ${PROD_DB_MEM_FILE}"
        printf '    %sPlease update %s with actual values from your Prod pipeline (PROD_SOURCE, PROD_STAGING, PROD_TARGET).%s\n' "${C_RED}" "${PROD_DB_MEM_FILE}" "${C_RST}"
        return 0
    fi
    awk -F'|' -v red="${C_RED}" -v grn="${C_GRN}" -v rst="${C_RST}" '
        BEGIN {
            printf "    %-22s %-18s %-18s %-12s %-14s %s\n", "PARAMETER", "PROD_VALUE", "CURRENT_CFG", "DYN_SGA", "STATUS", "DETAILS"
            printf "    %-22s %-18s %-18s %-12s %-14s %s\n", "----------------------", "------------------", "------------------", "------------", "--------------", "------------------------------"
        }
        {
            if ($5 == "ALERT_LOWER" || $5 == "WARN_DIFF") {
                printf "%s    %-22s %-18s %-18s %-12s %-14s %s%s\n", red, $1, substr($2,1,18), substr($3,1,18), substr($4,1,12), $5, $6, rst
            } else if ($5 == "OK_MATCH" || $5 == "OK_HIGHER") {
                printf "    %-22s %-18s %-18s %-12s %s%-14s%s %s\n", $1, substr($2,1,18), substr($3,1,18), substr($4,1,12), grn, $5, rst, $6
            } else {
                printf "    %-22s %-18s %-18s %-12s %-14s %s\n", $1, substr($2,1,18), substr($3,1,18), substr($4,1,12), $5, $6
            }
        }
    ' "${_CMP_PSV}"
}

function display_rep_param_comparison {
    _RCMP_PSV="$1"
    _RCMP_NAME="$2"
    [ -s "${_RCMP_PSV}" ] || return 0
    echo ""
    echo ">>> PROD vs. CURRENT REPLICAT PARAMETER COMPARISON (${_RCMP_NAME} | Source: ${PROD_REP_PRM_FILE}):"
    if grep "|WARN_UNCONFIGURED|" "${_RCMP_PSV}" >/dev/null 2>&1; then
        _RMSG=`awk -F'|' 'NR==1 {print $6}' "${_RCMP_PSV}"`
        print_warn "${_RMSG}"
        return 0
    fi
    if [ -x "/usr/bin/perl" ]; then
        /usr/bin/perl -e '
            use strict;
            use warnings;
            my ($file, $ylw, $grn, $cyn, $rst) = @ARGV;

            sub wrap_text {
                my ($txt, $w) = @_;
                $txt = "" unless defined $txt;
                $txt =~ s/\s+/ /g;
                $txt =~ s/^\s+|\s+$//g;
                return ("") if $txt eq "";
                my @out;
                while (length($txt) > $w) {
                    my $cut = rindex($txt, ", ", $w - 1);
                    if ($cut > int($w * 0.35)) {
                        push @out, substr($txt, 0, $cut + 1);
                        $txt = substr($txt, $cut + 2);
                    } else {
                        my $sp = rindex($txt, " ", $w);
                        if ($sp > int($w * 0.35)) {
                            push @out, substr($txt, 0, $sp);
                            $txt = substr($txt, $sp + 1);
                        } else {
                            push @out, substr($txt, 0, $w);
                            $txt = substr($txt, $w);
                        }
                    }
                    $txt =~ s/^\s+//;
                }
                push @out, $txt if $txt ne "";
                return @out;
            }

            open(my $fh, "<", $file) or exit 0;
            my (@std_rows, @kc_rows);
            while (my $line = <$fh>) {
                $line =~ s/\r?\n$//;
                next if $line =~ /^\s*$/;
                my @c = split(/\|/, $line, -1);
                next if scalar(@c) < 6;
                if (uc($c[0]) eq "MAP_KEYCOLS") {
                    push @kc_rows, \@c;
                } else {
                    push @std_rows, \@c;
                }
            }
            close($fh);

            # 1. Standard Replicat Parameters Table (Clean multi-line column wrapping)
            if (@std_rows) {
                my ($w1, $w2, $w3, $w4, $w5, $w6) = (16, 26, 20, 20, 14, 34);
                printf "    %-${w1}s %-${w2}s %-${w3}s %-${w4}s %-${w5}s %s\n",
                    "CATEGORY", "PARAM / TABLE", "PROD_VALUE", "CURRENT_VALUE", "STATUS", "DETAILS";
                printf "    %s %s %s %s %s %s\n",
                    "-" x $w1, "-" x $w2, "-" x $w3, "-" x $w4, "-" x $w5, "-" x $w6;

                for my $r (@std_rows) {
                    my @l1 = wrap_text($r->[0], $w1);
                    my @l2 = wrap_text($r->[1], $w2);
                    my @l3 = wrap_text($r->[2], $w3);
                    my @l4 = wrap_text($r->[3], $w4);
                    my @l5 = wrap_text($r->[4], $w5);
                    my @l6 = wrap_text($r->[5], $w6);

                    my $max_l = 1;
                    for my $arr (\@l1, \@l2, \@l3, \@l4, \@l5, \@l6) {
                        $max_l = scalar(@$arr) if scalar(@$arr) > $max_l;
                    }
                    my $st = uc($r->[4]);
                    my $is_prob = ($st eq "ALERT_MISMATCH" || $st eq "WARN_DIFF") ? 1 : 0;

                    for my $i (0 .. $max_l - 1) {
                        my $v1 = defined($l1[$i]) ? $l1[$i] : "";
                        my $v2 = defined($l2[$i]) ? $l2[$i] : "";
                        my $v3 = defined($l3[$i]) ? $l3[$i] : "";
                        my $v4 = defined($l4[$i]) ? $l4[$i] : "";
                        my $v5 = defined($l5[$i]) ? $l5[$i] : "";
                        my $v6 = defined($l6[$i]) ? $l6[$i] : "";
                        if ($is_prob) {
                            my $pfx = ($i == 0) ? "  ! " : "    ";
                            printf "%s%s%-${w1}s %-${w2}s %-${w3}s %-${w4}s %-${w5}s %s%s\n",
                                $ylw, $pfx, $v1, $v2, $v3, $v4, $v5, $v6, $rst;
                        } elsif ($st eq "OK_MATCH" && $i == 0) {
                            printf "    %-${w1}s %-${w2}s %-${w3}s %-${w4}s %s%-${w5}s%s %s\n",
                                $v1, $v2, $v3, $v4, $grn, $v5, $rst, $v6;
                        } else {
                            printf "    %-${w1}s %-${w2}s %-${w3}s %-${w4}s %-${w5}s %s\n",
                                $v1, $v2, $v3, $v4, $v5, $v6;
                        }
                    }
                }
            }

            # 2. Dedicated MAP_KEYCOLS Section (Zero truncation & zero column breakage!)
            if (@kc_rows) {
                print "\n";
                printf "%s>>> [MAP_KEYCOLS COMPARISON] (%d table(s) -- Full KEYCOLS wrapped cleanly):%s\n",
                    $cyn, scalar(@kc_rows), $rst;
                my ($wt, $ws, $wd) = (36, 15, 52);
                printf "    %-${wt}s %-${ws}s %s\n", "TABLE (MAP_KEYCOLS)", "STATUS", "DETAILS";
                printf "    %s %s %s\n", "-" x $wt, "-" x $ws, "-" x $wd;

                my $idx = 0;
                for my $r (@kc_rows) {
                    $idx++;
                    my ($tbl, $pv, $cv, $st, $det) = ($r->[1], $r->[2], $r->[3], uc($r->[4]), $r->[5]);
                    my $is_prob = ($st eq "ALERT_MISMATCH" || $st eq "WARN_DIFF") ? 1 : 0;

                    my @lt = wrap_text($tbl, $wt);
                    my @ld = wrap_text($det, $wd);
                    my $ml = (scalar(@lt) > scalar(@ld)) ? scalar(@lt) : scalar(@ld);

                    for my $i (0 .. $ml - 1) {
                        my $vt = defined($lt[$i]) ? $lt[$i] : "";
                        my $vs = ($i == 0) ? $st : "";
                        my $vd = defined($ld[$i]) ? $ld[$i] : "";
                        if ($is_prob) {
                            my $pfx = ($i == 0) ? "  ! " : "    ";
                            printf "%s%s%-${wt}s %-${ws}s %s%s\n", $ylw, $pfx, $vt, $vs, $vd, $rst;
                        } elsif ($st eq "OK_MATCH" && $i == 0) {
                            printf "    %-${wt}s %s%-${ws}s%s %s\n", $vt, $grn, $vs, $rst, $vd;
                        } else {
                            printf "    %-${wt}s %-${ws}s %s\n", $vt, $vs, $vd;
                        }
                    }

                    my @pl = wrap_text($pv, 82);
                    my @cl = wrap_text($cv, 82);
                    for my $i (0 .. $#pl) {
                        my $lbl = ($i == 0) ? "      Prod KEYCOLS    : " : "                        ";
                        if ($is_prob) { printf "%s%s%s%s\n", $ylw, $lbl, $pl[$i], $rst; }
                        else          { printf "%s%s\n", $lbl, $pl[$i]; }
                    }
                    for my $i (0 .. $#cl) {
                        my $lbl = ($i == 0) ? "      Current KEYCOLS : " : "                        ";
                        if ($is_prob) { printf "%s%s%s%s\n", $ylw, $lbl, $cl[$i], $rst; }
                        else          { printf "%s%s\n", $lbl, $cl[$i]; }
                    }
                    if ($idx < scalar(@kc_rows)) {
                        printf "    %s\n", "-" x 105;
                    }
                }
            }
        ' "${_RCMP_PSV}" "${C_YLW}" "${C_GRN}" "${C_CYN}" "${C_RST}"
    else
        awk -F'|' -v ylw="${C_YLW}" -v grn="${C_GRN}" -v rst="${C_RST}" '
            BEGIN {
                printf "    %-16s %-26s %-22s %-22s %-14s %s\n", "CATEGORY", "PARAM / TABLE", "PROD_VALUE", "CURRENT_VALUE", "STATUS", "DETAILS"
                printf "    %-16s %-26s %-22s %-22s %-14s %s\n", "----------------", "--------------------------", "----------------------", "----------------------", "--------------", "---------------------------"
            }
            {
                if ($5 == "ALERT_MISMATCH" || $5 == "WARN_DIFF") {
                    printf "%s  ! %-16s %-26s %-22s %-22s %-14s %s%s\n", ylw, substr($1,1,16), substr($2,1,26), substr($3,1,22), substr($4,1,22), $5, $6, rst
                } else if ($5 == "OK_MATCH") {
                    printf "    %-16s %-26s %-22s %-22s %s%-14s%s %s\n", substr($1,1,16), substr($2,1,26), substr($3,1,22), substr($4,1,22), grn, $5, rst, $6
                } else {
                    printf "    %-16s %-26s %-22s %-22s %-14s %s\n", substr($1,1,16), substr($2,1,26), substr($3,1,22), substr($4,1,22), $5, $6
                }
            }
        ' "${_RCMP_PSV}"
    fi
}

# ------------------------------------------------------------------------------
# 4. Service Manager Connection & Deployment Selection Menu
# ------------------------------------------------------------------------------
echo "=========================================================================="
echo " ORACLE GOLDENGATE MICROSERVICES PIPELINE MANAGER (v${SCRIPT_VERSION})"
echo "=========================================================================="
if [ -n "${ALLOWED_HOST_PATTERN}" ]; then
    echo "  Host Safety Lock: ALLOWED_HOST_PATTERN=${ALLOWED_HOST_PATTERN}"
fi
echo "  Config File     : ${CFG_LOADED_FROM:-Not found} (OGG_PASS=Loaded, LAG_DB_PASS=$([ "${CFG_HAS_LAG_DB_PASS}" -eq 1 ] && echo 'Loaded' || echo 'Prompt'))"
echo "  OGG URL         : ${OGG_URL}"
echo "  OGG User        : ${OGG_USER}"
echo "=========================================================================="
echo " Fetching available deployments from ${OGG_URL}..."
echo "=========================================================================="

run_ogg_sm_cmd "${WORKDIR}/deps_raw.log"

grep -E -i "^ERROR:|Not logged in|is not available|Unable to connect|Connection refused" "${WORKDIR}/deps_raw.log" | grep -v -i "Deployment name must be specified" | grep -v -i "Unexpected value" > "${WORKDIR}/fatal_errors.log"

if [ -s "${WORKDIR}/fatal_errors.log" ]; then
    _PLEN=`printf '%s' "${OGG_PASS}" | wc -c | tr -d ' \t'`
    print_alert "STATUS: UNSUCCESSFUL - Failed to connect to OGG Service Manager (${OGG_URL})."
    print_warn "Diagnostic: User=[${OGG_USER}] | URL=[${OGG_URL}] | Password Length=${_PLEN} chars | Mode=[${OGG_OBY_PASS_MODE}]"
    print_warn "Verify OGG_URL, OGG_USER, and OGG_PASS inside ${CONFIG_FILE}."
    sed 's/password .*/password ********/g' "${WORKDIR}/deps_raw.log"
    exit 1
fi

awk -f "${WORKDIR}/parse_deps.awk" "${WORKDIR}/deps_raw.log" > "${WORKDIR}/dep_list.txt"

if [ ! -s "${WORKDIR}/dep_list.txt" ]; then
    print_warn "Could not parse deployments automatically from OGG output."
    echo "Raw Output from Service Manager:"
    cat "${WORKDIR}/deps_raw.log"
    echo ""
    if [ -n "${DEPLOYMENT}" ]; then
        printf "Enter Deployment Name Manually [Default: %s]: " "${DEPLOYMENT}"
    else
        printf "Enter Deployment Name Manually: "
    fi
    read RAW_DEP < /dev/tty
    TMP_DEP=`echo "${RAW_DEP}" | tr -d '\015 \t '`
    [ -n "${TMP_DEP}" ] && DEPLOYMENT="${TMP_DEP}"
else
    echo ">>> Available Deployments:"
    IDX=1
    while read DEP_NAME; do
        echo "  ${IDX}] ${DEP_NAME}"
        IDX=`expr $IDX + 1`
    done < "${WORKDIR}/dep_list.txt"

    echo ""
    MAX_SEL=`expr $IDX - 1`
    printf "Select Deployment [1-%s]: " "${MAX_SEL}"
    read DEP_SEL < /dev/tty
    DEP_SEL=`echo "${DEP_SEL}" | tr -d '\015 \t '`

    SELECTED_DEP=`awk -v sel="${DEP_SEL}" 'NR==sel {print $1}' "${WORKDIR}/dep_list.txt"`
    if [ -n "${SELECTED_DEP}" ]; then
        DEPLOYMENT="${SELECTED_DEP}"
    else
        echo "Invalid selection. Exiting."
        exit 1
    fi
fi

print_ok "Selected Deployment locked as: \"${DEPLOYMENT}\""
echo ""

# ------------------------------------------------------------------------------
# 5. Verify Connection to Selected Deployment
# ------------------------------------------------------------------------------
echo "Verifying deployment access..."
run_ogg_cmd "${WORKDIR}/conn_test.log" "info all"

grep -E -i "^ERROR:|Not logged in" "${WORKDIR}/conn_test.log" > /dev/null
if [ $? -eq 0 ]; then
    print_alert "STATUS: UNSUCCESSFUL - Failed to log into deployment \"${DEPLOYMENT}\"."
    cat "${WORKDIR}/conn_test.log"
    exit 1
fi
print_ok "Access Verified."
ensure_prod_config_files
detect_env_host

echo "=========================================================================="
echo " ENVIRONMENT & PRODUCTION BASELINE CONFIG FILES (Local File Comparison)"
echo "=========================================================================="
if [ "${IS_NONPROD_HOST}" -eq 1 ]; then print_ok "ENVIRONMENT DETECTED: ${ENV_TAG}"; else echo "  Environment     : ${ENV_TAG}"; fi
echo "  Prod DB Memory Cfg: ${PROD_DB_MEM_FILE}  (Read locally - NO Prod DB connection)"
echo "  Prod Replicat Cfg : ${PROD_REP_PRM_FILE}  (Read locally - NO Prod OGG connection)"
if [ "${_CREATED_DB_MEM_CFG}" -eq 1 ]; then
    print_warn "Created template [${PROD_DB_MEM_FILE}]. Update it with ACTUAL Prod values (PROD_SOURCE, PROD_STAGING, PROD_TARGET DBs)!"
fi
if [ "${_CREATED_REP_PRM_CFG}" -eq 1 ]; then
    print_warn "Created template [${PROD_REP_PRM_FILE}]. Copy-paste ALL Prod Replicat (.prm) parameters into it!"
fi
echo "  Tip: Option [12] offers Prod DB Memory & Replicat comparisons right after Excel export."
echo "=========================================================================="
echo ""

# ------------------------------------------------------------------------------
# 6. Interactive Menu Loop
# ------------------------------------------------------------------------------
while true; do
    echo "=========================================================================="
    echo " OGG PIPELINE MANAGER v${SCRIPT_VERSION} [Deployment: ${DEPLOYMENT}]"
    echo " Working Dir: ${WORKDIR}"
    echo "===================================================================================================="
    echo " [1] List Replicats   [5] Drop Process     [9]  DB Connections       [13] Investigate ABEND Logs"
    echo " [2] List Extracts    [6] Drop/Recreate    [10] Purge Tasks          [14] Generate Table Stats"
    echo " [3] Start Process    [7] Create Process   [11] Lag Calculation      [15] Switch Deployment"
    echo " [4] Stop Process     [8] Dist Paths Mgt   [12] Current LAG Stats    [16] Exit"
    echo "===================================================================================================="
    printf "Select an option [1-16]: "
    read MENU_OPT < /dev/tty
    MENU_OPT=`echo "${MENU_OPT}" | tr -d '\015 \t '`
    echo ""

    case "${MENU_OPT}" in
        1)  print_section_ts "Option 1: List Replicats" ;;
        2)  print_section_ts "Option 2: List Extracts" ;;
        3)  print_section_ts "Option 3: Start Process" ;;
        4)  print_section_ts "Option 4: Stop Process" ;;
        5)  print_section_ts "Option 5: Drop Process" ;;
        6)  print_section_ts "Option 6: Drop & Recreate Process" ;;
        7)  print_section_ts "Option 7: Create New Process" ;;
        8)  print_section_ts "Option 8: Distribution Paths Management" ;;
        9)  print_section_ts "Option 9: DB Connections / Credential Store" ;;
        10) print_section_ts "Option 10: Trail Purge Tasks Management" ;;
        11) print_section_ts "Option 11: Heartbeat Lag Calculation & AWR Analysis" ;;
        12) print_section_ts "Option 12: Current LAG, Memory & Live Diagnostics" ;;
        13) print_section_ts "Option 13: Investigate Replicat ABEND Logs" ;;
        14) print_section_ts "Option 14: Generate Table Statistics" ;;
        15) print_section_ts "Option 15: Switch Deployment" ;;
    esac

    case "${MENU_OPT}" in
        1)
            echo ">>> Discovered Replicats:"
            run_ogg_cmd "${WORKDIR}/list_rep.log" "info all"
            grep -E "^REPLICAT " "${WORKDIR}/list_rep.log" | sed "s/^/    /"
            echo ""
            ;;
        2)
            echo ">>> Discovered Extracts:"
            run_ogg_cmd "${WORKDIR}/list_ext.log" "info all"
            grep -E "^EXTRACT " "${WORKDIR}/list_ext.log" | sed "s/^/    /"
            echo ""
            ;;
        3)
            run_ogg_cmd "${WORKDIR}/list_start.log" "info all"

            echo "Select Process Kind to Start:"
            echo "  1] REPLICAT"
            echo "  2] EXTRACT"
            printf "Selection [1-2]: "
            read KIND_OPT < /dev/tty
            KIND_OPT=`echo "${KIND_OPT}" | tr -d '\015 \t '`
            [ "${KIND_OPT}" = "1" ] && P_KIND="REPLICAT" || P_KIND="EXTRACT"

            echo ""
            echo ">>> Available ${P_KIND}s in Deployment:"
            grep -E "^${P_KIND} " "${WORKDIR}/list_start.log" | sed "s/^/    /"
            echo ""

            printf "Enter Process Name [* for all]: "
            read P_NAME < /dev/tty
            P_NAME=`echo "${P_NAME}" | tr -d '\015 \t '`
            
            echo "Starting ${P_KIND} ${P_NAME}..."
            run_ogg_cmd STDOUT "start ${P_KIND} ${P_NAME}" "info ${P_KIND} ${P_NAME}"
            echo ""
            ;;
        4)
            run_ogg_cmd "${WORKDIR}/list_stop.log" "info all"

            echo "Select Process Kind to Stop:"
            echo "  1] REPLICAT"
            echo "  2] EXTRACT"
            printf "Selection [1-2]: "
            read KIND_OPT < /dev/tty
            KIND_OPT=`echo "${KIND_OPT}" | tr -d '\015 \t '`
            [ "${KIND_OPT}" = "1" ] && P_KIND="REPLICAT" || P_KIND="EXTRACT"

            echo ""
            echo ">>> Available ${P_KIND}s in Deployment:"
            grep -E "^${P_KIND} " "${WORKDIR}/list_stop.log" | sed "s/^/    /"
            echo ""

            printf "Enter Process Name [* for all]: "
            read P_NAME < /dev/tty
            P_NAME=`echo "${P_NAME}" | tr -d '\015 \t '`
            
            echo "Stopping ${P_KIND} ${P_NAME}..."
            run_ogg_cmd STDOUT "stop ${P_KIND} ${P_NAME}" "info ${P_KIND} ${P_NAME}"
            echo ""
            ;;
        5)
            # ==================================================================
            # DROP PROCESS ONLY
            # ==================================================================
            echo ">>> Fetching deployment process list..."
            run_ogg_cmd "${WORKDIR}/all_procs_backup.log" "info all"

            echo "Select Process Kind to Drop:"
            echo "  1] REPLICAT"
            echo "  2] EXTRACT"
            printf "Selection [1-2]: "
            read KIND_OPT < /dev/tty
            KIND_OPT=`echo "${KIND_OPT}" | tr -d '\015 \t '`
            if [ "${KIND_OPT}" = "1" ]; then
                P_KIND="REPLICAT"
            elif [ "${KIND_OPT}" = "2" ]; then
                P_KIND="EXTRACT"
            else
                echo "Invalid selection. Returning to menu."
                continue
            fi

            echo ""
            echo ">>> Available ${P_KIND}s in Deployment:"
            grep -E "^${P_KIND} " "${WORKDIR}/all_procs_backup.log" | sed "s/^/    /"
            echo ""

            if [ "${P_KIND}" = "REPLICAT" ]; then
                printf "Enter Name [e.g. R01], Wildcard [e.g. R*], Comma-Separated [e.g. R01,R02], or ALL: "
            else
                printf "Enter Name [e.g. E01], Wildcard [e.g. E*], Comma-Separated [e.g. E01,E02], or ALL: "
            fi
            read RAW_TGT < /dev/tty
            
            echo "${RAW_TGT}" | tr -d '\015\t ' | tr ',' '\n' > "${WORKDIR}/_tgt_patterns.tmp"
            cat /dev/null > "${WORKDIR}/target_list.txt"

            while read _PAT; do
                [ -z "${_PAT}" ] && continue
                _MATCH_COUNT=0
                
                if [ "${_PAT}" = "ALL" ] || [ "${_PAT}" = "all" ] || [ "${_PAT}" = "*" ]; then
                    while read _PROC_KIND _PROC_STATUS _PROC_NAME _REST; do
                        if [ "${_PROC_KIND}" = "${P_KIND}" ]; then
                            echo "${_PROC_NAME}" >> "${WORKDIR}/target_list.txt"
                            _MATCH_COUNT=1
                        fi
                    done < "${WORKDIR}/all_procs_backup.log"
                else
                    while read _PROC_KIND _PROC_STATUS _PROC_NAME _REST; do
                        if [ "${_PROC_KIND}" = "${P_KIND}" ]; then
                            case "${_PROC_NAME}" in
                                ${_PAT}) 
                                    echo "${_PROC_NAME}" >> "${WORKDIR}/target_list.txt" 
                                    _MATCH_COUNT=1
                                    ;;
                            esac
                        fi
                    done < "${WORKDIR}/all_procs_backup.log"

                    case "${_PAT}" in
                        *\**) ;; 
                        *)
                            if [ ${_MATCH_COUNT} -eq 0 ]; then
                                echo "WARNING: Process [${_PAT}] not found in current deployment."
                                printf "Do you want to process it for Drop/Cleanup anyway? [y/n]: "
                                read RAW_REC_MISSING < /dev/tty
                                CONFIRM_REC_MISSING=`echo "${RAW_REC_MISSING}" | tr -d '\015 \t '`
                                case "${CONFIRM_REC_MISSING}" in
                                    [yY]) echo "${_PAT}" >> "${WORKDIR}/target_list.txt" ;;
                                esac
                            fi
                            ;;
                    esac
                fi
            done < "${WORKDIR}/_tgt_patterns.tmp"

            awk '!seen[$0]++' "${WORKDIR}/target_list.txt" > "${WORKDIR}/_tmp_list.txt"
            cat "${WORKDIR}/_tmp_list.txt" > "${WORKDIR}/target_list.txt"

            if [ ! -s "${WORKDIR}/target_list.txt" ]; then
                echo "WARNING: No ${P_KIND} processes selected/found."
                echo ""
                continue
            fi

            while read P_NAME; do
                echo "--------------------------------------------------------------------------"
                
                grep "^${P_KIND} " "${WORKDIR}/all_procs_backup.log" | grep " ${P_NAME} " > /dev/null
                _PROC_EXISTS_RC=$?

                PRM_FILE="${PRM_BACKUP_DIR}/${P_NAME}.prm"
                if [ ! -s "${PRM_FILE}" ]; then
                    echo "--> Saving parameter file backup to ${PRM_FILE} before Drop..."
                    run_ogg_cmd "${WORKDIR}/${P_NAME}_prm.raw" "view params ${P_NAME}"
                    awk -f "${WORKDIR}/extract_prm.awk" "${WORKDIR}/${P_NAME}_prm.raw" > "${PRM_FILE}"
                fi
                
                awk -f "${WORKDIR}/get_alias.awk" "${PRM_FILE}" > "${WORKDIR}/_alias.tmp"
                read CRED_ALIAS < "${WORKDIR}/_alias.tmp"

                awk -f "${WORKDIR}/get_domain.awk" "${PRM_FILE}" > "${WORKDIR}/_domain.tmp"
                read CRED_DOMAIN < "${WORKDIR}/_domain.tmp"
                [ -z "${CRED_DOMAIN}" ] && CRED_DOMAIN="OracleGoldenGate"

                if [ -z "${CRED_ALIAS}" ]; then
                    printf "WARNING: Could not automatically read DB alias from .prm file for %s. Enter DB Alias manually: " "${P_NAME}"
                    read RAW_ALIAS < /dev/tty
                    CRED_ALIAS=`echo "${RAW_ALIAS}" | tr -d '\015 \t '`
                fi

                echo ""
                echo ">>> PREVIEW: Planned Execution for DROP of ${P_KIND} ${P_NAME}"
                if [ ${_PROC_EXISTS_RC} -eq 0 ]; then
                    echo "    Command 1 : stop ${P_KIND} ${P_NAME}"
                    echo "    Command 2 : unregister ${P_KIND} ${P_NAME} database"
                    echo "    Command 3 : delete ${P_KIND} ${P_NAME}"
                else
                    echo "    [Process is missing from deployment. Executing cleanup.]"
                    echo "    Command 1 : unregister ${P_KIND} ${P_NAME} database"
                    echo "    Command 2 : delete ${P_KIND} ${P_NAME}"
                fi
                echo ""

                verify_before_drop "${P_KIND}" "${P_NAME}" ""
                if [ $? -eq 0 ]; then
                    echo ">>> Executing Drop for ${P_NAME}..."
                    if [ ${_PROC_EXISTS_RC} -eq 0 ]; then
                        run_ogg_cmd STDOUT \
                            "dblogin useridalias ${CRED_ALIAS} domain ${CRED_DOMAIN}" \
                            "stop ${P_KIND} ${P_NAME}" \
                            "unregister ${P_KIND} ${P_NAME} database" \
                            "delete ${P_KIND} ${P_NAME}"
                    else
                        run_ogg_cmd STDOUT \
                            "dblogin useridalias ${CRED_ALIAS} domain ${CRED_DOMAIN}" \
                            "unregister ${P_KIND} ${P_NAME} database" \
                            "delete ${P_KIND} ${P_NAME}"
                    fi
                else
                    echo "Skipped ${P_NAME}."
                fi
            done < "${WORKDIR}/target_list.txt"
            echo "--------------------------------------------------------------------------"
            echo "Batch Drop Phase Complete."
            echo ""
            
            echo ">>> Current Processes Status:"
            run_ogg_cmd "${WORKDIR}/list_final.log" "info all"
            grep -E "^REPLICAT |^EXTRACT " "${WORKDIR}/list_final.log" | sed "s/^/    /"
            echo ""
            ;;
        6)
            # ==================================================================
            # DROP AND RECREATE PROCESS
            # ==================================================================
            echo ">>> Fetching deployment process list..."
            run_ogg_cmd "${WORKDIR}/all_procs_backup.log" "info all"

            printf "Backup ALL Replicat and Extract parameter files first? [y/n]: "
            read RAW_ALL_BKP < /dev/tty
            CONFIRM_ALL_BKP=`echo "${RAW_ALL_BKP}" | tr -d '\015 \t '`
            
            case "${CONFIRM_ALL_BKP}" in
                [yY])
                    echo ">>> Backing up ALL parameter files..."
                    grep -E "^REPLICAT |^EXTRACT " "${WORKDIR}/all_procs_backup.log" > "${WORKDIR}/all_names_raw.txt"
                    
                    BKP_COUNT=0
                    while read _KIND _STATUS _BKP_NAME _REST; do
                        run_ogg_cmd "${WORKDIR}/${_BKP_NAME}_prm.raw" "view params ${_BKP_NAME}"
                        awk -f "${WORKDIR}/extract_prm.awk" "${WORKDIR}/${_BKP_NAME}_prm.raw" > "${PRM_BACKUP_DIR}/${_BKP_NAME}.prm"
                        if [ -s "${PRM_BACKUP_DIR}/${_BKP_NAME}.prm" ]; then
                            BKP_COUNT=`expr $BKP_COUNT + 1`
                        fi
                    done < "${WORKDIR}/all_names_raw.txt"
                    
                    echo "  [OK] Successfully backed up ${BKP_COUNT} parameter files to ${PRM_BACKUP_DIR}"
                    echo ""
                    ;;
                *)
                    echo "Skipped global backup. [Selected targets will be backed up on-the-fly]."
                    echo ""
                    ;;
            esac

            echo "Select Process Kind to Drop/Recreate:"
            echo "  1] REPLICAT"
            echo "  2] EXTRACT"
            printf "Selection [1-2]: "
            read KIND_OPT < /dev/tty
            KIND_OPT=`echo "${KIND_OPT}" | tr -d '\015 \t '`
            if [ "${KIND_OPT}" = "1" ]; then
                P_KIND="REPLICAT"
            elif [ "${KIND_OPT}" = "2" ]; then
                P_KIND="EXTRACT"
            else
                echo "Invalid selection. Returning to menu."
                continue
            fi

            echo ""
            echo ">>> Available ${P_KIND}s in Deployment:"
            grep -E "^${P_KIND} " "${WORKDIR}/all_procs_backup.log" | sed "s/^/    /"
            echo ""

            if [ "${P_KIND}" = "REPLICAT" ]; then
                printf "Enter Name [e.g. R01], Wildcard [e.g. R*], Comma-Separated [e.g. R01,R02], or ALL: "
            else
                printf "Enter Name [e.g. E01], Wildcard [e.g. E*], Comma-Separated [e.g. E01,E02], or ALL: "
            fi
            read RAW_TGT < /dev/tty
            
            echo "${RAW_TGT}" | tr -d '\015\t ' | tr ',' '\n' > "${WORKDIR}/_tgt_patterns.tmp"
            cat /dev/null > "${WORKDIR}/target_list.txt"

            while read _PAT; do
                [ -z "${_PAT}" ] && continue
                _MATCH_COUNT=0
                
                if [ "${_PAT}" = "ALL" ] || [ "${_PAT}" = "all" ] || [ "${_PAT}" = "*" ]; then
                    while read _PROC_KIND _PROC_STATUS _PROC_NAME _REST; do
                        if [ "${_PROC_KIND}" = "${P_KIND}" ]; then
                            echo "${_PROC_NAME}" >> "${WORKDIR}/target_list.txt"
                            _MATCH_COUNT=1
                        fi
                    done < "${WORKDIR}/all_procs_backup.log"
                else
                    while read _PROC_KIND _PROC_STATUS _PROC_NAME _REST; do
                        if [ "${_PROC_KIND}" = "${P_KIND}" ]; then
                            case "${_PROC_NAME}" in
                                ${_PAT}) 
                                    echo "${_PROC_NAME}" >> "${WORKDIR}/target_list.txt" 
                                    _MATCH_COUNT=1
                                    ;;
                            esac
                        fi
                    done < "${WORKDIR}/all_procs_backup.log"

                    case "${_PAT}" in
                        *\**) ;; 
                        *)
                            if [ ${_MATCH_COUNT} -eq 0 ]; then
                                echo "WARNING: Process [${_PAT}] not found in current deployment."
                                printf "Do you want to process it anyway using its existing parameter file? [y/n]: "
                                read RAW_REC_MISSING < /dev/tty
                                CONFIRM_REC_MISSING=`echo "${RAW_REC_MISSING}" | tr -d '\015 \t '`
                                case "${CONFIRM_REC_MISSING}" in
                                    [yY]) echo "${_PAT}" >> "${WORKDIR}/target_list.txt" ;;
                                esac
                            fi
                            ;;
                    esac
                fi
            done < "${WORKDIR}/_tgt_patterns.tmp"

            awk '!seen[$0]++' "${WORKDIR}/target_list.txt" > "${WORKDIR}/_tmp_list.txt"
            cat "${WORKDIR}/_tmp_list.txt" > "${WORKDIR}/target_list.txt"

            if [ ! -s "${WORKDIR}/target_list.txt" ]; then
                echo "WARNING: No ${P_KIND} processes selected/found."
                echo ""
                continue
            fi

            while read P_NAME; do
                echo "--------------------------------------------------------------------------"
                
                grep "^${P_KIND} " "${WORKDIR}/all_procs_backup.log" | grep " ${P_NAME} " > /dev/null
                _PROC_EXISTS_RC=$?

                PRM_FILE="${PRM_BACKUP_DIR}/${P_NAME}.prm"
                if [ ! -s "${PRM_FILE}" ]; then
                    echo "--> Backing up parameters for ${P_NAME}..."
                    run_ogg_cmd "${WORKDIR}/${P_NAME}_prm.raw" "view params ${P_NAME}"
                    awk -f "${WORKDIR}/extract_prm.awk" "${WORKDIR}/${P_NAME}_prm.raw" > "${PRM_FILE}"
                fi
                
                awk -f "${WORKDIR}/get_alias.awk" "${PRM_FILE}" > "${WORKDIR}/_alias.tmp"
                read CRED_ALIAS < "${WORKDIR}/_alias.tmp"

                awk -f "${WORKDIR}/get_domain.awk" "${PRM_FILE}" > "${WORKDIR}/_domain.tmp"
                read CRED_DOMAIN < "${WORKDIR}/_domain.tmp"
                [ -z "${CRED_DOMAIN}" ] && CRED_DOMAIN="OracleGoldenGate"

                if [ -z "${CRED_ALIAS}" ]; then
                    printf "WARNING: Could not automatically read DB alias from .prm file for %s. Enter DB Alias manually: " "${P_NAME}"
                    read RAW_ALIAS < /dev/tty
                    CRED_ALIAS=`echo "${RAW_ALIAS}" | tr -d '\015 \t '`
                fi

                if [ "${P_KIND}" = "REPLICAT" ]; then
                    if [ ${_PROC_EXISTS_RC} -eq 0 ]; then
                        run_ogg_cmd "${WORKDIR}/detail_${P_NAME}.log" "info ${P_NAME} detail"
                        
                        awk -f "${WORKDIR}/get_mode.awk" "${WORKDIR}/detail_${P_NAME}.log" > "${WORKDIR}/_mode.tmp"
                        read P_MODE_RAW < "${WORKDIR}/_mode.tmp"
                        
                        awk -f "${WORKDIR}/get_rep_trail.awk" "${WORKDIR}/detail_${P_NAME}.log" > "${WORKDIR}/_reptrail.tmp"
                        read DYN_TRAIL < "${WORKDIR}/_reptrail.tmp"
                    else
                        DYN_TRAIL=""
                        echo ""
                        echo "=========================================================================="
                        echo " REQUIRED: Replicat [${P_NAME}] is not currently running/registered."
                        echo " What type of Replicat should be created?"
                        echo "  1] Parallel Replicat"
                        echo "  2] Integrated Replicat"
                        echo "  3] Non-integrated [Classic] Replicat"
                        echo "  4] Coordinated Replicat"
                        echo "=========================================================================="
                        printf "Selection [1-4]: "
                        read RAW_RTYPE < /dev/tty
                        USER_RTYPE=`echo "${RAW_RTYPE}" | tr -d '\015 \t '`
                        
                        if [ "${USER_RTYPE}" = "1" ]; then
                            printf "Is this Parallel Replicat INTEGRATED? [y/n]: "
                            read RAW_RINT < /dev/tty
                            USER_RINT=`echo "${RAW_RINT}" | tr -d '\015 \t '`
                            case "${USER_RINT}" in
                                [yY]) P_MODE_RAW="PARALLEL INT" ;;
                                *)    P_MODE_RAW="PARALLEL" ;;
                            esac
                        elif [ "${USER_RTYPE}" = "2" ]; then
                            P_MODE_RAW="INTEGRATED"
                        elif [ "${USER_RTYPE}" = "4" ]; then
                            P_MODE_RAW="COORDINATED"
                        else
                            P_MODE_RAW="CLASSIC"
                        fi
                    fi
                    
                    if [ -z "${DYN_TRAIL}" ]; then
                        printf "Enter Trail File Name for Replicat %s [e.g. ./dirdat/tr]: " "${P_NAME}"
                        read RAW_TRAIL < /dev/tty
                        DYN_TRAIL=`echo "${RAW_TRAIL}" | tr -d '\015 \t '`
                    fi
                    
                    [ -z "${DYN_TRAIL}" ] && DYN_TRAIL="${TRAIL_NAME}"
                    
                    awk -f "${WORKDIR}/get_chkpt.awk" "${PRM_FILE}" > "${WORKDIR}/_chkpt.tmp"
                    read CHKPT_TABLE < "${WORKDIR}/_chkpt.tmp"
                    [ -z "${CHKPT_TABLE}" ] && CHKPT_TABLE="C##GGADMIN.GG_CHKPT"

                    case "${P_MODE_RAW}" in
                        "PARALLEL INT") 
                            ADD_SYNTAX="parallel integrated, exttrail ${DYN_TRAIL}, begin now, checkpointtable ${CHKPT_TABLE}"
                            DISP_TYPE="PARALLEL INTEGRATED - Parallel parameters remain in the .prm file"
                            ;;
                        "INTEGRATED")   
                            ADD_SYNTAX="integrated, exttrail ${DYN_TRAIL}, begin now, checkpointtable ${CHKPT_TABLE}"
                            DISP_TYPE="INTEGRATED"
                            ;;
                        "PARALLEL")     
                            ADD_SYNTAX="parallel, exttrail ${DYN_TRAIL}, begin now, checkpointtable ${CHKPT_TABLE}"
                            DISP_TYPE="PARALLEL NON-INTEGRATED - Parallel parameters remain in the .prm file"
                            ;;
                        "COORDINATED")     
                            ADD_SYNTAX="coordinated, exttrail ${DYN_TRAIL}, begin now, checkpointtable ${CHKPT_TABLE}"
                            DISP_TYPE="COORDINATED"
                            ;;
                        *)              
                            ADD_SYNTAX="exttrail ${DYN_TRAIL}, begin now, checkpointtable ${CHKPT_TABLE}"
                            DISP_TYPE="CLASSIC [Non-integrated]"
                            ;;
                    esac
                else
                    awk -f "${WORKDIR}/get_exttrail.awk" "${PRM_FILE}" > "${WORKDIR}/_exttrail.tmp"
                    read EXT_TRAIL < "${WORKDIR}/_exttrail.tmp"
                    [ -z "${EXT_TRAIL}" ] && EXT_TRAIL="${TRAIL_NAME}"
                    
                    ADD_SYNTAX="integrated tranlog, begin now"
                    EXTTRAIL_CMD="add exttrail ${EXT_TRAIL}, extract ${P_NAME}"
                    
                    awk -f "${WORKDIR}/get_pdb.awk" "${PRM_FILE}" > "${WORKDIR}/_pdb.tmp"
                    read EXT_PDB < "${WORKDIR}/_pdb.tmp"
                    
                    echo ""
                    echo "=========================================================================="
                    echo " MULTITENANT REGISTRATION FOR EXTRACT [${P_NAME}]"
                    echo " Integrated Extracts must be explicitly registered to their specific PDB."
                    echo "=========================================================================="
                    if [ -z "${EXT_PDB}" ]; then
                        printf "Enter PDB Container [e.g. TGTDB1] or press Enter for CDB\$ROOT: "
                    else
                        printf "Enter PDB Container [Press Enter to keep: %s]: " "${EXT_PDB}"
                    fi
                    read RAW_PDB < /dev/tty
                    USER_PDB=`echo "${RAW_PDB}" | tr -d '\015 \t '`
                    
                    if [ -n "${USER_PDB}" ]; then
                        if [ "${USER_PDB}" = "NONE" ] || [ "${USER_PDB}" = "none" ] || [ "${USER_PDB}" = "CDB\$ROOT" ]; then
                            EXT_PDB=""
                        else
                            EXT_PDB="${USER_PDB}"
                        fi
                    fi
                    
                    if [ -n "${EXT_PDB}" ]; then
                        PDB_STR="(${EXT_PDB})"
                        REG_CMD="register ${P_KIND} ${P_NAME} database container ${PDB_STR}"
                        DISP_TYPE="INTEGRATED EXTRACT [Container: ${EXT_PDB}]"
                    else
                        REG_CMD="register ${P_KIND} ${P_NAME} database"
                        DISP_TYPE="INTEGRATED EXTRACT [CDB\$ROOT / No Container]"
                    fi
                fi
                
                echo ""
                echo ">>> PREVIEW: Planned Execution for ${P_KIND} ${P_NAME}"
                echo "    Detected Type : ${DISP_TYPE}"
                
                if [ ${_PROC_EXISTS_RC} -eq 0 ]; then
                    echo "    Command 1 : stop ${P_KIND} ${P_NAME}"
                    echo "    Command 2 : unregister ${P_KIND} ${P_NAME} database"
                    echo "    Command 3 : delete ${P_KIND} ${P_NAME}"
                    if [ "${P_KIND}" = "REPLICAT" ]; then
                        echo "    Command 4 : add ${P_KIND} ${P_NAME}, ${ADD_SYNTAX}"
                        echo "    Command 5 : register ${P_KIND} ${P_NAME} database"
                    else
                        echo "    Command 4 : add ${P_KIND} ${P_NAME}, ${ADD_SYNTAX}"
                        echo "    Command 5 : ${REG_CMD}"
                        echo "    Command 6 : ${EXTTRAIL_CMD}"
                    fi
                else
                    echo "    [Process is missing from deployment. Skipping stop/unregister/delete.]"
                    if [ "${P_KIND}" = "REPLICAT" ]; then
                        echo "    Command 1 : add ${P_KIND} ${P_NAME}, ${ADD_SYNTAX}"
                        echo "    Command 2 : register ${P_KIND} ${P_NAME} database"
                    else
                        echo "    Command 1 : add ${P_KIND} ${P_NAME}, ${ADD_SYNTAX}"
                        echo "    Command 2 : ${REG_CMD}"
                        echo "    Command 3 : ${EXTTRAIL_CMD}"
                    fi
                fi
                echo ""

                verify_before_drop "${P_KIND}" "${P_NAME}" "${WORKDIR}/detail_${P_NAME}.log"
                if [ $? -eq 0 ]; then
                    echo ">>> Executing Drop and Recreate for ${P_NAME}..."
                    if [ "${P_KIND}" = "REPLICAT" ]; then
                        if [ ${_PROC_EXISTS_RC} -eq 0 ]; then
                            run_ogg_cmd STDOUT \
                                "dblogin useridalias ${CRED_ALIAS} domain ${CRED_DOMAIN}" \
                                "stop ${P_KIND} ${P_NAME}" \
                                "unregister ${P_KIND} ${P_NAME} database" \
                                "delete ${P_KIND} ${P_NAME}" \
                                "add ${P_KIND} ${P_NAME}, ${ADD_SYNTAX}" \
                                "register ${P_KIND} ${P_NAME} database" \
                                "info ${P_KIND} ${P_NAME}"
                        else
                            run_ogg_cmd STDOUT \
                                "dblogin useridalias ${CRED_ALIAS} domain ${CRED_DOMAIN}" \
                                "add ${P_KIND} ${P_NAME}, ${ADD_SYNTAX}" \
                                "register ${P_KIND} ${P_NAME} database" \
                                "info ${P_KIND} ${P_NAME}"
                        fi
                    else
                        if [ ${_PROC_EXISTS_RC} -eq 0 ]; then
                            run_ogg_cmd STDOUT \
                                "dblogin useridalias ${CRED_ALIAS} domain ${CRED_DOMAIN}" \
                                "stop ${P_KIND} ${P_NAME}" \
                                "unregister ${P_KIND} ${P_NAME} database" \
                                "delete ${P_KIND} ${P_NAME}" \
                                "add ${P_KIND} ${P_NAME}, ${ADD_SYNTAX}" \
                                "${REG_CMD}" \
                                "${EXTTRAIL_CMD}" \
                                "info ${P_KIND} ${P_NAME}"
                        else
                            run_ogg_cmd STDOUT \
                                "dblogin useridalias ${CRED_ALIAS} domain ${CRED_DOMAIN}" \
                                "add ${P_KIND} ${P_NAME}, ${ADD_SYNTAX}" \
                                "${REG_CMD}" \
                                "${EXTTRAIL_CMD}" \
                                "info ${P_KIND} ${P_NAME}"
                        fi
                    fi
                    
                    echo ""
                    printf "Do you want to START the newly created %s %s? [y/n]: " "${P_KIND}" "${P_NAME}"
                    read RAW_START < /dev/tty
                    CONFIRM_START=`echo "${RAW_START}" | tr -d '\015 \t '`
                    case "${CONFIRM_START}" in
                        [yY])
                            echo "Starting ${P_KIND} ${P_NAME}..."
                            run_ogg_cmd STDOUT "start ${P_KIND} ${P_NAME}" "info ${P_KIND} ${P_NAME}"
                            ;;
                        *)
                            echo "Process ${P_NAME} remains stopped."
                            ;;
                    esac
                else
                    echo "Skipped ${P_NAME}."
                fi
            done < "${WORKDIR}/target_list.txt"
            echo "--------------------------------------------------------------------------"
            echo "Batch Recreate Phase Complete."
            echo ""
            
            echo ">>> Current Processes Status:"
            run_ogg_cmd "${WORKDIR}/list_final.log" "info all"
            grep -E "^REPLICAT |^EXTRACT " "${WORKDIR}/list_final.log" | sed "s/^/    /"
            echo ""
            ;;
        7)
            # ==================================================================
            # CREATE NEW PROCESS
            # ==================================================================
            echo "Select Process Kind to Create:"
            echo "  1] REPLICAT"
            echo "  2] EXTRACT"
            printf "Selection [1-2]: "
            read KIND_OPT < /dev/tty
            KIND_OPT=`echo "${KIND_OPT}" | tr -d '\015 \t '`
            [ "${KIND_OPT}" = "1" ] && P_KIND="REPLICAT" || P_KIND="EXTRACT"
            
            printf "Enter Process Name to Create: "
            read P_NAME < /dev/tty
            P_NAME=`echo "${P_NAME}" | tr -d '\015 \t '`
            
            printf "Enter DB Credential Alias [e.g. PDB_TGT2]: "
            read RAW_ALIAS < /dev/tty
            CRED_ALIAS=`echo "${RAW_ALIAS}" | tr -d '\015 \t '`
            
            printf "Enter DB Credential Domain [Press Enter for OracleGoldenGate]: "
            read RAW_DOMAIN < /dev/tty
            CRED_DOMAIN=`echo "${RAW_DOMAIN}" | tr -d '\015 \t '`
            [ -z "${CRED_DOMAIN}" ] && CRED_DOMAIN="OracleGoldenGate"

            if [ "${P_KIND}" = "EXTRACT" ]; then
                echo ""
                echo "=========================================================================="
                echo " MULTITENANT REGISTRATION FOR NEW EXTRACT"
                echo " Integrated Extracts must be registered to their specific PDB."
                echo "=========================================================================="
                printf "Enter PDB Container [e.g. TGTDB1] or press Enter for CDB\$ROOT: "
                read RAW_PDB < /dev/tty
                EXT_PDB=`echo "${RAW_PDB}" | tr -d '\015 \t '`
                if [ -n "${EXT_PDB}" ]; then
                    PDB_STR="(${EXT_PDB})"
                    REG_CMD="register ${P_KIND} ${P_NAME} database container ${PDB_STR}"
                else
                    REG_CMD="register ${P_KIND} ${P_NAME} database"
                fi
                echo ""
                echo "Preview Registration Command: ${REG_CMD}"
            fi

            echo ""
            echo "Enter the configuration syntax after the process name."
            if [ "${P_KIND}" = "REPLICAT" ]; then
                echo "[e.g.: parallel integrated, exttrail ${TRAIL_NAME}, begin now, checkpointtable C##GGADMIN.GG_CHKPT]"
            else
                echo "[e.g.: integrated tranlog, begin now]"
            fi
            printf "Syntax: "
            read RAW_SYNTAX < /dev/tty
            ADD_SYNTAX=`echo "${RAW_SYNTAX}" | tr -d '\015'`

            echo ""
            printf "PERMISSION REQUIRED: Do you want to create and register %s %s now? [y/n]: " "${P_KIND}" "${P_NAME}"
            read RAW_CREATE < /dev/tty
            CONFIRM_CREATE=`echo "${RAW_CREATE}" | tr -d '\015 \t '`
            case "${CONFIRM_CREATE}" in
                [yY])
                    echo "Creating ${P_NAME}..."
                    if [ "${P_KIND}" = "REPLICAT" ]; then
                        run_ogg_cmd STDOUT \
                            "dblogin useridalias ${CRED_ALIAS} domain ${CRED_DOMAIN}" \
                            "add ${P_KIND} ${P_NAME}, ${ADD_SYNTAX}" \
                            "register ${P_KIND} ${P_NAME} database" \
                            "info ${P_KIND} ${P_NAME} detail"
                    else
                        run_ogg_cmd STDOUT \
                            "dblogin useridalias ${CRED_ALIAS} domain ${CRED_DOMAIN}" \
                            "add ${P_KIND} ${P_NAME}, ${ADD_SYNTAX}" \
                            "${REG_CMD}" \
                            "info ${P_KIND} ${P_NAME} detail"
                    fi
                        
                    echo ""
                    printf "Do you want to START the newly created %s %s? [y/n]: " "${P_KIND}" "${P_NAME}"
                    read RAW_START < /dev/tty
                    CONFIRM_START=`echo "${RAW_START}" | tr -d '\015 \t '`
                    case "${CONFIRM_START}" in
                        [yY])
                            echo "Starting ${P_KIND} ${P_NAME}..."
                            run_ogg_cmd STDOUT "start ${P_KIND} ${P_NAME}" "info ${P_KIND} ${P_NAME}"
                            ;;
                        *)
                            echo "Process ${P_NAME} remains stopped."
                            ;;
                    esac
                    ;;
                *) echo "Aborted by user. No changes were made." ;;
            esac
            echo ""
            
            echo ">>> Current Processes Status:"
            run_ogg_cmd "${WORKDIR}/list_final.log" "info all"
            grep -E "^REPLICAT |^EXTRACT " "${WORKDIR}/list_final.log" | sed "s/^/    /"
            echo ""
            ;;
        8)
            # ==================================================================
            # DISTRIBUTION PATHS MANAGEMENT (19c AdminClient Syntax Compliant)
            # ==================================================================
            while true; do
                echo "--------------------------------------------------------------------------"
                echo " DISTRIBUTION PATHS MANAGEMENT [Deployment: ${DEPLOYMENT}]"
                echo "  1] List Distribution Paths (Summary & Detail)"
                echo "  2] Start Distribution Path(s)"
                echo "  3] Stop Distribution Path(s)"
                echo "  4] Drop Distribution Path(s) [Saves Detail Backup First]"
                echo "  5] Drop and Recreate Distribution Path(s) [Auto-Extract & Restore]"
                echo "  6] Create a New Distribution Path Manually"
                echo "  7] Alter Distribution Path to BEGIN NOW"
                echo "  8] Return to Main Menu"
                echo "--------------------------------------------------------------------------"
                printf "Select an option [1-8]: "
                read PATH_OPT < /dev/tty
                PATH_OPT=`echo "${PATH_OPT}" | tr -d '\015 \t '`
                echo ""
                [ "${PATH_OPT}" != "8" ] && print_section_ts "Option 8.${PATH_OPT}: Distribution Paths"

                case "${PATH_OPT}" in
                    1)
                        echo ">>> Fetching Distribution Paths (info distpath all)..."
                        run_ogg_cmd "${WORKDIR}/path_list_raw.log" "info distpath all"
                        cat "${WORKDIR}/path_list_raw.log"
                        awk -f "${WORKDIR}/parse_path_list.awk" "${WORKDIR}/path_list_raw.log" | awk '!seen[$0]++' > "${WORKDIR}/avail_paths.txt"
                        echo ""
                        printf "View detailed output for each discovered path? [y/n]: "
                        read RAW_PDET < /dev/tty
                        CONFIRM_PDET=`echo "${RAW_PDET}" | tr -d '\015 \t '`
                        case "${CONFIRM_PDET}" in
                            [yY])
                                if [ -s "${WORKDIR}/avail_paths.txt" ]; then
                                    while read _PNAME; do
                                        [ -z "${_PNAME}" ] && continue
                                        echo "=== Detail for Path: ${_PNAME} ==="
                                        run_ogg_cmd STDOUT "info distpath ${_PNAME} detail"
                                    done < "${WORKDIR}/avail_paths.txt"
                                else
                                    printf "Enter specific Path Name for detail: "
                                    read SPEC_PNAME < /dev/tty
                                    SPEC_PNAME=`echo "${SPEC_PNAME}" | tr -d '\015 \t '`
                                    [ -n "${SPEC_PNAME}" ] && run_ogg_cmd STDOUT "info distpath ${SPEC_PNAME} detail"
                                fi
                                ;;
                        esac
                        echo ""
                        ;;
                    2)
                        run_ogg_cmd "${WORKDIR}/path_list_raw.log" "info distpath all"
                        awk -f "${WORKDIR}/parse_path_list.awk" "${WORKDIR}/path_list_raw.log" | awk '!seen[$0]++' > "${WORKDIR}/avail_paths.txt"
                        echo ">>> Available Distribution Paths:"
                        sed "s/^/    /" "${WORKDIR}/avail_paths.txt"
                        echo ""
                        printf "Enter Path Name [or ALL]: "
                        read P_PATH < /dev/tty
                        P_PATH=`echo "${P_PATH}" | tr -d '\015 \t '`
                        if [ "${P_PATH}" = "ALL" ] || [ "${P_PATH}" = "all" ] || [ "${P_PATH}" = "*" ]; then
                            while read _PNAME; do
                                [ -z "${_PNAME}" ] && continue
                                echo "Starting DISTPATH ${_PNAME}..."
                                run_ogg_cmd STDOUT "start distpath ${_PNAME}" "info distpath ${_PNAME}"
                            done < "${WORKDIR}/avail_paths.txt"
                        else
                            echo "Starting DISTPATH ${P_PATH}..."
                            run_ogg_cmd STDOUT "start distpath ${P_PATH}" "info distpath ${P_PATH}"
                        fi
                        echo ""
                        ;;
                    3)
                        run_ogg_cmd "${WORKDIR}/path_list_raw.log" "info distpath all"
                        awk -f "${WORKDIR}/parse_path_list.awk" "${WORKDIR}/path_list_raw.log" | awk '!seen[$0]++' > "${WORKDIR}/avail_paths.txt"
                        echo ">>> Available Distribution Paths:"
                        sed "s/^/    /" "${WORKDIR}/avail_paths.txt"
                        echo ""
                        printf "Enter Path Name [or ALL]: "
                        read P_PATH < /dev/tty
                        P_PATH=`echo "${P_PATH}" | tr -d '\015 \t '`
                        if [ "${P_PATH}" = "ALL" ] || [ "${P_PATH}" = "all" ] || [ "${P_PATH}" = "*" ]; then
                            while read _PNAME; do
                                [ -z "${_PNAME}" ] && continue
                                echo "Stopping DISTPATH ${_PNAME}..."
                                run_ogg_cmd STDOUT "stop distpath ${_PNAME}" "info distpath ${_PNAME}"
                            done < "${WORKDIR}/avail_paths.txt"
                        else
                            echo "Stopping DISTPATH ${P_PATH}..."
                            run_ogg_cmd STDOUT "stop distpath ${P_PATH}" "info distpath ${P_PATH}"
                        fi
                        echo ""
                        ;;
                    4|5)
                        echo ">>> Discovering existing Distribution Paths..."
                        run_ogg_cmd "${WORKDIR}/path_list_raw.log" "info distpath all"
                        awk -f "${WORKDIR}/parse_path_list.awk" "${WORKDIR}/path_list_raw.log" | awk '!seen[$0]++' > "${WORKDIR}/avail_paths.txt"

                        echo ">>> Available Distribution Paths:"
                        if [ -s "${WORKDIR}/avail_paths.txt" ]; then
                            sed "s/^/    /" "${WORKDIR}/avail_paths.txt"
                        else
                            echo "    [None auto-parsed from summary - displaying raw summary below]"
                            cat "${WORKDIR}/path_list_raw.log"
                        fi
                        echo ""

                        printf "Enter Path Name [e.g. DP01], Wildcard [e.g. DP*], Comma-Separated [e.g. DP1,DP2], or ALL: "
                        read RAW_PTGT < /dev/tty
                        echo "${RAW_PTGT}" | tr -d '\015\t ' | tr ',' '\n' > "${WORKDIR}/_ptgt_patterns.tmp"
                        cat /dev/null > "${WORKDIR}/path_target_list.txt"

                        while read _PPAT; do
                            [ -z "${_PPAT}" ] && continue
                            _PMATCH=0
                            if [ "${_PPAT}" = "ALL" ] || [ "${_PPAT}" = "all" ] || [ "${_PPAT}" = "*" ]; then
                                cat "${WORKDIR}/avail_paths.txt" >> "${WORKDIR}/path_target_list.txt"
                                _PMATCH=1
                            else
                                while read _AV_PATH; do
                                    case "${_AV_PATH}" in
                                        ${_PPAT})
                                            echo "${_AV_PATH}" >> "${WORKDIR}/path_target_list.txt"
                                            _PMATCH=1
                                            ;;
                                    esac
                                done < "${WORKDIR}/avail_paths.txt"

                                case "${_PPAT}" in
                                    *\**) ;;
                                    *)
                                        if [ ${_PMATCH} -eq 0 ]; then
                                            echo "WARNING: Path [${_PPAT}] not found in active list."
                                            printf "Include [${_PPAT}] anyway (using saved backup or manual entry)? [y/n]: "
                                            read RAW_INC < /dev/tty
                                            CONFIRM_INC=`echo "${RAW_INC}" | tr -d '\015 \t '`
                                            case "${CONFIRM_INC}" in
                                                [yY]) echo "${_PPAT}" >> "${WORKDIR}/path_target_list.txt" ;;
                                            esac
                                        fi
                                        ;;
                                esac
                            fi
                        done < "${WORKDIR}/_ptgt_patterns.tmp"

                        awk '!seen[$0]++' "${WORKDIR}/path_target_list.txt" > "${WORKDIR}/_ptmp.txt"
                        cat "${WORKDIR}/_ptmp.txt" > "${WORKDIR}/path_target_list.txt"

                        if [ ! -s "${WORKDIR}/path_target_list.txt" ]; then
                            echo "WARNING: No Distribution Paths selected."
                            continue
                        fi

                        while read PATH_NAME; do
                            echo "--------------------------------------------------------------------------"
                            PATH_BKP_FILE="${PATH_BACKUP_DIR}/${PATH_NAME}_detail.txt"
                            PATH_META_FILE="${PATH_BACKUP_DIR}/${PATH_NAME}_meta.cfg"

                            echo "--> Capturing fine details for Distribution Path [${PATH_NAME}]..."
                            run_ogg_cmd "${WORKDIR}/_cur_path_det.log" "info distpath ${PATH_NAME} detail"

                            grep -E -i "^ERROR:|does not exist" "${WORKDIR}/_cur_path_det.log" > /dev/null
                            if [ $? -ne 0 ]; then
                                cp "${WORKDIR}/_cur_path_det.log" "${PATH_BKP_FILE}"
                                echo "    [OK] Detail snapshot saved to ${PATH_BKP_FILE}"
                            else
                                echo "    [WARN] Path ${PATH_NAME} not active in OGG. Checking for prior backup..."
                            fi

                            P_SRC_URI=""
                            P_DST_URI=""
                            P_AUTH=""
                            P_ENC=""

                            if [ -s "${PATH_BKP_FILE}" ]; then
                                awk -f "${WORKDIR}/get_path_src.awk" "${PATH_BKP_FILE}" > "${WORKDIR}/_psrc.tmp"
                                read P_SRC_URI < "${WORKDIR}/_psrc.tmp"

                                awk -f "${WORKDIR}/get_path_dst.awk" "${PATH_BKP_FILE}" > "${WORKDIR}/_pdst.tmp"
                                read P_DST_URI < "${WORKDIR}/_pdst.tmp"

                                awk -f "${WORKDIR}/get_path_auth.awk" "${PATH_BKP_FILE}" > "${WORKDIR}/_pauth.tmp"
                                read P_AUTH < "${WORKDIR}/_pauth.tmp"

                                awk -f "${WORKDIR}/get_path_enc.awk" "${PATH_BKP_FILE}" > "${WORKDIR}/_penc.tmp"
                                read P_ENC < "${WORKDIR}/_penc.tmp"

                                echo "PATH_NAME=\"${PATH_NAME}\"" > "${PATH_META_FILE}"
                                echo "P_SRC_URI=\"${P_SRC_URI}\"" >> "${PATH_META_FILE}"
                                echo "P_DST_URI=\"${P_DST_URI}\"" >> "${PATH_META_FILE}"
                                echo "P_AUTH=\"${P_AUTH}\"" >> "${PATH_META_FILE}"
                                echo "P_ENC=\"${P_ENC}\"" >> "${PATH_META_FILE}"
                            fi

                            echo ""
                            echo ">>> Extracted / Saved Path Configuration for [${PATH_NAME}]:"
                            echo "    Source URI          : ${P_SRC_URI:-<Not Detected>}"
                            echo "    Target URI          : ${P_DST_URI:-<Not Detected>}"
                            echo "    Target Auth Method  : ${P_AUTH:-<None / Embedded in URI>}"
                            echo "    Encryption Profile  : ${P_ENC:-<Default / None>}"
                            echo ""

                            if [ "${PATH_OPT}" = "4" ]; then
                                echo ">>> PREVIEW: Planned Execution for DROP of DISTPATH ${PATH_NAME}"
                                echo "    Command 1 : stop distpath ${PATH_NAME}"
                                echo "    Command 2 : delete distpath ${PATH_NAME}"
                                echo ""
                                verify_before_drop "distpath" "${PATH_NAME}" "${PATH_BKP_FILE}"
                                if [ $? -eq 0 ]; then
                                    run_ogg_cmd STDOUT "stop distpath ${PATH_NAME}" "delete distpath ${PATH_NAME}"
                                else
                                    echo "Skipped ${PATH_NAME}."
                                fi
                            else
                                # Option 5: Recreate Path
                                printf "Confirm or Enter Source URI [Press Enter to keep: %s]: " "${P_SRC_URI}"
                                read RAW_IN_SRC < /dev/tty
                                IN_SRC=`echo "${RAW_IN_SRC}" | tr -d '\015 \t '`
                                [ -n "${IN_SRC}" ] && P_SRC_URI="${IN_SRC}"

                                printf "Confirm or Enter Target URI [Press Enter to keep: %s]: " "${P_DST_URI}"
                                read RAW_IN_DST < /dev/tty
                                IN_DST=`echo "${RAW_IN_DST}" | tr -d '\015 \t '`
                                [ -n "${IN_DST}" ] && P_DST_URI="${IN_DST}"

                                printf "Confirm or Enter Target Auth Clause (e.g. USERIDALIAS alias DOMAIN dom) [Press Enter to keep: %s]: " "${P_AUTH}"
                                read RAW_IN_AUTH < /dev/tty
                                IN_AUTH=`echo "${RAW_IN_AUTH}" | tr -d '\015'`
                                if [ "${IN_AUTH}" = "NONE" ] || [ "${IN_AUTH}" = "none" ]; then
                                    P_AUTH=""
                                elif [ -n "${IN_AUTH}" ]; then
                                    P_AUTH="${IN_AUTH}"
                                fi

                                ADD_PATH_CMD="add distpath ${PATH_NAME} source ${P_SRC_URI} target ${P_DST_URI}"
                                if [ -n "${P_AUTH}" ]; then
                                    case "${P_AUTH}" in
                                        *[Tt][Aa][Rr][Gg][Ee][Tt]*) ADD_PATH_CMD="${ADD_PATH_CMD} ${P_AUTH}" ;;
                                        *) ADD_PATH_CMD="${ADD_PATH_CMD} target authentication method ${P_AUTH}" ;;
                                    esac
                                fi

                                echo ""
                                echo ">>> PREVIEW: Planned Execution for RECREATE of DISTPATH ${PATH_NAME}"
                                echo "    Command 1 : stop distpath ${PATH_NAME}"
                                echo "    Command 2 : delete distpath ${PATH_NAME}"
                                echo "    Command 3 : ${ADD_PATH_CMD}"
                                echo ""
                                verify_before_drop "distpath" "${PATH_NAME}" "${PATH_BKP_FILE}"
                                if [ $? -eq 0 ]; then
                                    run_ogg_cmd STDOUT \
                                        "stop distpath ${PATH_NAME}" \
                                        "delete distpath ${PATH_NAME}" \
                                        "${ADD_PATH_CMD}" \
                                        "info distpath ${PATH_NAME} detail"
                                    echo ""
                                    printf "Do you want to START DISTPATH %s now? [y/n]: " "${PATH_NAME}"
                                    read RAW_PSTART < /dev/tty
                                    CONFIRM_PSTART=`echo "${RAW_PSTART}" | tr -d '\015 \t '`
                                    case "${CONFIRM_PSTART}" in
                                        [yY]) run_ogg_cmd STDOUT "start distpath ${PATH_NAME}" "info distpath ${PATH_NAME}" ;;
                                    esac
                                else
                                    echo "Skipped ${PATH_NAME}."
                                fi
                            fi
                        done < "${WORKDIR}/path_target_list.txt"
                        echo ""
                        echo ">>> Current Distribution Paths Status:"
                        run_ogg_cmd STDOUT "info distpath all"
                        echo ""
                        ;;
                    6)
                        printf "Enter New Distribution Path Name: "
                        read NEW_PNAME < /dev/tty
                        NEW_PNAME=`echo "${NEW_PNAME}" | tr -d '\015 \t '`

                        printf "Enter Source Trail URI [e.g. trail://host:port/services/v2/sources?trail=tr]: "
                        read NEW_PSRC < /dev/tty
                        NEW_PSRC=`echo "${NEW_PSRC}" | tr -d '\015 \t '`

                        printf "Enter Target URI [e.g. ws://target-host:port/services/v2/targets?trail=tr]: "
                        read NEW_PDST < /dev/tty
                        NEW_PDST=`echo "${NEW_PDST}" | tr -d '\015 \t '`

                        printf "Enter Optional Target Auth Clause [e.g. target authentication method useridalias ALIAS domain DOM] or press Enter: "
                        read NEW_PAUTH < /dev/tty
                        NEW_PAUTH=`echo "${NEW_PAUTH}" | tr -d '\015'`

                        ADD_PATH_CMD="add distpath ${NEW_PNAME} source ${NEW_PSRC} target ${NEW_PDST} ${NEW_PAUTH}"
                        echo ""
                        echo "Preview Command: ${ADD_PATH_CMD}"
                        printf "Create Distribution Path %s now? [y/n]: " "${NEW_PNAME}"
                        read RAW_PCRE < /dev/tty
                        CONFIRM_PCRE=`echo "${RAW_PCRE}" | tr -d '\015 \t '`
                        case "${CONFIRM_PCRE}" in
                            [yY])
                                run_ogg_cmd STDOUT "${ADD_PATH_CMD}" "info distpath ${NEW_PNAME} detail"
                                printf "Do you want to START DISTPATH %s now? [y/n]: " "${NEW_PNAME}"
                                read RAW_PSTART < /dev/tty
                                CONFIRM_PSTART=`echo "${RAW_PSTART}" | tr -d '\015 \t '`
                                case "${CONFIRM_PSTART}" in
                                    [yY]) run_ogg_cmd STDOUT "start distpath ${NEW_PNAME}" "info distpath ${NEW_PNAME}" ;;
                                esac
                                ;;
                        esac
                        echo ""
                        ;;
                    7)
                        run_ogg_cmd STDOUT "info distpath all"
                        printf "Enter Path Name to Alter to BEGIN NOW: "
                        read ALT_PNAME < /dev/tty
                        ALT_PNAME=`echo "${ALT_PNAME}" | tr -d '\015 \t '`
                        run_ogg_cmd STDOUT "stop distpath ${ALT_PNAME}" "alter distpath ${ALT_PNAME} begin now" "info distpath ${ALT_PNAME}"
                        printf "Do you want to START DISTPATH %s now? [y/n]: " "${ALT_PNAME}"
                        read RAW_PSTART < /dev/tty
                        CONFIRM_PSTART=`echo "${RAW_PSTART}" | tr -d '\015 \t '`
                        case "${CONFIRM_PSTART}" in
                            [yY]) run_ogg_cmd STDOUT "start distpath ${ALT_PNAME}" "info distpath ${ALT_PNAME}" ;;
                        esac
                        echo ""
                        ;;
                    8)
                        break
                        ;;
                    *)
                        echo "Invalid selection."
                        ;;
                esac
            done
            ;;
        9)
            # ==================================================================
            # DB CONNECTIONS / CREDENTIAL STORE MANAGEMENT
            # ==================================================================
            while true; do
                echo "--------------------------------------------------------------------------"
                echo " DB CONNECTIONS / CREDENTIAL STORE [Deployment: ${DEPLOYMENT}]"
                echo "  1] List All DB Connections (Domains & Aliases)"
                echo "  2] Test / Verify a DB Connection (dblogin)"
                echo "  3] Create or Update a DB Connection Alias"
                echo "  4] Drop a DB Connection Alias"
                echo "  5] Return to Main Menu"
                echo "--------------------------------------------------------------------------"
                printf "Select an option [1-5]: "
                read DB_OPT < /dev/tty
                DB_OPT=`echo "${DB_OPT}" | tr -d '\015 \t '`
                echo ""

                case "${DB_OPT}" in
                    1)
                        echo ">>> Querying Credential Store..."
                        run_ogg_cmd STDOUT "info credentialstore"
                        printf "Filter by a specific Domain (e.g. OracleGoldenGate)? [Press Enter to skip]: "
                        read FILT_DOM < /dev/tty
                        FILT_DOM=`echo "${FILT_DOM}" | tr -d '\015 \t '`
                        if [ -n "${FILT_DOM}" ]; then
                            run_ogg_cmd STDOUT "info credentialstore domain ${FILT_DOM}"
                        fi
                        echo ""
                        ;;
                    2)
                        printf "Enter Credential Alias to Test [e.g. CDB_TGT1]: "
                        read TST_ALIAS < /dev/tty
                        TST_ALIAS=`echo "${TST_ALIAS}" | tr -d '\015 \t '`
                        printf "Enter Domain [Press Enter for OracleGoldenGate]: "
                        read TST_DOM < /dev/tty
                        TST_DOM=`echo "${TST_DOM}" | tr -d '\015 \t '`
                        [ -z "${TST_DOM}" ] && TST_DOM="OracleGoldenGate"

                        run_ogg_cmd STDOUT "dblogin useridalias ${TST_ALIAS} domain ${TST_DOM}"
                        echo ""
                        ;;
                    3)
                        printf "Enter Credential Alias Name [e.g. PDB_TGT1]: "
                        read ADD_ALIAS < /dev/tty
                        ADD_ALIAS=`echo "${ADD_ALIAS}" | tr -d '\015 \t '`

                        printf "Enter DB Connect String / User [e.g. C##GGADMIN@SRCDB01 or ggadmin@TGTDB1]: "
                        read ADD_DBUSER < /dev/tty
                        ADD_DBUSER=`echo "${ADD_DBUSER}" | tr -d '\015 \t '`

                        printf "Enter DB Password: "
                        stty -echo < /dev/tty 2>/dev/null
                        IFS='' read -r RAW_DBPASS < /dev/tty
                        stty echo < /dev/tty 2>/dev/null
                        echo ""
                        ADD_DBPASS=`printf '%s' "${RAW_DBPASS}" | tr -d '\015'`

                        printf "Enter Credential Domain [Press Enter for OracleGoldenGate]: "
                        read ADD_DOM < /dev/tty
                        ADD_DOM=`echo "${ADD_DOM}" | tr -d '\015 \t '`
                        [ -z "${ADD_DOM}" ] && ADD_DOM="OracleGoldenGate"

                        echo ""
                        echo ">>> PREVIEW: alter credentialstore add user ${ADD_DBUSER} password ****** alias ${ADD_ALIAS} domain ${ADD_DOM}"
                        printf "Execute this Credential Store addition? [y/n]: "
                        read RAW_CADD < /dev/tty
                        CONFIRM_CADD=`echo "${RAW_CADD}" | tr -d '\015 \t '`
                        case "${CONFIRM_CADD}" in
                            [yY])
                                run_ogg_cmd STDOUT \
                                    "alter credentialstore add user ${ADD_DBUSER} password \"${ADD_DBPASS}\" alias ${ADD_ALIAS} domain ${ADD_DOM}" \
                                    "info credentialstore domain ${ADD_DOM}"
                                ;;
                        esac
                        echo ""
                        ;;
                    4)
                        run_ogg_cmd STDOUT "info credentialstore"
                        printf "Enter Credential Alias to DROP: "
                        read DEL_ALIAS < /dev/tty
                        DEL_ALIAS=`echo "${DEL_ALIAS}" | tr -d '\015 \t '`

                        printf "Enter Credential Domain [Press Enter for OracleGoldenGate]: "
                        read DEL_DOM < /dev/tty
                        DEL_DOM=`echo "${DEL_DOM}" | tr -d '\015 \t '`
                        [ -z "${DEL_DOM}" ] && DEL_DOM="OracleGoldenGate"

                        echo ""
                        echo ">>> PREVIEW: alter credentialstore delete user alias ${DEL_ALIAS} domain ${DEL_DOM}"
                        printf "Are you sure you want to DROP credential alias %s? [y/n]: " "${DEL_ALIAS}"
                        read RAW_CDEL < /dev/tty
                        CONFIRM_CDEL=`echo "${RAW_CDEL}" | tr -d '\015 \t '`
                        case "${CONFIRM_CDEL}" in
                            [yY])
                                run_ogg_cmd STDOUT \
                                    "alter credentialstore delete user alias ${DEL_ALIAS} domain ${DEL_DOM}" \
                                    "info credentialstore domain ${DEL_DOM}"
                                ;;
                        esac
                        echo ""
                        ;;
                    5)
                        break
                        ;;
                    *)
                        echo "Invalid selection."
                        ;;
                esac
            done
            ;;
        10)
            # ==================================================================
            # TRAIL PURGE TASKS MANAGEMENT (19c CLI + Native AIX Perl REST)
            # ==================================================================
            while true; do
                echo "--------------------------------------------------------------------------"
                echo " TRAIL PURGE TASKS (PurgeExtTrails) [Deployment: ${DEPLOYMENT}]"
                echo "  1] List Existing PurgeExtTrails Rules (CLI & Native REST)"
                echo "  2] Add a New PurgeExtTrails Rule"
                echo "  3] Edit / Alter an Existing PurgeExtTrails Rule"
                echo "  4] Delete a PurgeExtTrails Rule"
                echo "  5] View PurgeExtTrails Status & Full REST JSON Details"
                echo "  6] Return to Main Menu"
                echo "--------------------------------------------------------------------------"
                printf "Select an option [1-6]: "
                read TSK_OPT < /dev/tty
                TSK_OPT=`echo "${TSK_OPT}" | tr -d '\015 \t '`
                echo ""

                case "${TSK_OPT}" in
                    1)
                        echo ">>> Querying Tasks via 19c AdminClient (info all tasks)..."
                        run_ogg_cmd STDOUT "info all tasks"
                        echo ""
                        echo ">>> Querying 23c PurgeExtTrails Rules via Native AIX REST Client..."
                        run_ogg_rest "GET" "/services/${DEPLOYMENT}/adminsrvr/v2/tasks/PurgeExtTrails"
                        echo ""
                        ;;
                    2)
                        printf "Use Checkpoints (usecheckpoints)? [y/n, Default: y]: "
                        read RAW_UCHK < /dev/tty
                        T_UCHK=`echo "${RAW_UCHK}" | tr -d '\015 \t '`
                        case "${T_UCHK}" in
                            [nN]) UCHK_CLAUSE="nousecheckpoints" ;;
                            *)    UCHK_CLAUSE="usecheckpoints" ;;
                        esac

                        printf "Enter Keep Rule (e.g. hours 48, days 7, files 5) [Default: hours 48]: "
                        read RAW_KEEP < /dev/tty
                        T_KEEP=`echo "${RAW_KEEP}" | tr -d '\015'`
                        [ -z "${T_KEEP}" ] && T_KEEP="hours 48"

                        printf "Enter Purge Frequency (e.g. minutes 60, hours 2) [Default: hours 1]: "
                        read RAW_FREQ < /dev/tty
                        T_FREQ=`echo "${RAW_FREQ}" | tr -d '\015'`
                        [ -z "${T_FREQ}" ] && T_FREQ="hours 1"

                        printf "Enter Optional Trail Clause (e.g. trail tr) or press Enter for all trails: "
                        read RAW_TTRAIL < /dev/tty
                        T_TRAIL=`echo "${RAW_TTRAIL}" | tr -d '\015'`

                        ADD_TSK_CMD="add PurgeExtTrails ${T_TRAIL} ${UCHK_CLAUSE} min ${T_KEEP} frequency ${T_FREQ}"
                        echo ""
                        echo ">>> PREVIEW: ${ADD_TSK_CMD}"
                        printf "Execute this PurgeExtTrails command now? [y/n]: "
                        read RAW_TADD < /dev/tty
                        CONFIRM_TADD=`echo "${RAW_TADD}" | tr -d '\015 \t '`
                        case "${CONFIRM_TADD}" in
                            [yY])
                                run_ogg_cmd STDOUT "${ADD_TSK_CMD}" "info all tasks"
                                ;;
                        esac
                        echo ""
                        ;;
                    3)
                        run_ogg_rest "GET" "/services/${DEPLOYMENT}/adminsrvr/v2/tasks/PurgeExtTrails"
                        printf "Use Checkpoints (usecheckpoints)? [y/n, Default: y]: "
                        read RAW_EUCHK < /dev/tty
                        E_UCHK=`echo "${RAW_EUCHK}" | tr -d '\015 \t '`
                        case "${E_UCHK}" in
                            [nN]) EUCHK_CLAUSE="nousecheckpoints" ;;
                            *)    EUCHK_CLAUSE="usecheckpoints" ;;
                        esac

                        printf "Enter New Keep Rule (e.g. hours 72, days 3, files 2): "
                        read RAW_EKEEP < /dev/tty
                        E_KEEP=`echo "${RAW_EKEEP}" | tr -d '\015'`

                        printf "Enter New Frequency (e.g. hours 1, minutes 30): "
                        read RAW_EFREQ < /dev/tty
                        E_FREQ=`echo "${RAW_EFREQ}" | tr -d '\015'`

                        printf "Enter Optional Trail Clause (e.g. trail tr) or press Enter: "
                        read RAW_ETRAIL < /dev/tty
                        E_TRAIL=`echo "${RAW_ETRAIL}" | tr -d '\015'`

                        ALT_TSK_CMD="alter PurgeExtTrails ${E_TRAIL} ${EUCHK_CLAUSE} min ${E_KEEP} frequency ${E_FREQ}"
                        echo ""
                        echo ">>> PREVIEW: ${ALT_TSK_CMD}"
                        printf "Alter PurgeExtTrails now? [y/n]: "
                        read RAW_TALT < /dev/tty
                        CONFIRM_TALT=`echo "${RAW_TALT}" | tr -d '\015 \t '`
                        case "${CONFIRM_TALT}" in
                            [yY])
                                run_ogg_cmd STDOUT "${ALT_TSK_CMD}" "info all tasks"
                                ;;
                        esac
                        echo ""
                        ;;
                    4)
                        run_ogg_rest "GET" "/services/${DEPLOYMENT}/adminsrvr/v2/tasks/PurgeExtTrails"
                        printf "Enter Optional Trail Parameter to Delete (or press Enter to delete global PurgeExtTrails): "
                        read RAW_DTRAIL < /dev/tty
                        D_TRAIL=`echo "${RAW_DTRAIL}" | tr -d '\015'`

                        echo ""
                        echo ">>> PREVIEW: delete PurgeExtTrails ${D_TRAIL}"
                        printf "Are you sure you want to delete this PurgeExtTrails rule? [y/n]: "
                        read RAW_TDEL < /dev/tty
                        CONFIRM_TDEL=`echo "${RAW_TDEL}" | tr -d '\015 \t '`
                        case "${CONFIRM_TDEL}" in
                            [yY])
                                run_ogg_cmd STDOUT "delete PurgeExtTrails ${D_TRAIL}" "info all tasks"
                                ;;
                        esac
                        echo ""
                        ;;
                    5)
                        echo ">>> 1. Querying Tasks via AdminClient (info all tasks)..."
                        run_ogg_cmd STDOUT "info all tasks"
                        echo ""
                        echo ">>> 2. Querying 23c REST API (/tasks/PurgeExtTrails) via Native AIX Perl..."
                        run_ogg_rest "GET" "/services/${DEPLOYMENT}/adminsrvr/v2/tasks/PurgeExtTrails"
                        echo ""
                        echo ">>> 3. Querying 23c REST API (/config/files/PurgeExtTrails) via Native AIX Perl..."
                        run_ogg_rest "GET" "/services/${DEPLOYMENT}/adminsrvr/v2/config/files/PurgeExtTrails"
                        echo ""
                        ;;
                    6)
                        break
                        ;;
                    *)
                        echo "Invalid selection."
                        ;;
                esac
            done
            ;;
        11)
            # ==================================================================
            # HEARTBEAT LAG CALCULATION + AWR TOP-3 SQL (DELETE/UPDATE) + EXCEL
            # ==================================================================
            echo "=========================================================================="
            echo " HEARTBEAT LAG CALCULATION & AWR TOP-3 DML ANALYSIS [${DEPLOYMENT}]"
            echo "=========================================================================="

            [ -z "${LAG_HB_TABLE}" ] && LAG_HB_TABLE="C##GGADMIN.HEARTBEAT_HISTORY"
            init_target_db_conn "Target PDB containing ${LAG_HB_TABLE} & AWR"
            if [ $? -ne 0 ]; then
                echo ""
                continue
            fi

            # 11c. Prompt for Start Time, End Time, Replicat, and Total Lag Threshold
            DEF_START_TS=`date +"%Y-%m-%d 00:00:00"`
            DEF_END_TS=`date +"%Y-%m-%d %H:%M:%S"`

            echo ""
            printf "Enter Start Time (US/Eastern) [YYYY-MM-DD or DD-MON-YYYY HH24:MI:SS, Default: %s]: " "${DEF_START_TS}"
            read RAW_ST < /dev/tty
            LAG_START_TS=`echo "${RAW_ST}" | tr -d '\015'`
            [ -z "${LAG_START_TS}" ] && LAG_START_TS="${DEF_START_TS}"

            printf "Enter End Time   (US/Eastern) [YYYY-MM-DD or DD-MON-YYYY HH24:MI:SS, Default: %s]: " "${DEF_END_TS}"
            read RAW_ET < /dev/tty
            LAG_END_TS=`echo "${RAW_ET}" | tr -d '\015'`
            [ -z "${LAG_END_TS}" ] && LAG_END_TS="${DEF_END_TS}"

            if [ -x "/usr/bin/perl" ]; then
                LAG_START_TS=`/usr/bin/perl "${WORKDIR}/normalize_ts.pl" "${LAG_START_TS}" "00:00:00"`
                LAG_END_TS=`/usr/bin/perl "${WORKDIR}/normalize_ts.pl" "${LAG_END_TS}" "23:59:59"`
            fi

            printf "Enter Replicat Name [e.g. REP01, RP_STAGE, REP01,REP02, or Enter for ALL]: "
            read RAW_LREP < /dev/tty
            LAG_REP_IN=`echo "${RAW_LREP}" | tr -d '\015 \011'`

            printf "Enter Minimum Total_Lag in seconds [Default: 1800]: "
            read RAW_LTH < /dev/tty
            LAG_THRESHOLD=`echo "${RAW_LTH}" | tr -d '\015 \011'`
            [ -z "${LAG_THRESHOLD}" ] && LAG_THRESHOLD="1800"

            echo "${LAG_THRESHOLD}" | grep -E '^[0-9]+(\.[0-9]+)?$' > /dev/null
            if [ $? -ne 0 ]; then
                echo "WARNING: Invalid numeric threshold [${LAG_THRESHOLD}]. Defaulting to 1800 seconds."
                LAG_THRESHOLD="1800"
            fi

            REP_WHERE_CLAUSE="AND 1=1"
            LAG_REP_LABEL="ALL"
            _LAG_REP_UP=`echo "${LAG_REP_IN}" | tr '[:lower:]' '[:upper:]'`
            if [ -n "${_LAG_REP_UP}" ] && [ "${_LAG_REP_UP}" != "ALL" ] && [ "${_LAG_REP_UP}" != "*" ]; then
                LAG_REP_LABEL="${_LAG_REP_UP}"
                case "${LAG_REP_LABEL}" in
                    *,*)
                        _IN_LIST=`echo "${LAG_REP_LABEL}" | sed "s/,/','/g"`
                        REP_WHERE_CLAUSE="AND TRIM(UPPER(Replicat)) IN ('${_IN_LIST}')"
                        ;;
                    *\**|*%*)
                        _LIKE_PAT=`echo "${LAG_REP_LABEL}" | tr '*' '%'`
                        REP_WHERE_CLAUSE="AND TRIM(UPPER(Replicat)) LIKE '${_LIKE_PAT}'"
                        ;;
                    *)
                        REP_WHERE_CLAUSE="AND TRIM(UPPER(Replicat)) = '${LAG_REP_LABEL}'"
                        ;;
                esac
            fi

            LAG_RUN_TS=`date +"%Y%m%d_%H%M%S"`
            LAG_SQL_FILE="${WORKDIR}/_lag_query_${LAG_RUN_TS}.sql"
            LAG_SPOOL_FILE="${LAG_REPORT_DIR}/lag_data_${LAG_RUN_TS}.psv"
            LAG_ALL_REPS_FILE="${LAG_REPORT_DIR}/lag_all_reps_${LAG_RUN_TS}.psv"
            LAG_BASE_SERIES_FILE="${LAG_REPORT_DIR}/lag_base_series_${LAG_RUN_TS}.psv"
            LAG_ERR_LOG="${WORKDIR}/_lag_sql_${LAG_RUN_TS}.log"
            LAG_AWR_SQL_FILE="${WORKDIR}/_lag_awr_${LAG_RUN_TS}.sql"
            LAG_AWR_SPOOL="${LAG_REPORT_DIR}/lag_awr_top3_${LAG_RUN_TS}.psv"
            LAG_AWR_ERR="${WORKDIR}/_lag_awr_${LAG_RUN_TS}.log"

            cat << EOF_SQL > "${LAG_SQL_FILE}"
WHENEVER OSERROR EXIT FAILURE
WHENEVER SQLERROR EXIT SQL.SQLCODE
SET ECHO OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 4000
SET TRIMSPOOL ON TAB OFF TERMOUT OFF COLSEP '|' NUMWIDTH 20
SET DEFINE OFF SQLBLANKLINES ON
CONNECT ${LAG_CONN_STR}
COLUMN Source_HB_Ts FORMAT A32
COLUMN Extract FORMAT A20
COLUMN Data_Pump FORMAT A32
COLUMN Replicat FORMAT A20
-- Query 1: Detailed heartbeat rows exceeding threshold
SPOOL ${LAG_SPOOL_FILE}
WITH date_sorted as (
    SELECT
         incoming_heartbeat_ts    Source_HB_Ts
        ,incoming_extract   Extract
        ,EXTRACT (DAY    FROM (incoming_extract_ts - incoming_heartbeat_ts))   * 24 * 60 * 60 +
         EXTRACT (HOUR   FROM (incoming_extract_ts - incoming_heartbeat_ts))        * 60 * 60 +
         EXTRACT (MINUTE FROM (incoming_extract_ts - incoming_heartbeat_ts))             * 60 +
         EXTRACT (SECOND FROM (incoming_extract_ts - incoming_heartbeat_ts)) Extract_Lag
        ,incoming_routing_path    Data_Pump
        ,CASE WHEN incoming_routing_ts IS NOT NULL AND incoming_extract_ts IS NOT NULL THEN
             EXTRACT (DAY    FROM (incoming_routing_ts - incoming_extract_ts))     * 24 * 60 * 60 +
             EXTRACT (HOUR   FROM (incoming_routing_ts - incoming_extract_ts))          * 60 * 60 +
             EXTRACT (MINUTE FROM (incoming_routing_ts - incoming_extract_ts))               * 60 +
             EXTRACT (SECOND FROM (incoming_routing_ts - incoming_extract_ts))
         ELSE 0 END AS Data_Pump_Read_Lag
        ,NVL(TRIM(incoming_replicat), '(UNKNOWN_REP)')    Replicat
        ,CASE WHEN incoming_replicat_ts IS NOT NULL THEN
             EXTRACT (DAY    FROM (incoming_replicat_ts - COALESCE(incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts)))    * 24 * 60 * 60 +
             EXTRACT (HOUR   FROM (incoming_replicat_ts - COALESCE(incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts)))         * 60 * 60 +
             EXTRACT (MINUTE FROM (incoming_replicat_ts - COALESCE(incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts)))              * 60 +
             EXTRACT (SECOND FROM (incoming_replicat_ts - COALESCE(incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts)))
         ELSE 0 END AS Replicat_Read_Lag
        ,EXTRACT (DAY    FROM (heartbeat_received_ts - COALESCE(incoming_replicat_ts, incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts)))  * 24 * 60 * 60 +
         EXTRACT (HOUR   FROM (heartbeat_received_ts - COALESCE(incoming_replicat_ts, incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts)))       * 60 * 60 +
         EXTRACT (MINUTE FROM (heartbeat_received_ts - COALESCE(incoming_replicat_ts, incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts)))            * 60 +
         EXTRACT (SECOND FROM (heartbeat_received_ts - COALESCE(incoming_replicat_ts, incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts))) Replicat_Apply_Lag
        ,EXTRACT (DAY    FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 24 * 60 * 60 +
         EXTRACT (HOUR   FROM (heartbeat_received_ts - incoming_heartbeat_ts))      * 60 * 60 +
         EXTRACT (MINUTE FROM (heartbeat_received_ts - incoming_heartbeat_ts))           * 60 +
         EXTRACT (SECOND FROM (heartbeat_received_ts - incoming_heartbeat_ts))  Total_Lag
        -- Substituting HEARTBEAT_RECEIVED_TS for the historical equivalent of HEARTBEAT_TIMESTAMP
        ,EXTRACT (DAY    FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 24 * 60 * 60 +
         EXTRACT (HOUR   FROM (heartbeat_received_ts - incoming_heartbeat_ts))      * 60 * 60 +
         EXTRACT (MINUTE FROM (heartbeat_received_ts - incoming_heartbeat_ts))           * 60 +
         EXTRACT (SECOND FROM (heartbeat_received_ts - incoming_heartbeat_ts))  System_Lag
    FROM ${LAG_HB_TABLE}
    -- Filter applied directly to the base table, converting Eastern Time window to UTC
    WHERE incoming_heartbeat_ts >= CAST(TO_TIMESTAMP_TZ('${LAG_START_TS} US/Eastern', 'YYYY-MM-DD HH24:MI:SS TZR') AT TIME ZONE 'UTC' AS TIMESTAMP)
      AND incoming_heartbeat_ts <= CAST(TO_TIMESTAMP_TZ('${LAG_END_TS} US/Eastern', 'YYYY-MM-DD HH24:MI:SS TZR') AT TIME ZONE 'UTC' AS TIMESTAMP)
)
SELECT TO_CHAR(
           FROM_TZ(CAST(Source_HB_Ts AS TIMESTAMP), 'UTC')
           AT TIME ZONE 'US/Eastern', 'DD-MON-YY HH24:MI:SSxFF'
       ) AS Source_HB_Ts
      ,Extract
      ,Extract_Lag
      ,Data_Pump
      ,Data_Pump_Read_Lag
      ,Replicat
      ,Replicat_Read_Lag
      ,Replicat_Apply_Lag
      ,Total_Lag
      ,System_Lag
FROM  date_sorted
WHERE total_lag > ${LAG_THRESHOLD}
  ${REP_WHERE_CLAUSE}
ORDER BY
      Replicat ASC
     ,date_sorted.Source_HB_Ts ASC;
SPOOL OFF
-- Query 2: Complete window-wide inventory of ALL Replicats (including healthy ones below threshold)
SPOOL ${LAG_ALL_REPS_FILE}
WITH date_sorted as (
    SELECT
         FROM_TZ(CAST(incoming_heartbeat_ts AS TIMESTAMP), 'UTC') AT TIME ZONE 'US/Eastern' AS Source_HB_EST
        ,NVL(TRIM(incoming_replicat), '(UNKNOWN_REP)') AS Replicat
        ,GREATEST(0,
            EXTRACT (DAY    FROM (incoming_extract_ts - incoming_heartbeat_ts))   * 86400 +
            EXTRACT (HOUR   FROM (incoming_extract_ts - incoming_heartbeat_ts))   * 3600 +
            EXTRACT (MINUTE FROM (incoming_extract_ts - incoming_heartbeat_ts))   * 60 +
            EXTRACT (SECOND FROM (incoming_extract_ts - incoming_heartbeat_ts))
         ) AS Extract_Lag
        ,GREATEST(0,
            CASE WHEN incoming_routing_ts IS NOT NULL AND incoming_extract_ts IS NOT NULL THEN
                EXTRACT (DAY    FROM (incoming_routing_ts - incoming_extract_ts)) * 86400 +
                EXTRACT (HOUR   FROM (incoming_routing_ts - incoming_extract_ts)) * 3600 +
                EXTRACT (MINUTE FROM (incoming_routing_ts - incoming_extract_ts)) * 60 +
                EXTRACT (SECOND FROM (incoming_routing_ts - incoming_extract_ts))
            ELSE 0 END
         ) AS Data_Pump_Read_Lag
        ,GREATEST(0,
            CASE WHEN incoming_replicat_ts IS NOT NULL THEN
                EXTRACT (DAY    FROM (incoming_replicat_ts - COALESCE(incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts))) * 86400 +
                EXTRACT (HOUR   FROM (incoming_replicat_ts - COALESCE(incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts))) * 3600 +
                EXTRACT (MINUTE FROM (incoming_replicat_ts - COALESCE(incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts))) * 60 +
                EXTRACT (SECOND FROM (incoming_replicat_ts - COALESCE(incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts)))
            ELSE 0 END
         ) AS Replicat_Read_Lag
        ,GREATEST(0,
            EXTRACT (DAY    FROM (heartbeat_received_ts - COALESCE(incoming_replicat_ts, incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts))) * 86400 +
            EXTRACT (HOUR   FROM (heartbeat_received_ts - COALESCE(incoming_replicat_ts, incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts))) * 3600 +
            EXTRACT (MINUTE FROM (heartbeat_received_ts - COALESCE(incoming_replicat_ts, incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts))) * 60 +
            EXTRACT (SECOND FROM (heartbeat_received_ts - COALESCE(incoming_replicat_ts, incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts)))
         ) AS Replicat_Apply_Lag
        ,GREATEST(0,
            EXTRACT (DAY    FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 86400 +
            EXTRACT (HOUR   FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 3600 +
            EXTRACT (MINUTE FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 60 +
            EXTRACT (SECOND FROM (heartbeat_received_ts - incoming_heartbeat_ts))
         ) AS Total_Lag
    FROM ${LAG_HB_TABLE}
    WHERE incoming_heartbeat_ts >= CAST(TO_TIMESTAMP_TZ('${LAG_START_TS} US/Eastern', 'YYYY-MM-DD HH24:MI:SS TZR') AT TIME ZONE 'UTC' AS TIMESTAMP)
      AND incoming_heartbeat_ts <= CAST(TO_TIMESTAMP_TZ('${LAG_END_TS} US/Eastern', 'YYYY-MM-DD HH24:MI:SS TZR') AT TIME ZONE 'UTC' AS TIMESTAMP)
)
SELECT TRIM(UPPER(Replicat)) || '|' ||
       COUNT(*) || '|' ||
       SUM(CASE WHEN Total_Lag > ${LAG_THRESHOLD} THEN 1 ELSE 0 END) || '|' ||
       ROUND(AVG(Total_Lag), 2) || '|' ||
       ROUND(MAX(Total_Lag), 2) || '|' ||
       ROUND(MAX(Extract_Lag), 2) || '|' ||
       ROUND(MAX(Data_Pump_Read_Lag), 2) || '|' ||
       ROUND(MAX(Data_Pump_Read_Lag + Replicat_Read_Lag + Replicat_Apply_Lag), 2) || '|' ||
       TO_CHAR(MAX(Source_HB_EST) KEEP (DENSE_RANK LAST ORDER BY Total_Lag), 'DD-MON-YY HH24:MI:SS')
FROM date_sorted
WHERE 1=1
  ${REP_WHERE_CLAUSE}
GROUP BY TRIM(UPPER(Replicat))
ORDER BY TRIM(UPPER(Replicat)) ASC;
SPOOL OFF
-- Query 3: Lightweight hourly max baseline time-series for ALL Replicats (powers full multi-replicat Excel charts)
SPOOL ${LAG_BASE_SERIES_FILE}
WITH date_sorted as (
    SELECT
         TRUNC(CAST(FROM_TZ(CAST(incoming_heartbeat_ts AS TIMESTAMP), 'UTC') AT TIME ZONE 'US/Eastern' AS DATE), 'HH24') AS Hr_EST
        ,NVL(TRIM(incoming_replicat), '(UNKNOWN_REP)') AS Replicat
        ,GREATEST(0,
            EXTRACT (DAY    FROM (incoming_extract_ts - incoming_heartbeat_ts))   * 86400 +
            EXTRACT (HOUR   FROM (incoming_extract_ts - incoming_heartbeat_ts))   * 3600 +
            EXTRACT (MINUTE FROM (incoming_extract_ts - incoming_heartbeat_ts))   * 60 +
            EXTRACT (SECOND FROM (incoming_extract_ts - incoming_heartbeat_ts))
         ) AS Extract_Lag
        ,GREATEST(0,
            CASE WHEN incoming_routing_ts IS NOT NULL AND incoming_extract_ts IS NOT NULL THEN
                EXTRACT (DAY    FROM (incoming_routing_ts - incoming_extract_ts)) * 86400 +
                EXTRACT (HOUR   FROM (incoming_routing_ts - incoming_extract_ts)) * 3600 +
                EXTRACT (MINUTE FROM (incoming_routing_ts - incoming_extract_ts)) * 60 +
                EXTRACT (SECOND FROM (incoming_routing_ts - incoming_extract_ts))
            ELSE 0 END
         ) AS Data_Pump_Read_Lag
        ,GREATEST(0,
            CASE WHEN incoming_replicat_ts IS NOT NULL THEN
                EXTRACT (DAY    FROM (incoming_replicat_ts - COALESCE(incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts))) * 86400 +
                EXTRACT (HOUR   FROM (incoming_replicat_ts - COALESCE(incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts))) * 3600 +
                EXTRACT (MINUTE FROM (incoming_replicat_ts - COALESCE(incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts))) * 60 +
                EXTRACT (SECOND FROM (incoming_replicat_ts - COALESCE(incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts)))
            ELSE 0 END
         ) AS Replicat_Read_Lag
        ,GREATEST(0,
            EXTRACT (DAY    FROM (heartbeat_received_ts - COALESCE(incoming_replicat_ts, incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts))) * 86400 +
            EXTRACT (HOUR   FROM (heartbeat_received_ts - COALESCE(incoming_replicat_ts, incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts))) * 3600 +
            EXTRACT (MINUTE FROM (heartbeat_received_ts - COALESCE(incoming_replicat_ts, incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts))) * 60 +
            EXTRACT (SECOND FROM (heartbeat_received_ts - COALESCE(incoming_replicat_ts, incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts)))
         ) AS Replicat_Apply_Lag
        ,GREATEST(0,
            EXTRACT (DAY    FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 86400 +
            EXTRACT (HOUR   FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 3600 +
            EXTRACT (MINUTE FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 60 +
            EXTRACT (SECOND FROM (heartbeat_received_ts - incoming_heartbeat_ts))
         ) AS Total_Lag
    FROM ${LAG_HB_TABLE}
    WHERE incoming_heartbeat_ts >= CAST(TO_TIMESTAMP_TZ('${LAG_START_TS} US/Eastern', 'YYYY-MM-DD HH24:MI:SS TZR') AT TIME ZONE 'UTC' AS TIMESTAMP)
      AND incoming_heartbeat_ts <= CAST(TO_TIMESTAMP_TZ('${LAG_END_TS} US/Eastern', 'YYYY-MM-DD HH24:MI:SS TZR') AT TIME ZONE 'UTC' AS TIMESTAMP)
)
SELECT TO_CHAR(Hr_EST, 'YYYY-MM-DD HH24:MI:SS') || '|' ||
       TRIM(UPPER(Replicat)) || '|' ||
       ROUND(MAX(Total_Lag), 2) || '|' ||
       ROUND(MAX(Data_Pump_Read_Lag + Replicat_Read_Lag + Replicat_Apply_Lag), 2) || '|' ||
       ROUND(MAX(Extract_Lag), 2) || '|' ||
       ROUND(MAX(Data_Pump_Read_Lag), 2) || '|' ||
       ROUND(MAX(Replicat_Read_Lag), 2) || '|' ||
       ROUND(MAX(Replicat_Apply_Lag), 2) || '|' ||
       COUNT(*)
FROM date_sorted
WHERE 1=1
  ${REP_WHERE_CLAUSE}
GROUP BY Hr_EST, TRIM(UPPER(Replicat))
ORDER BY TRIM(UPPER(Replicat)) ASC, Hr_EST ASC;
SPOOL OFF
EXIT
EOF_SQL
            chmod 600 "${LAG_SQL_FILE}"

            echo ""
            echo ">>> Querying ${LAG_HB_TABLE}..."
            echo "    Window (US/Eastern) : ${LAG_START_TS}  to  ${LAG_END_TS}"
            echo "    Replicat Filter     : ${LAG_REP_LABEL}"
            echo "    Total_Lag Threshold : > ${LAG_THRESHOLD} seconds"

            "${SQLPLUS_BIN}" -s /nolog @"${LAG_SQL_FILE}" > "${LAG_ERR_LOG}" 2>&1
            SQL_RC=$?
            rm -f "${LAG_SQL_FILE}"

            grep -E "ORA-|SP2-" "${LAG_ERR_LOG}" "${LAG_SPOOL_FILE}" "${LAG_ALL_REPS_FILE}" 2>/dev/null > "${WORKDIR}/_lag_ora_err.tmp"
            if [ ${SQL_RC} -ne 0 ] || [ -s "${WORKDIR}/_lag_ora_err.tmp" ]; then
                echo ">>> STATUS: UNSUCCESSFUL (SQL*Plus Error)"
                cat "${LAG_ERR_LOG}"
                [ -s "${LAG_SPOOL_FILE}" ] && grep -E "ORA-|SP2-" "${LAG_SPOOL_FILE}"
                echo ""
                continue
            fi

            awk 'NF > 0 && /\|/' "${LAG_SPOOL_FILE}" > "${LAG_SPOOL_FILE}.clean"
            mv "${LAG_SPOOL_FILE}.clean" "${LAG_SPOOL_FILE}"
            awk 'NF > 0 && /\|/' "${LAG_ALL_REPS_FILE}" > "${LAG_ALL_REPS_FILE}.clean"
            mv "${LAG_ALL_REPS_FILE}.clean" "${LAG_ALL_REPS_FILE}"
            awk 'NF > 0 && /\|/' "${LAG_BASE_SERIES_FILE}" > "${LAG_BASE_SERIES_FILE}.clean"
            mv "${LAG_BASE_SERIES_FILE}.clean" "${LAG_BASE_SERIES_FILE}"

            LAG_ROW_COUNT=`wc -l < "${LAG_SPOOL_FILE}" | tr -d ' \t'`
            LAG_ALL_REP_CNT=`wc -l < "${LAG_ALL_REPS_FILE}" | tr -d ' \t'`
            LAG_EXC_REP_CNT=`awk -F'|' '$3+0 > 0 {c++} END {print c+0}' "${LAG_ALL_REPS_FILE}"`

            echo ""
            if [ "${LAG_ALL_REP_CNT}" -eq 0 ]; then
                echo ">>> RESULT: 0 heartbeat records found in ${LAG_HB_TABLE} for this window & filter [${LAG_REP_LABEL}]."
                echo ""
                continue
            fi

            echo ">>> ALL REPLICATS IN WINDOW (${LAG_ALL_REP_CNT} Replicat(s) found in ${LAG_HB_TABLE} | ${LAG_EXC_REP_CNT} exceeded > ${LAG_THRESHOLD}s):"
            awk -F'|' -v red="${C_RED}" -v grn="${C_GRN}" -v rst="${C_RST}" -v thr="${LAG_THRESHOLD}" '
                BEGIN {
                    printf "    %-14s %9s %9s %10s %10s %10s %10s  %-18s  %s\n", "REPLICAT", "HB_ROWS", "SPIKES", "AVG_TOT(s)", "MAX_TOT(s)", "MAX_EXT(s)", "MAX_REP(s)", "PEAK_TS (EST)", "STATUS"
                    printf "    %-14s %9s %9s %10s %10s %10s %10s  %-18s  %s\n", "--------------", "---------", "---------", "----------", "----------", "----------", "----------", "------------------", "---------------------"
                }
                {
                    if (($3+0) > 0) {
                        printf "%s  ! %-14s %9d %9d %10.2f %10.2f %10.2f %10.2f  %-18s  EXCEEDED (>%ss)%s\n", red, substr($1,1,14), $2+0, $3+0, $4+0, $5+0, $6+0, $8+0, substr($9,1,18), thr, rst
                    } else {
                        printf "    %-14s %9d %9d %10.2f %10.2f %10.2f %10.2f  %-18s  %sHEALTHY (<=%ss)%s\n", substr($1,1,14), $2+0, $3+0, $4+0, $5+0, $6+0, $8+0, substr($9,1,18), grn, thr, rst
                    }
                }
            ' "${LAG_ALL_REPS_FILE}"
            echo ""

            # Cross-check against AdminClient deployment replicats when ALL is selected (warns if PDB only has subset)
            if [ "${LAG_REP_LABEL}" = "ALL" ]; then
                run_ogg_cmd "${WORKDIR}/_lag_dep_reps.log" "info all"
                grep -E "^REPLICAT " "${WORKDIR}/_lag_dep_reps.log" | awk '{print toupper($3)}' | awk '!seen[$0]++' > "${WORKDIR}/_dep_rep_names.tmp"
                if [ -s "${WORKDIR}/_dep_rep_names.tmp" ]; then
                    _MISS_REPS=`awk -F'|' 'NR==FNR { seen[toupper($1)]=1; next } { if (!seen[toupper($1)]) out = (out=="" ? $1 : out ", " $1) } END { print out }' "${LAG_ALL_REPS_FILE}" "${WORKDIR}/_dep_rep_names.tmp"`
                    if [ -n "${_MISS_REPS}" ]; then
                        print_warn "Note: Deployment [${DEPLOYMENT}] has additional Replicat(s) with 0 rows in ${LAG_HB_TABLE} on [${DB_VFY_CON:-connected PDB}] for this date range: ${_MISS_REPS}"
                        echo "    (Those Replicats either target a different PDB or did not write heartbeats in this window.)"
                        echo ""
                    fi
                fi
            fi

            if [ "${LAG_ROW_COUNT}" -eq 0 ]; then
                echo ">>> RESULT: 0 heartbeat records exceeded Total_Lag > ${LAG_THRESHOLD} seconds (all ${LAG_ALL_REP_CNT} Replicat(s) stayed healthy)."
                echo "    (You can still export all ${LAG_ALL_REP_CNT} Replicat(s) baseline timelines to Excel below.)"
            else
                echo ">>> RESULT: Found ${LAG_ROW_COUNT} heartbeat record(s) across ${LAG_EXC_REP_CNT}/${LAG_ALL_REP_CNT} Replicat(s) with Total_Lag > ${LAG_THRESHOLD} seconds."
                echo ">>> Checking Replicat report(s), rolled reports, ggserr.log & Admin Server logs for ABEND/Outage vs. Big Transaction..."
            fi

            # 11d-pre. Auto-discover deployment Var Home from Service Manager Details (+ local fallback)
            resolve_deployment_paths
            _LAG_RPT_DIR=""
            _LAG_LOG_DIR=""
            _LAG_GGSERR=""
            for _BASE in "${DEP_VAR_HOME}" "${OGG_DEPLOY_HOME}" "${OGG_VAR_HOME}" \
                         "/u01/app/ogg/deployments/${DEPLOYMENT}" \
                         "/u01/app/goldengate/deployments/${DEPLOYMENT}" \
                         "/u01/app/goldengate/deploy/${DEPLOYMENT}" \
                         "/u01/app/goldengate/${DEPLOYMENT}" \
                         "/u01/app/oracle/ogg/deployments/${DEPLOYMENT}"; do
                [ -z "${_BASE}" ] && continue
                if [ -z "${_LAG_RPT_DIR}" ]; then
                    [ -d "${_BASE}/lib/report" ] && _LAG_RPT_DIR="${_BASE}/lib/report"
                    [ -d "${_BASE}/var/lib/report" ] && _LAG_RPT_DIR="${_BASE}/var/lib/report"
                    [ -d "${_BASE}/dirrpt" ] && _LAG_RPT_DIR="${_BASE}/dirrpt"
                fi
                if [ -z "${_LAG_LOG_DIR}" ]; then
                    [ -d "${_BASE}/log" ] && _LAG_LOG_DIR="${_BASE}/log"
                    [ -d "${_BASE}/var/log" ] && _LAG_LOG_DIR="${_BASE}/var/log"
                fi
                if [ -z "${_LAG_GGSERR}" ]; then
                    [ -f "${_BASE}/log/ggserr.log" ] && _LAG_GGSERR="${_BASE}/log/ggserr.log"
                    [ -f "${_BASE}/var/log/ggserr.log" ] && _LAG_GGSERR="${_BASE}/var/log/ggserr.log"
                    [ -f "${_BASE}/ggserr.log" ] && _LAG_GGSERR="${_BASE}/ggserr.log"
                fi
            done

            LAG_EP_FILE="${LAG_REPORT_DIR}/lag_episodes_${LAG_RUN_TS}.psv"
            LAG_EP_NOTES="${WORKDIR}/_awr_ep_notes_${LAG_RUN_TS}.psv"
            LAG_ABEND_FILE="${LAG_REPORT_DIR}/lag_abends_${LAG_RUN_TS}.psv"
            cat /dev/null > "${LAG_EP_FILE}"
            cat /dev/null > "${LAG_AWR_SPOOL}"
            cat /dev/null > "${LAG_EP_NOTES}"
            cat /dev/null > "${LAG_ABEND_FILE}"

            _REST_LOG_DIR="${WORKDIR}/rest_logs_${LAG_RUN_TS}"
            _REM_LOG_DIR="${WORKDIR}/remote_logs_${LAG_RUN_TS}"
            mkdir -p "${_REST_LOG_DIR}"
            _TOT_REST_RPTS=0
            _GOT_REST_MSGS=0
            _TOT_LOC_FILES=0
            _TOT_REM_FILES=0

            if [ "${LAG_ROW_COUNT}" -gt 0 ] && [ -x "/usr/bin/perl" ]; then
                # Discover unique Replicats in lag dataset; check AdminClient info/report + REST + Remote SSH (if not local) + local logs
                awk -F'|' 'NF >= 6 { r=$6; gsub(/^[ \t]+|[ \t]+$/, "", r); if (r != "" && !seen[r]++) print r }' "${LAG_SPOOL_FILE}" > "${WORKDIR}/_lag_reps.tmp"

                # If discovered deployment Var Home is NOT on this local host, offer ONE SSH fetch from remote OGG server
                if [ -z "${_LAG_RPT_DIR}" ] && [ -z "${_LAG_LOG_DIR}" ] && [ -s "${WORKDIR}/_lag_reps.tmp" ]; then
                    _ALL_LAG_REPS_CSV=`tr '\n' ',' < "${WORKDIR}/_lag_reps.tmp" | sed 's/,$//'`
                    fetch_remote_ogg_logs "${_ALL_LAG_REPS_CSV}" "${_REM_LOG_DIR}" "AUTO"
                    if [ "${REMOTE_FETCH_RC}" -eq 0 ]; then
                        _LAG_RPT_DIR="${REMOTE_RPT_STAGE}"
                        _LAG_LOG_DIR="${REMOTE_LOG_STAGE}"
                        [ -f "${REMOTE_LOG_STAGE}/ggserr.log" ] && _LAG_GGSERR="${REMOTE_LOG_STAGE}/ggserr.log"
                        _TOT_REM_FILES=`expr ${REMOTE_RPT_CNT} + ${REMOTE_ADMIN_CNT} + ${REMOTE_GGSERR_CNT}`
                    fi
                fi
                while read _CHK_R; do
                    [ -z "${_CHK_R}" ] && continue
                    _RPT_RAW="${WORKDIR}/_rpt_${_CHK_R}_${LAG_RUN_TS}.raw"
                    _INF_RAW="${WORKDIR}/_inf_${_CHK_R}_${LAG_RUN_TS}.raw"
                    run_ogg_cmd "${_INF_RAW}" "info replicat ${_CHK_R} detail"
                    run_ogg_cmd "${_RPT_RAW}" "view report ${_CHK_R}"

                    # FIX #1: Fetch rolled reports (e.g. REP010.rpt, REP011.rpt) & deployment /messages over OGG REST API
                    _REST_RES=`/usr/bin/perl "${WORKDIR}/ogg_fetch_logs.pl" \
                        "${OGG_URL}" "${DEPLOYMENT}" "${OGG_USER}" "${OGG_PASS}" "${_CHK_R}" "${_REST_LOG_DIR}" 2>/dev/null`
                    _RC_RPTS=`echo "${_REST_RES}" | awk -F'|' '{print $2+0}'`
                    _RC_MSGS=`echo "${_REST_RES}" | awk -F'|' '{print $3+0}'`
                    _RC_LIST=`echo "${_REST_RES}" | awk -F'|' '{print $4}'`
                    _TOT_REST_RPTS=`expr ${_TOT_REST_RPTS} + ${_RC_RPTS}`
                    [ "${_RC_MSGS}" -gt 0 ] && _GOT_REST_MSGS=1

                    _SCAN_ARGS=""
                    [ -s "${_INF_RAW}" ] && _SCAN_ARGS="${_SCAN_ARGS} ${_INF_RAW}"
                    [ -s "${_RPT_RAW}" ] && _SCAN_ARGS="${_SCAN_ARGS} ${_RPT_RAW}"
                    if [ -n "${_RC_LIST}" ]; then
                        _OLD_IFS_R="${IFS}"
                        IFS=','
                        for _REST_F in ${_RC_LIST}; do
                            [ -s "${_REST_F}" ] && _SCAN_ARGS="${_SCAN_ARGS} ${_REST_F}"
                        done
                        IFS="${_OLD_IFS_R}"
                    fi
                    if [ -n "${_LAG_RPT_DIR}" ] && [ -d "${_LAG_RPT_DIR}" ]; then
                        for _RF in "${_LAG_RPT_DIR}/${_CHK_R}"*.rpt "${_LAG_RPT_DIR}/`echo ${_CHK_R} | tr '[:upper:]' '[:lower:]'`"*.rpt; do
                            if [ -f "${_RF}" ]; then
                                _SCAN_ARGS="${_SCAN_ARGS} ${_RF}"
                                _TOT_LOC_FILES=`expr ${_TOT_LOC_FILES} + 1`
                            fi
                        done
                    fi
                    if [ -n "${_LAG_GGSERR}" ] && [ -f "${_LAG_GGSERR}" ]; then
                        _SCAN_ARGS="${_SCAN_ARGS} ${_LAG_GGSERR}"
                        _TOT_LOC_FILES=`expr ${_TOT_LOC_FILES} + 1`
                    fi
                    if [ -n "${_LAG_LOG_DIR}" ] && [ -d "${_LAG_LOG_DIR}" ]; then
                        for _AF in "${_LAG_LOG_DIR}"/adminsrvr*.log; do
                            if [ -f "${_AF}" ]; then
                                _SCAN_ARGS="${_SCAN_ARGS} ${_AF}"
                                _TOT_LOC_FILES=`expr ${_TOT_LOC_FILES} + 1`
                            fi
                        done
                    fi
                    if [ -n "${_SCAN_ARGS}" ]; then
                        /usr/bin/perl "${WORKDIR}/detect_abend_events.pl" "${_CHK_R}" ${_SCAN_ARGS} >> "${LAG_ABEND_FILE}"
                    fi
                done < "${WORKDIR}/_lag_reps.tmp"

                /usr/bin/perl "${WORKDIR}/detect_lag_episodes.pl" "${LAG_SPOOL_FILE}" "${LAG_ABEND_FILE}" > "${LAG_EP_FILE}"
            fi
            LAG_EP_COUNT=`wc -l < "${LAG_EP_FILE}" | tr -d ' \t'`
            LAG_AB_COUNT=`wc -l < "${LAG_ABEND_FILE}" | tr -d ' \t'`

            # FIX #5: Transparent ABEND Log Scan Status (never fail silently!)
            _MSG_YN="No"
            [ "${_GOT_REST_MSGS}" -eq 1 ] && _MSG_YN="Yes"
            echo "    ABEND Log Scan      : REST Rolled Reports=${_TOT_REST_RPTS} | REST /messages=${_MSG_YN} | Remote SSH Files=${_TOT_REM_FILES} | Local Files=${_TOT_LOC_FILES} | Parsed ABEND/Restart Events=${LAG_AB_COUNT}"
            if [ "${LAG_AB_COUNT}" -eq 0 ]; then
                echo "    [INFO]   No ABEND/Restart entries found in OGG logs/reports (strict log-only ABEND check)."
                echo "             Replicat lag episodes will be attributed to Active DML / Heavy Transaction via Target ASH/AWR."
            fi

            # ==================================================================
            # UPFRONT RED FLAG BANNER (SHOWN FIRST BEFORE ANY STATS!)
            # ==================================================================
            if [ "${LAG_EP_COUNT}" -gt 0 ]; then
                echo ""
                print_alert_banner "!!! RED FLAG - LAG ROOT CAUSE VERDICT (ABEND vs. BIG TRANSACTION) !!!"
                awk -F'|' -v red="${C_RED}" -v bg="${C_RED_BG}" -v rst="${C_RST}" 'NF >= 15 {
                    lbl=$1; win=$4 " -> " $5; pk=$6; hms=$7; clbl=$8; st=$11; cn=$12; pct=$13; info=$16
                    ab_s=$17; ab_e=$18; ab_d=$19; pwin=$20
                    if (st == "REPLICAT_ABEND") {
                        printf "  %s [RED FLAG: REPLICAT ABEND / OUTAGE - NOT A BIG TRANSACTION] %s\n", bg, rst
                        printf "    Event %s | Replicat: %s | Peak Processing Lag: %ss (%s)\n", lbl, cn, pk, hms
                        if (ab_s != "") printf "    ABEND Start (EST) : %s  -->  Started (EST): %s  (Downtime: %s - NOT LAG)\n", ab_s, ab_e, ab_d
                        if (pwin != "") printf "    Processing Window : %s EST (Lag reported ONLY after Replicat started)\n", pwin
                        printf "    Detail            : %s\n", info
                    } else if (st == "REPLICAT_ABEND_SUSPECT") {
                        printf "  %s [RED FLAG: PROBABLE REPLICAT ABEND / OUTAGE - NOT A BIG TRANSACTION] %s\n", bg, rst
                        printf "    Event %s | Replicat: %s | Peak Processing Lag: %ss (%s)\n", lbl, cn, pk, hms
                        if (ab_s != "") printf "    Inferred ABEND    : %s  -->  Restart (EST): %s  (Downtime: ~%s - NOT LAG)\n", ab_s, ab_e, ab_d
                        if (pwin != "") printf "    Processing Window : %s EST (Lag reported ONLY after Replicat started)\n", pwin
                        printf "    Detail            : %s\n", info
                    } else if (st == "EXTRACT") {
                        printf "  %s [RED FLAG: SOURCE EXTRACT LAG - NOT A TARGET REPLICAT ISSUE] %s\n", bg, rst
                        printf "    Event %s (%s) | Extract: %s (%s%% share) | Peak: %ss (%s)\n", lbl, win, cn, pct, pk, hms
                    } else if (st == "DATAPUMP") {
                        printf "  %s [RED FLAG: DATAPUMP / ROUTING LAG - NOT A TARGET REPLICAT ISSUE] %s\n", bg, rst
                        printf "    Event %s (%s) | DataPump: %s (%s%% share) | Peak: %ss (%s)\n", lbl, win, cn, pct, pk, hms
                    } else {
                        printf "  %s [RED FLAG: BIG TRANSACTION / HEAVY DML ON REPLICAT] %s\n", bg, rst
                        printf "    Event %s (%s) | Replicat: %s (%s%% share) | Peak: %ss (%s)\n", lbl, win, cn, pct, pk, hms
                        printf "    Reason: Active Replicat apply lag (no ABEND/outage detected). Inspect Target AWR Top-3 DML below.\n"
                    }
                    printf "  ------------------------------------------------------------------------\n"
                }' "${LAG_EP_FILE}"
                echo "=========================================================================="
                echo ""
            fi

            if [ "${LAG_ROW_COUNT}" -gt 0 ]; then
                echo ">>> LAG SUMMARY BY RESPONSIBLE COMPONENT (EXCEEDING > ${LAG_THRESHOLD}s ONLY):"
                awk -f "${WORKDIR}/lag_summary.awk" "${LAG_SPOOL_FILE}"
                echo ""
            fi

            if [ "${LAG_EP_COUNT}" -gt 0 ]; then
                echo ">>> Detected ${LAG_EP_COUNT} Lag Event(s). Evaluating Root-Cause Component & Target ASH-First / AWR-Fallback Top-3 DML (DELETE & UPDATE Only)..."
                LAG_ASH_SQL_FILE="${WORKDIR}/_lag_ash_${LAG_RUN_TS}.sql"
                LAG_ASH_RAW="${WORKDIR}/_lag_ash_raw_${LAG_RUN_TS}.psv"
                LAG_ASH_ERR="${WORKDIR}/_lag_ash_${LAG_RUN_TS}.log"
                LAG_AWR_RAW="${WORKDIR}/_lag_awr_raw_${LAG_RUN_TS}.psv"
                cat /dev/null > "${LAG_ASH_RAW}"
                cat /dev/null > "${LAG_AWR_RAW}"

                cat << EOF_ASH_HDR > "${LAG_ASH_SQL_FILE}"
WHENEVER OSERROR EXIT FAILURE
WHENEVER SQLERROR CONTINUE
SET ECHO OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 4000
SET TRIMSPOOL ON TAB OFF TERMOUT OFF COLSEP '|' NUMWIDTH 20 LONG 4000
SET DEFINE OFF SQLBLANKLINES ON
CONNECT ${LAG_CONN_STR}
SPOOL ${LAG_ASH_RAW}
EOF_ASH_HDR

                _REP_AWR_CNT=0
                _OLD_IFS="${IFS}"
                IFS='|'
                while read _EP_LBL _EP_ST_ISO _EP_EN_ISO _EP_ST_CMP _EP_EN_CMP _EP_PK_S _EP_PK_HMS _EP_CLBL _EP_SPAN _EP_CNT _EP_STAGE _EP_CNAME _EP_PCT _EP_MEXT _EP_MREP _EP_ABINFO _EP_AB_S _EP_AB_E _EP_AB_D _EP_PWIN _EP_APPLY_EN_ISO; do
                    [ -z "${_EP_LBL}" ] && continue
                    [ -z "${_EP_APPLY_EN_ISO}" ] && _EP_APPLY_EN_ISO="${_EP_EN_ISO}"
                    if [ "${_EP_STAGE}" = "EXTRACT" ]; then
                        echo "EP_NOTE|${_EP_LBL}|Caused by Source Extract (${_EP_CNAME}) - ${_EP_PCT}% of Total Lag (Max Extract: ${_EP_MEXT}s vs Max Replicat: ${_EP_MREP}s). Target Replicat was NOT responsible; check Source DB AWR / Extract report." >> "${LAG_EP_NOTES}"
                        continue
                    elif [ "${_EP_STAGE}" = "DATAPUMP" ]; then
                        echo "EP_NOTE|${_EP_LBL}|Caused by Data Pump / Routing (${_EP_CNAME}) - ${_EP_PCT}% of Total Lag. Target Replicat was NOT responsible; check Distribution Service / network." >> "${LAG_EP_NOTES}"
                        continue
                    elif [ "${_EP_STAGE}" = "REPLICAT_ABEND" ]; then
                        echo "EP_NOTE|${_EP_LBL}|${_EP_ABINFO}" >> "${LAG_EP_NOTES}"
                        continue
                    fi
                    _REP_AWR_CNT=`expr ${_REP_AWR_CNT} + 1`
                    cat << EOF_ASH_EP >> "${LAG_ASH_SQL_FILE}"
WITH awr_snaps AS (
    SELECT s.dbid, s.instance_number, s.snap_id
    FROM dba_hist_snapshot s
    WHERE s.end_interval_time   >= TO_TIMESTAMP('${_EP_ST_ISO}', 'YYYY-MM-DD HH24:MI:SS')
      AND s.begin_interval_time <= TO_TIMESTAMP('${_EP_APPLY_EN_ISO}', 'YYYY-MM-DD HH24:MI:SS')
      AND s.dbid = (
          SELECT dbid
          FROM (
              SELECT dbid FROM dba_hist_snapshot
              WHERE end_interval_time   >= TO_TIMESTAMP('${_EP_ST_ISO}', 'YYYY-MM-DD HH24:MI:SS')
                AND begin_interval_time <= TO_TIMESTAMP('${_EP_APPLY_EN_ISO}', 'YYYY-MM-DD HH24:MI:SS')
              ORDER BY snap_id DESC
          ) WHERE ROWNUM = 1
      )
),
ash_raw AS (
    SELECT
          h.dbid
         ,h.sql_id
         ,t.command_type
         ,CASE WHEN UPPER(NVL(h.module,' '))    LIKE '%OGG$' || UPPER('${_EP_CNAME}') || '%'
                 OR UPPER(NVL(h.action,' '))    LIKE '%OGG$' || UPPER('${_EP_CNAME}') || '%'
                 OR UPPER(NVL(h.module,' '))    LIKE '%' || UPPER('${_EP_CNAME}') || '%'
                 OR UPPER(NVL(h.action,' '))    LIKE '%' || UPPER('${_EP_CNAME}') || '%'
                 OR UPPER(NVL(h.client_id,' ')) LIKE '%' || UPPER('${_EP_CNAME}') || '%'
               THEN 1 ELSE 2 END AS match_tier
         ,NVL(h.action, NVL(h.module, NVL(h.program, '-'))) AS sess_tag
         ,NULLIF(h.current_obj#, -1) AS cur_obj_id
         ,REPLACE(REPLACE(REPLACE(SUBSTR(DBMS_LOB.SUBSTR(t.sql_text, 500, 1), 1, 360), CHR(10), ' '), CHR(13), ' '), '|', ' ') AS sql_snippet
    FROM dba_hist_active_sess_history h
    JOIN awr_snaps sn
      ON sn.dbid = h.dbid
     AND sn.instance_number = h.instance_number
     AND sn.snap_id = h.snap_id
    JOIN dba_hist_sqltext t
      ON t.dbid = h.dbid
     AND t.sql_id = h.sql_id
    WHERE h.sample_time >= TO_TIMESTAMP('${_EP_ST_ISO}', 'YYYY-MM-DD HH24:MI:SS')
      AND h.sample_time <= TO_TIMESTAMP('${_EP_APPLY_EN_ISO}', 'YYYY-MM-DD HH24:MI:SS')
      AND h.sql_id IS NOT NULL
      AND t.command_type IN (6, 7)
      AND UPPER(DBMS_LOB.SUBSTR(t.sql_text, 400, 1)) NOT LIKE '%HEARTBEAT%'
      AND UPPER(DBMS_LOB.SUBSTR(t.sql_text, 400, 1)) NOT LIKE '%GG_HB%'
      AND UPPER(DBMS_LOB.SUBSTR(t.sql_text, 400, 1)) NOT LIKE '%GG_LAG%'
      AND UPPER(DBMS_LOB.SUBSTR(t.sql_text, 400, 1)) NOT LIKE '%GG_CHKPT%'
      AND UPPER(DBMS_LOB.SUBSTR(t.sql_text, 400, 1)) NOT LIKE '%CHKPT%'
      AND (
             UPPER(NVL(h.module,' '))    LIKE '%OGG$' || UPPER('${_EP_CNAME}') || '%'
          OR UPPER(NVL(h.action,' '))    LIKE '%OGG$' || UPPER('${_EP_CNAME}') || '%'
          OR UPPER(NVL(h.module,' '))    LIKE '%' || UPPER('${_EP_CNAME}') || '%'
          OR UPPER(NVL(h.action,' '))    LIKE '%' || UPPER('${_EP_CNAME}') || '%'
          OR UPPER(NVL(h.client_id,' ')) LIKE '%' || UPPER('${_EP_CNAME}') || '%'
          OR UPPER(NVL(h.program,' '))   LIKE '%(AS%'
          OR UPPER(NVL(h.program,' '))   LIKE '%(AP%'
          OR UPPER(NVL(h.module,' '))    LIKE '%GOLDENGATE%'
          OR UPPER(NVL(h.module,' '))    LIKE '%OGG$%'
          OR UPPER(NVL(h.action,' '))    LIKE '%OGG$%'
          OR UPPER(NVL(h.action,' '))    LIKE '%APPLY SERVER%'
          OR UPPER(NVL(h.program,' '))   LIKE '%REPLICAT%'
      )
),
ash_agg AS (
    SELECT
          dbid
         ,sql_id
         ,CASE command_type WHEN 6 THEN 'UPDATE' WHEN 7 THEN 'DELETE' ELSE 'DML' END AS op_type
         ,MIN(match_tier) AS best_tier
         ,COUNT(*) * 10 AS ash_sec
         ,MAX(CASE WHEN match_tier = 1 THEN sess_tag ELSE NULL END) AS exact_tag
         ,MAX(sess_tag) AS any_tag
         ,MAX(cur_obj_id) AS top_obj_id
         ,sql_snippet
    FROM ash_raw
    GROUP BY dbid, sql_id, command_type, sql_snippet
),
st_agg AS (
    SELECT
          st.dbid
         ,st.sql_id
         ,ROUND(SUM(NVL(st.elapsed_time_delta, 0)) / 1000000, 2) AS elapsed_sec
         ,SUM(NVL(st.executions_delta, 0)) AS executions
         ,ROUND(
              CASE WHEN SUM(NVL(st.executions_delta, 0)) > 0
                   THEN (SUM(NVL(st.elapsed_time_delta, 0)) / 1000) / SUM(NVL(st.executions_delta, 0))
                   ELSE 0
              END, 2
          ) AS avg_ms_exec
         ,SUM(NVL(st.rows_processed_delta, 0)) AS rows_proc
         ,MAX(st.parsing_schema_name) AS parsing_schema
    FROM dba_hist_sqlstat st
    JOIN awr_snaps sn
      ON sn.dbid = st.dbid
     AND sn.instance_number = st.instance_number
     AND sn.snap_id = st.snap_id
    GROUP BY st.dbid, st.sql_id
),
ranked_ash AS (
    SELECT
          ROW_NUMBER() OVER (ORDER BY a.best_tier ASC, GREATEST(NVL(s.elapsed_sec, 0), a.ash_sec) DESC) AS rn
         ,CASE WHEN a.best_tier = 1 THEN 'ASH_EXACT' ELSE 'ASH_OGG' END AS src_tag
         ,a.sql_id
         ,a.op_type
         ,COALESCE(
              (SELECT MAX(p.object_owner || '.' || p.object_name)
                 FROM dba_hist_sql_plan p
                WHERE p.dbid = a.dbid
                  AND p.sql_id = a.sql_id
                  AND p.operation IN ('UPDATE', 'DELETE')
                  AND p.object_name IS NOT NULL
                  AND UPPER(p.object_name) NOT LIKE '%HEARTBEAT%'
                  AND UPPER(p.object_name) NOT LIKE '%GG_CHKPT%'
                  AND UPPER(p.object_name) NOT LIKE '%CHKPT%'
                  AND UPPER(NVL(p.object_owner,'X')) NOT LIKE '%GGADMIN%'),
              (SELECT MAX(o.owner || '.' || o.object_name)
                 FROM dba_objects o
                WHERE o.object_id = a.top_obj_id
                  AND o.object_type LIKE 'TABLE%'
                  AND UPPER(o.owner) NOT IN ('SYS','SYSTEM','XDB','AUDSYS')
                  AND UPPER(o.object_name) NOT LIKE '%HEARTBEAT%'
                  AND UPPER(o.object_name) NOT LIKE '%CHKPT%'),
              (SELECT MAX(p.object_owner || '.' || p.object_name)
                 FROM dba_hist_sql_plan p
                WHERE p.dbid = a.dbid
                  AND p.sql_id = a.sql_id
                  AND p.object_type LIKE 'TABLE%'
                  AND p.object_name IS NOT NULL),
              UPPER(REPLACE(REGEXP_SUBSTR(
                  REGEXP_REPLACE(a.sql_snippet, '/\*.*?\*/', ' '),
                  '(UPDATE|DELETE[[:space:]]+FROM|DELETE)[[:space:]]+("?[A-Za-z0-9_$#]+"?(\.("?[A-Za-z0-9_$#]+"?))?)',
                  1, 1, 'i', 2
              ), '"', '')),
              'N/A'
          ) AS table_involved
         ,GREATEST(NVL(s.elapsed_sec, 0), a.ash_sec) AS elapsed_sec
         ,NVL(s.executions, 0) AS executions
         ,NVL(s.avg_ms_exec, 0) AS avg_ms_exec
         ,NVL(s.rows_proc, 0) AS rows_proc
         ,NVL(s.parsing_schema, '-') AS parsing_schema
         ,a.sql_snippet
         ,REPLACE(NVL(a.exact_tag, a.any_tag), '|', ' ') AS sess_tag
    FROM ash_agg a
    LEFT JOIN st_agg s
      ON s.dbid = a.dbid
     AND s.sql_id = a.sql_id
)
SELECT '${_EP_LBL}|' || src_tag || '|' || sql_id || '|' || op_type || '|' || table_involved || '|' ||
       elapsed_sec || '|' || executions || '|' || avg_ms_exec || '|' ||
       rows_proc || '|' || parsing_schema || '|' || sql_snippet || '|' || sess_tag
FROM ranked_ash
WHERE rn <= 10
ORDER BY rn;
EOF_ASH_EP
                done < "${LAG_EP_FILE}"
                IFS="${_OLD_IFS}"

                if [ ${_REP_AWR_CNT} -gt 0 ]; then
                    cat << EOF_ASH_FTR >> "${LAG_ASH_SQL_FILE}"
SPOOL OFF
EXIT
EOF_ASH_FTR
                    chmod 600 "${LAG_ASH_SQL_FILE}"
                    "${SQLPLUS_BIN}" -s /nolog @"${LAG_ASH_SQL_FILE}" > "${LAG_ASH_ERR}" 2>&1
                    rm -f "${LAG_ASH_SQL_FILE}"

                    if [ -s "${LAG_ASH_RAW}" ]; then
                        awk 'NF > 0 && /\|/ && !/^(ORA-|SP2-)/' "${LAG_ASH_RAW}" > "${LAG_ASH_RAW}.clean"
                        mv "${LAG_ASH_RAW}.clean" "${LAG_ASH_RAW}"
                    fi

                    # Step B: Run DB-wide AWR fallback (DELETE & UPDATE ONLY) ONLY for episodes that had 0 ASH rows!
                    cat << EOF_AWR_HDR > "${LAG_AWR_SQL_FILE}"
WHENEVER OSERROR EXIT FAILURE
WHENEVER SQLERROR EXIT SQL.SQLCODE
SET ECHO OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 4000
SET TRIMSPOOL ON TAB OFF TERMOUT OFF COLSEP '|' NUMWIDTH 20 LONG 4000
SET DEFINE OFF SQLBLANKLINES ON
CONNECT ${LAG_CONN_STR}
SPOOL ${LAG_AWR_RAW}
EOF_AWR_HDR

                    _AWR_FB_CNT=0
                    _OLD_IFS="${IFS}"
                    IFS='|'
                    while read _EP_LBL _EP_ST_ISO _EP_EN_ISO _EP_ST_CMP _EP_EN_CMP _EP_PK_S _EP_PK_HMS _EP_CLBL _EP_SPAN _EP_CNT _EP_STAGE _EP_CNAME _EP_PCT _EP_MEXT _EP_MREP _EP_ABINFO _EP_AB_S _EP_AB_E _EP_AB_D _EP_PWIN _EP_APPLY_EN_ISO; do
                        [ -z "${_EP_LBL}" ] && continue
                        [ "${_EP_STAGE}" != "REPLICAT" ] && continue
                        [ -z "${_EP_APPLY_EN_ISO}" ] && _EP_APPLY_EN_ISO="${_EP_EN_ISO}"
                        if grep "^${_EP_LBL}|" "${LAG_ASH_RAW}" >/dev/null 2>&1; then
                            continue
                        fi
                        _AWR_FB_CNT=`expr ${_AWR_FB_CNT} + 1`
                        cat << EOF_AWR_EP >> "${LAG_AWR_SQL_FILE}"
WITH awr_snaps AS (
    SELECT s.dbid, s.instance_number, s.snap_id
    FROM dba_hist_snapshot s
    WHERE s.end_interval_time   >= TO_TIMESTAMP('${_EP_ST_ISO}', 'YYYY-MM-DD HH24:MI:SS')
      AND s.begin_interval_time <= TO_TIMESTAMP('${_EP_APPLY_EN_ISO}', 'YYYY-MM-DD HH24:MI:SS')
      AND s.dbid = (
          SELECT dbid
          FROM (
              SELECT dbid FROM dba_hist_snapshot
              WHERE end_interval_time   >= TO_TIMESTAMP('${_EP_ST_ISO}', 'YYYY-MM-DD HH24:MI:SS')
                AND begin_interval_time <= TO_TIMESTAMP('${_EP_APPLY_EN_ISO}', 'YYYY-MM-DD HH24:MI:SS')
              ORDER BY snap_id DESC
          ) WHERE ROWNUM = 1
      )
),
dml_agg AS (
    SELECT
          st.dbid
         ,st.sql_id
         ,CASE t.command_type WHEN 6 THEN 'UPDATE' WHEN 7 THEN 'DELETE' ELSE 'DML' END AS op_type
         ,ROUND(SUM(NVL(st.elapsed_time_delta, 0)) / 1000000, 2) AS elapsed_sec
         ,SUM(NVL(st.executions_delta, 0)) AS executions
         ,ROUND(
              CASE WHEN SUM(NVL(st.executions_delta, 0)) > 0
                   THEN (SUM(NVL(st.elapsed_time_delta, 0)) / 1000) / SUM(NVL(st.executions_delta, 0))
                   ELSE 0
              END, 2
          ) AS avg_ms_exec
         ,SUM(NVL(st.rows_processed_delta, 0)) AS rows_proc
         ,MAX(st.parsing_schema_name) AS parsing_schema
         ,REPLACE(REPLACE(REPLACE(SUBSTR(DBMS_LOB.SUBSTR(t.sql_text, 500, 1), 1, 360), CHR(10), ' '), CHR(13), ' '), '|', ' ') AS sql_snippet
    FROM dba_hist_sqlstat st
    JOIN awr_snaps sn
      ON sn.dbid = st.dbid
     AND sn.instance_number = st.instance_number
     AND sn.snap_id = st.snap_id
    JOIN dba_hist_sqltext t
      ON t.dbid = st.dbid
     AND t.sql_id = st.sql_id
    WHERE t.command_type IN (6, 7)
      AND UPPER(DBMS_LOB.SUBSTR(t.sql_text, 400, 1)) NOT LIKE '%HEARTBEAT%'
      AND UPPER(DBMS_LOB.SUBSTR(t.sql_text, 400, 1)) NOT LIKE '%GG_HB%'
      AND UPPER(DBMS_LOB.SUBSTR(t.sql_text, 400, 1)) NOT LIKE '%GG_LAG%'
      AND UPPER(DBMS_LOB.SUBSTR(t.sql_text, 400, 1)) NOT LIKE '%GG_CHKPT%'
      AND UPPER(DBMS_LOB.SUBSTR(t.sql_text, 400, 1)) NOT LIKE '%CHKPT%'
      AND NVL(st.parsing_schema_name, 'X') NOT IN ('SYS', 'SYSTEM', 'DBSNMP', 'AUDSYS', 'GSMADMIN_INTERNAL')
    GROUP BY st.dbid, st.sql_id, t.command_type,
             REPLACE(REPLACE(REPLACE(SUBSTR(DBMS_LOB.SUBSTR(t.sql_text, 500, 1), 1, 360), CHR(10), ' '), CHR(13), ' '), '|', ' ')
    HAVING SUM(NVL(st.elapsed_time_delta, 0)) > 0
),
ranked_dml AS (
    SELECT
          ROW_NUMBER() OVER (ORDER BY d.elapsed_sec DESC) AS rn
         ,d.sql_id
         ,d.op_type
         ,COALESCE(
              (SELECT MAX(p.object_owner || '.' || p.object_name)
                 FROM dba_hist_sql_plan p
                WHERE p.dbid = d.dbid
                  AND p.sql_id = d.sql_id
                  AND p.operation IN ('UPDATE', 'DELETE')
                  AND p.object_name IS NOT NULL
                  AND UPPER(p.object_name) NOT LIKE '%HEARTBEAT%'
                  AND UPPER(p.object_name) NOT LIKE '%GG_CHKPT%'
                  AND UPPER(p.object_name) NOT LIKE '%CHKPT%'
                  AND UPPER(NVL(p.object_owner,'X')) NOT LIKE '%GGADMIN%'),
              (SELECT MAX(p.object_owner || '.' || p.object_name)
                 FROM dba_hist_sql_plan p
                WHERE p.dbid = d.dbid
                  AND p.sql_id = d.sql_id
                  AND p.object_type LIKE 'TABLE%'
                  AND p.object_name IS NOT NULL),
              UPPER(REPLACE(REGEXP_SUBSTR(
                  REGEXP_REPLACE(d.sql_snippet, '/\*.*?\*/', ' '),
                  '(UPDATE|DELETE[[:space:]]+FROM|DELETE)[[:space:]]+("?[A-Za-z0-9_$#]+"?(\.("?[A-Za-z0-9_$#]+"?))?)',
                  1, 1, 'i', 2
              ), '"', '')),
              'N/A'
          ) AS table_involved
         ,d.elapsed_sec
         ,d.executions
         ,d.avg_ms_exec
         ,d.rows_proc
         ,d.parsing_schema
         ,d.sql_snippet
    FROM dml_agg d
)
SELECT '${_EP_LBL}|AWR_FALLBACK|' || sql_id || '|' || op_type || '|' || table_involved || '|' ||
       elapsed_sec || '|' || executions || '|' || avg_ms_exec || '|' ||
       rows_proc || '|' || parsing_schema || '|' || sql_snippet || '|-'
FROM ranked_dml
WHERE rn <= 10
ORDER BY rn;
EOF_AWR_EP
                    done < "${LAG_EP_FILE}"
                    IFS="${_OLD_IFS}"

                    if [ ${_AWR_FB_CNT} -gt 0 ]; then
                        cat << EOF_AWR_FTR >> "${LAG_AWR_SQL_FILE}"
SPOOL OFF
EXIT
EOF_AWR_FTR
                        chmod 600 "${LAG_AWR_SQL_FILE}"

                        "${SQLPLUS_BIN}" -s /nolog @"${LAG_AWR_SQL_FILE}" > "${LAG_AWR_ERR}" 2>&1
                        AWR_RC=$?
                        rm -f "${LAG_AWR_SQL_FILE}"

                        grep -E "ORA-|SP2-" "${LAG_AWR_ERR}" "${LAG_AWR_RAW}" 2>/dev/null > "${WORKDIR}/_awr_ora_err.tmp"
                        if [ ${AWR_RC} -ne 0 ] || [ -s "${WORKDIR}/_awr_ora_err.tmp" ]; then
                            if [ ! -s "${LAG_ASH_RAW}" ]; then
                                _AWR_ERR_LINE=`head -n 1 "${WORKDIR}/_awr_ora_err.tmp" | tr -d '\015'`
                                echo "AWR_NOTE|ASH/AWR query unavailable (${_AWR_ERR_LINE:-Check SELECT privilege on DBA_HIST_ACTIVE_SESS_HISTORY / DBA_HIST_SQLSTAT})" > "${LAG_AWR_SPOOL}"
                            fi
                        else
                            awk 'NF > 0 && /\|/ && !/^(ORA-|SP2-)/' "${LAG_AWR_RAW}" > "${LAG_AWR_RAW}.clean"
                            mv "${LAG_AWR_RAW}.clean" "${LAG_AWR_RAW}"
                        fi
                    else
                        rm -f "${LAG_AWR_SQL_FILE}"
                    fi

                    # Step C: Resolve exact Replicat(s) via prod_replicat_params.cfg + ASH tags and emit Top 3 per episode
                    if [ ! -s "${LAG_AWR_SPOOL}" ] && [ -x "/usr/bin/perl" ]; then
                        /usr/bin/perl "${WORKDIR}/attribute_dml_replicats.pl" \
                            "EPISODES" "${PROD_REP_PRM_FILE}" "${LAG_EP_FILE}" \
                            "${LAG_ASH_RAW}" "${LAG_AWR_RAW}" "${LAG_AWR_SPOOL}" "3"
                    fi
                    rm -f "${LAG_ASH_RAW}" "${LAG_AWR_RAW}" "${LAG_ASH_ERR}"
                else
                    rm -f "${LAG_ASH_SQL_FILE}"
                fi

                # Append per-episode Extract / DataPump / ABEND root-cause notes to AWR spool
                if [ -s "${LAG_EP_NOTES}" ]; then
                    cat "${LAG_EP_NOTES}" >> "${LAG_AWR_SPOOL}"
                fi
                rm -f "${LAG_EP_NOTES}"
            fi

            echo ">>> PER-LAG-EVENT ROOT CAUSE & TOP 3 TARGET ASH/AWR SQL (DELETE & UPDATE ONLY):"
            awk -v ep_file="${LAG_EP_FILE}" -f "${WORKDIR}/awr_top3_display.awk" "${LAG_EP_FILE}" "${LAG_AWR_SPOOL}"
            # Remember lag-causing non-heartbeat tables for Option [14] Generate Table Stats
            awk -F'|' 'NF >= 11 && $1 !~ /NOTE$/ { t=toupper($5); gsub(/^[ \t]+|[ \t]+$/, "", t); if (t ~ /^[A-Z0-9_$#]+\.[A-Z0-9_$#]+$/ && t !~ /HEARTBEAT|GG_CHKPT|CHKPT|GGADMIN/) print t }' "${LAG_AWR_SPOOL}" >> "${WORKDIR}/recent_tables.txt"
            echo ""
            if [ "${LAG_ROW_COUNT}" -gt 0 ]; then
                echo ">>> SAMPLE HEARTBEAT RECORDS (Up to 5 rows per Replicat, max 40 rows):"
                awk -v per_rep=5 -v max_rows=40 -f "${WORKDIR}/lag_preview.awk" "${LAG_SPOOL_FILE}"
                if [ "${LAG_ROW_COUNT}" -gt 40 ]; then
                    echo "    ... (${LAG_ROW_COUNT} total exceeding rows captured in ${LAG_SPOOL_FILE})"
                fi
            fi
            echo ""

            # 11e. Export to Formatted Excel (.xlsx)
            printf "Do you want to export this lag & AWR data to a formatted Excel (.xlsx) file? [y/n]: "
            read RAW_EXP < /dev/tty
            CONFIRM_EXP=`echo "${RAW_EXP}" | tr -d '\015 \t '`

            case "${CONFIRM_EXP}" in
                [yY])
                    echo ""
                    echo "Select Excel Graph Format:"
                    echo "  [1] Detailed - Lag Summary + Lag Details + 1 dedicated tab per Replicat (with episode & time-series tables)"
                    echo "  [2] Simple   - All Replicat graphs stacked in 1 single tab (no tabular data)"
                    printf "Enter choice [1/2, Default: 1]: "
                    read RAW_GMODE < /dev/tty
                    _GMODE_IN=`echo "${RAW_GMODE}" | tr -d '\015 \t ' | tr '[:lower:]' '[:upper:]'`
                    case "${_GMODE_IN}" in
                        2|S|SIMPLE)
                            LAG_GRAPH_MODE="SIMPLE"
                            _MODE_SFX="_simple"
                            ;;
                        *)
                            LAG_GRAPH_MODE="DETAILED"
                            _MODE_SFX=""
                            ;;
                    esac

                    _SAFE_REP=`echo "${LAG_REP_LABEL}" | tr ',*%' '___'`
                    DEF_XLS_FILE="${LAG_REPORT_DIR}/ogg_lag_${DEPLOYMENT}_${_SAFE_REP}${_MODE_SFX}_${LAG_RUN_TS}.xlsx"
                    printf "Enter output Excel path [Press Enter for: %s]: " "${DEF_XLS_FILE}"
                    read RAW_XLS < /dev/tty
                    OUT_XLS_FILE=`echo "${RAW_XLS}" | tr -d '\015 \t '`
                    [ -z "${OUT_XLS_FILE}" ] && OUT_XLS_FILE="${DEF_XLS_FILE}"

                    if [ -x "/usr/bin/perl" ]; then
                        echo ">>> Generating formatted Excel workbook (${LAG_GRAPH_MODE} mode)..."
                        _EXP_OUT=`/usr/bin/perl "${WORKDIR}/lag_to_excel.pl" \
                            "${LAG_SPOOL_FILE}" \
                            "${OUT_XLS_FILE}" \
                            "${DEPLOYMENT}" \
                            "${LAG_START_TS}" \
                            "${LAG_END_TS}" \
                            "${LAG_REP_LABEL}" \
                            "${LAG_THRESHOLD}" \
                            "${LAG_AWR_SPOOL}" \
                            "${LAG_ABEND_FILE}" \
                            "${LAG_GRAPH_MODE}" \
                            "${LAG_ALL_REPS_FILE}" \
                            "${LAG_BASE_SERIES_FILE}" 2>&1`
                        _EXP_RC=$?
                        if [ ${_EXP_RC} -eq 0 ]; then
                            _FINAL_FILE=`echo "${_EXP_OUT}" | awk -F'|' '/^EXCEL_EXPORT_OK/ {print $2}'`
                            _CHART_CNT=`echo "${_EXP_OUT}"  | awk -F'|' '/^EXCEL_EXPORT_OK/ {print $6}'`
                            _CHART_TABS=`echo "${_EXP_OUT}" | awk -F'|' '/^EXCEL_EXPORT_OK/ {print $7}'`
                            echo ">>> STATUS: SUCCESS"
                            echo "    Formatted Excel File : ${_FINAL_FILE:-${OUT_XLS_FILE}}"
                            if [ "${LAG_GRAPH_MODE}" = "SIMPLE" ]; then
                                echo "    Graph Format         : SIMPLE (All Replicat graphs stacked in 1 tab, no tabular data)"
                                echo "    Worksheets Included  : [Lag Graphs] (${_CHART_CNT:-1} Replicat graph(s))"
                            else
                                echo "    Graph Format         : DETAILED (Summary + Details + 1 tab per Replicat w/ tables)"
                                echo "    Worksheets Included  : [Lag Summary] + [Lag Details] + ${_CHART_CNT:-1} Per-Replicat Chart Tab(s)"
                                [ -n "${_CHART_TABS}" ] && echo "    Replicat Chart Tabs  : ${_CHART_TABS}"
                            fi
                            echo "    Rows Exported        : ${LAG_ROW_COUNT}"
                        else
                            echo ">>> ERROR generating Excel file:"
                            echo "${_EXP_OUT}"
                        fi
                    else
                        echo "WARNING: /usr/bin/perl not found. Raw pipe-delimited data saved at: ${LAG_SPOOL_FILE}"
                    fi
                    ;;
                *)
                    echo "Skipped Excel export. Raw data retained at: ${LAG_SPOOL_FILE}"
                    ;;
            esac
            echo ""
            ;;
        12)
            # ==================================================================
            # CHECK CURRENT LAG, MEMORY, TXN MOVEMENT, DO-NOT-RESTART & ABEND IMPACT
            #   - All ALERTS & WARNINGS highlighted in RED + Upfront Alert Summary
            #   - DO NOT RESTART <REP> critical alert if a big txn is in progress
            #   - True Lag / Time Since Chkpt prioritized (flags deceptive frozen Checkpoint Lag)
            #   - Active TXN# 5s Movement Check + Last Completed TXN# details
            #   - ABEND / Restart Negative Impact (killed TXN_ID, SQL_ID, SID, Table, Duration, Undo)
            #   - Mode-aware: bypasses Parallel-only checks on Non-Parallel Replicats
            #   - Wait-on-Memory Disk Spill check + Active Backup RED Alert
            #   - Post-Export Prod DB Memory & Replicat Comparisons (Local Files ONLY - No Prod DB Login!)
            #   - Post-Export KEYCOLS/Constraints Advisor + Live Stopwatch
            # ==================================================================
            ensure_prod_config_files
            detect_env_host

            echo "=========================================================================="
            echo " CHECK CURRENT LAG & MEMORY STATISTICS [Deployment: ${DEPLOYMENT} | ${ENV_TAG}]"
            echo "=========================================================================="

            run_ogg_cmd "${WORKDIR}/cur_rep_list.log" "info all"
            echo ">>> Available Replicats in Deployment [${DEPLOYMENT}]:"
            grep -E "^Program[[:space:]]+Status" "${WORKDIR}/cur_rep_list.log" | head -n 1 | sed "s/^/    /"
            grep -E "^REPLICAT " "${WORKDIR}/cur_rep_list.log" | awk -v red="${C_RED}" -v rst="${C_RST}" -v warn_sec=300 '
                function hms_to_sec(t,   a, n) {
                    if (t ~ /^[0-9]+:[0-9][0-9]:[0-9][0-9]$/) {
                        n = split(t, a, ":")
                        if (n == 3) return (a[1] + 0) * 3600 + (a[2] + 0) * 60 + (a[3] + 0)
                    }
                    return -1
                }
                {
                    st = toupper($2)
                    lag_s   = (NF >= 5) ? $(NF-1) : ""
                    since_s = (NF >= 4) ? $NF     : ""
                    lag_sec   = hms_to_sec(lag_s)
                    since_sec = hms_to_sec(since_s)

                    reasons = ""
                    if (st != "RUNNING") {
                        reasons = st
                    }
                    if (tolower(lag_s) == "unknown" || tolower(since_s) == "unknown") {
                        reasons = (reasons != "" ? reasons " | " : "") "UNKNOWN LAG/CHKPT"
                    }
                    if (lag_sec >= warn_sec) {
                        reasons = (reasons != "" ? reasons " | " : "") "HIGH LAG " lag_s
                    }
                    if (since_sec >= warn_sec) {
                        reasons = (reasons != "" ? reasons " | " : "") "HIGH SINCE CHKPT " since_s
                    }

                    if (reasons != "") {
                        printf "%s  ! %s   <-- [WARNING: %s]%s\n", red, $0, reasons, rst
                    } else {
                        printf "    %s\n", $0
                    }
                }
            '
            echo ""

            printf "Enter Replicat Name to diagnose [e.g. REP01, REP02, RP_STAGE]: "
            read RAW_CREP < /dev/tty
            CUR_REP=`echo "${RAW_CREP}" | tr -d '\015 \t ' | tr '[:lower:]' '[:upper:]'`
            if [ -z "${CUR_REP}" ]; then
                print_alert "Replicat name is required. Returning to menu."
                echo ""
                continue
            fi

            case "${CUR_REP}" in
                OGG\$*)
                    CUR_APPLY_NAME="${CUR_REP}"
                    CUR_REP_SHORT=`echo "${CUR_REP}" | sed 's/^OGG\$//'`
                    ;;
                *)
                    CUR_REP_SHORT="${CUR_REP}"
                    CUR_APPLY_NAME="OGG\$${CUR_REP}"
                    ;;
            esac

            # Detect Replicat Architecture Mode (PARALLEL INT / PARALLEL / INTEGRATED / COORDINATED / CLASSIC)
            CUR_REP_MODE=`grep -E "^REPLICAT[[:space:]]+[A-Z]+[[:space:]]+${CUR_REP_SHORT}[[:space:]]+" "${WORKDIR}/cur_rep_list.log" | awk '{ if (toupper($4)=="PARALLEL" && toupper($5)=="INT") print "PARALLEL INT"; else if (toupper($4) ~ /^(PARALLEL|INTEGRATED|COORDINATED|CLASSIC)$/) print toupper($4); else print "UNKNOWN" }' | head -n 1`
            [ -z "${CUR_REP_MODE}" ] && CUR_REP_MODE="UNKNOWN"

            printf "How many hours of table & activity stats to check for %s? [Default: 24]: " "${CUR_REP_SHORT}"
            read RAW_CHRS < /dev/tty
            CUR_HRS=`echo "${RAW_CHRS}" | tr -d '\015 \t '`
            [ -z "${CUR_HRS}" ] && CUR_HRS="24"
            echo "${CUR_HRS}" | grep -E '^[0-9]+(\.[0-9]+)?$' > /dev/null
            if [ $? -ne 0 ]; then
                print_warn "Invalid hour value [${CUR_HRS}]. Defaulting to 24 hours."
                CUR_HRS="24"
            fi

            # Infer default Prod tier for post-export local file comparison (NO upfront prompts!)
            PROD_MEM_TIER="PROD_STAGING"
            case "${CUR_REP_SHORT}" in
                *TR|*TRGET|*TGT*) PROD_MEM_TIER="PROD_TARGET" ;;
                *ST|*STAGE|*STG*) PROD_MEM_TIER="PROD_STAGING" ;;
            esac

            CUR_RUN_TS=`date +"%Y%m%d_%H%M%S"`
            CUR_STATS_DIR="${LAG_REPORT_DIR}/cur_stats_${CUR_REP_SHORT}_${CUR_RUN_TS}"
            mkdir -p "${CUR_STATS_DIR}"
            CUR_SQL_FILE="${WORKDIR}/_cur_stats_${CUR_RUN_TS}.sql"
            CUR_ERR_LOG="${WORKDIR}/_cur_stats_${CUR_RUN_TS}.log"
            _PEER_OBY="${WORKDIR}/_cur_peers_${CUR_RUN_TS}.oby"
            _PEER_RAW="${CUR_STATS_DIR}/_all_rep_detail.raw"
            _RPT_RAW="${CUR_STATS_DIR}/_target_rep_report.raw"
            _PRM_RAW="${CUR_STATS_DIR}/_target_rep_prm.raw"
            _PRM_CLEAN="${CUR_STATS_DIR}/_target_rep.prm"

            # Pre-fetch Replicat .prm FIRST to show the exact USERIDALIAS before asking for Target DB connection!
            run_ogg_cmd "${_PRM_RAW}" "view params ${CUR_REP_SHORT}"
            awk -f "${WORKDIR}/extract_prm.awk" "${_PRM_RAW}" > "${_PRM_CLEAN}"
            _REP_USERIDALIAS=`awk -f "${WORKDIR}/get_alias.awk" "${_PRM_CLEAN}" 2>/dev/null`

            _EXPECT_APP_CHK=""
            case "${CUR_REP_MODE}" in
                *INT*|UNKNOWN) _EXPECT_APP_CHK="${CUR_APPLY_NAME}" ;;
            esac

            echo ""
            init_target_db_conn "Target PDB for ${CUR_REP_SHORT} (${CUR_APPLY_NAME}) Live LAG & Memory Stats" "${_EXPECT_APP_CHK}" "${_REP_USERIDALIAS}"
            if [ $? -ne 0 ]; then
                echo ""
                continue
            fi

            # 12a. Collect Trail File, Peer Replicat Checkpoints & Active Report via AdminClient
            echo ""
            echo ">>> [Step 1/3] Checking trail files, peer replicat positions, checkpoints & ABEND history via AdminClient..."

            rm -f "${_PEER_OBY}"
            touch "${_PEER_OBY}"
            chmod 600 "${_PEER_OBY}"
            write_ogg_connect_line "${_PEER_OBY}" "${DEPLOYMENT}"
            printf 'set pager cat\n' >> "${_PEER_OBY}"
            printf 'info replicat %s detail\n' "${CUR_REP_SHORT}" >> "${_PEER_OBY}"
            grep -E "^REPLICAT " "${WORKDIR}/cur_rep_list.log" | awk '{print $3}' | awk '!seen[$0]++' > "${WORKDIR}/_peer_rep_names.tmp"
            while read _PRN; do
                [ -z "${_PRN}" ] && continue
                [ "${_PRN}" = "${CUR_REP_SHORT}" ] && continue
                printf 'info replicat %s detail\n' "${_PRN}" >> "${_PEER_OBY}"
            done < "${WORKDIR}/_peer_rep_names.tmp"
            printf 'exit\n' >> "${_PEER_OBY}"
            cat "${_PEER_OBY}" | "${ADMINCLIENT}" > "${_PEER_RAW}" 2>&1
            rm -f "${_PEER_OBY}"

            # Refine Replicat Mode from info detail if UNKNOWN
            if [ "${CUR_REP_MODE}" = "UNKNOWN" ] && [ -s "${_PEER_RAW}" ]; then
                CUR_REP_MODE=`awk -f "${WORKDIR}/get_mode.awk" "${_PEER_RAW}"`
            fi
            IS_PARALLEL_REP=0
            IS_INTEGRATED_REP=0
            case "${CUR_REP_MODE}" in
                *PARALLEL*) IS_PARALLEL_REP=1 ;;
            esac
            case "${CUR_REP_MODE}" in
                *INT*|UNKNOWN) IS_INTEGRATED_REP=1 ;;
            esac

            # Pull active report (.prm already cached above for instant post-export Prod comparison!)
            run_ogg_cmd "${_RPT_RAW}" "view report ${CUR_REP_SHORT}"

            if [ -x "/usr/bin/perl" ]; then
                /usr/bin/perl "${WORKDIR}/parse_rep_trails.pl" \
                    "${_PEER_RAW}" "${CUR_REP_SHORT}" \
                    "${CUR_STATS_DIR}/00_peer_trails.psv" \
                    "${CUR_STATS_DIR}/00_chkpt_assessment.psv"
                resolve_deployment_paths
                _C12_SCAN_ARGS="${_PEER_RAW} ${_RPT_RAW}"
                for _BASE in "${DEP_VAR_HOME}" "${OGG_DEPLOY_HOME}" "${OGG_VAR_HOME}" \
                             "/u01/app/ogg/deployments/${DEPLOYMENT}" \
                             "/u01/app/goldengate/deployments/${DEPLOYMENT}" \
                             "/u01/app/goldengate/deploy/${DEPLOYMENT}" \
                             "/u01/app/goldengate/${DEPLOYMENT}" \
                             "/u01/app/oracle/ogg/deployments/${DEPLOYMENT}"; do
                    [ -z "${_BASE}" ] && continue
                    for _RDIR in "${_BASE}/var/lib/report" "${_BASE}/lib/report" "${_BASE}/dirrpt"; do
                        if [ -d "${_RDIR}" ]; then
                            for _RF in "${_RDIR}/${CUR_REP_SHORT}"*.rpt; do
                                [ -f "${_RF}" ] && _C12_SCAN_ARGS="${_C12_SCAN_ARGS} ${_RF}"
                            done
                        fi
                    done
                    for _GFL in "${_BASE}/var/log/ggserr.log" "${_BASE}/log/ggserr.log" "${_BASE}/ggserr.log"; do
                        if [ -f "${_GFL}" ]; then
                            _C12_SCAN_ARGS="${_C12_SCAN_ARGS} ${_GFL}"
                        fi
                    done
                done
                _C12_REST_DIR="${CUR_STATS_DIR}/rest_logs"
                mkdir -p "${_C12_REST_DIR}"
                _C12_REST_OUT=`/usr/bin/perl "${WORKDIR}/ogg_fetch_logs.pl" \
                    "${OGG_URL}" "${DEPLOYMENT}" "${OGG_USER}" "${OGG_PASS}" "${CUR_REP_SHORT}" "${_C12_REST_DIR}" 2>/dev/null`
                _C12_REST_LIST=`echo "${_C12_REST_OUT}" | awk -F'|' '{print $4}'`
                if [ -n "${_C12_REST_LIST}" ]; then
                    _OLD_IFS_12="${IFS}"
                    IFS=','
                    for _RF12 in ${_C12_REST_LIST}; do
                        [ -s "${_RF12}" ] && _C12_SCAN_ARGS="${_C12_SCAN_ARGS} ${_RF12}"
                    done
                    IFS="${_OLD_IFS_12}"
                fi
                /usr/bin/perl "${WORKDIR}/detect_abend_events.pl" \
                    "${CUR_REP_SHORT}" ${_C12_SCAN_ARGS} \
                    > "${CUR_STATS_DIR}/00_abend_events.psv"
            fi

            # Determine whether an ABEND/Restart occurred so we ONLY query AWR ASH/SQLSTAT when needed!
            _NEED_ABEND_IMPACT=0
            [ -s "${CUR_STATS_DIR}/00_abend_events.psv" ] && _NEED_ABEND_IMPACT=1
            if [ -s "${CUR_STATS_DIR}/00_chkpt_assessment.psv" ]; then
                _SA_CHK=`awk -F'|' 'NR==1 {print $18+0}' "${CUR_STATS_DIR}/00_chkpt_assessment.psv"`
                [ "${_SA_CHK}" -eq 1 ] && _NEED_ABEND_IMPACT=1
            fi

            # 12b. Collect live Oracle DB Memory, Streams Pool, Disk Spill, Backups, TXN Progress & Table Stats
            echo ">>> [Step 2/3] Collecting SGA, Streams Pool, Disk Spill, Backup, TXN Progress & Table Stats from Target DB..."
            cat << EOF_CUR_SQL > "${CUR_SQL_FILE}"
WHENEVER OSERROR EXIT FAILURE
WHENEVER SQLERROR EXIT FAILURE
SET ECHO OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 4000
SET TRIMSPOOL ON TAB OFF TERMOUT OFF COLSEP '|' NUMWIDTH 20 LONG 4000
SET DEFINE OFF
CONNECT ${LAG_CONN_STR}
SPOOL ${CUR_STATS_DIR}/00_db_conn_meta.psv
SELECT 'DB_CONNECTED|' || SYS_CONTEXT('USERENV','INSTANCE_NAME') || '|' || SYS_CONTEXT('USERENV','CON_NAME') || '|' || SYS_CONTEXT('USERENV','SESSION_USER') FROM dual;
SPOOL OFF
WHENEVER SQLERROR CONTINUE

-- 01. Memory Waits Check (V$GG_APPLY_RECEIVER)
SPOOL ${CUR_STATS_DIR}/01_mem_waits.psv
SELECT sid || '|' || serial# || '|' || apply_name || '|' ||
       TO_CHAR(startup_time, 'DD-MON-YYYY HH24:MI:SS') || '|' || state || '|' || current_position
FROM v\$gg_apply_receiver
WHERE UPPER(state) LIKE '%WAITING FOR MEMORY%'
ORDER BY apply_name;
SPOOL OFF

-- 01b. Wait-on-Memory Disk Spill Check (DBA_APPLY_SPILL_TXN - SYSAUX Spilled Transactions)
SPOOL ${CUR_STATS_DIR}/01b_apply_spill_txn.psv
SELECT apply_name || '|' ||
       xidusn || '.' || xidslt || '.' || xidsqn || '|' ||
       NVL(TO_CHAR(first_message_create_time, 'DD-MON-YYYY HH24:MI:SS'), 'N/A') || '|' ||
       NVL(message_count, 0) || '|' ||
       NVL(TO_CHAR(spill_creation_time, 'DD-MON-YYYY HH24:MI:SS'), 'N/A')
FROM dba_apply_spill_txn
WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}')
ORDER BY spill_creation_time DESC;
SPOOL OFF

-- 01c. Apply Reader State & Target Queue Spill Indicators
SPOOL ${CUR_STATS_DIR}/01c_spill_indicators.psv
SELECT 'READER_STATE|' || apply_name || '|' || NVL(state, 'N/A') || '|' || NVL(total_messages_dequeued, 0)
FROM v\$gg_apply_reader
WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}')
UNION ALL
SELECT 'QUEUE_SPILL|' || queue_schema || '.' || queue_name || '|' || NVL(spill_msgs, 0) || '|' || NVL(cspill_msgs, 0)
FROM v\$buffered_queues
WHERE UPPER(queue_name) LIKE '%' || UPPER('${CUR_REP_SHORT}') || '%'
  AND (NVL(spill_msgs, 0) > 0 OR NVL(cspill_msgs, 0) > 0)
UNION ALL
SELECT 'SGA_SPILL|' || name || '|' || ROUND(bytes / 1024 / 1024, 2) || '|0'
FROM v\$sgastat
WHERE LOWER(pool) = 'streams pool'
  AND LOWER(name) LIKE '%spill%'
  AND bytes > 1048576;
SPOOL OFF

-- 02. Total SGA Size & SGA Target
SPOOL ${CUR_STATS_DIR}/02_total_sga.psv
SELECT ROUND((SELECT SUM(value) FROM v\$sga) / 1024 / 1024 / 1024, 2) || '|' ||
       ROUND(NVL((SELECT TO_NUMBER(value) FROM v\$parameter WHERE name = 'sga_target'), 0) / 1024 / 1024 / 1024, 2)
FROM dual;
SPOOL OFF

-- 03. SGA Dynamic Components (incl. Streams Pool)
SPOOL ${CUR_STATS_DIR}/03_sga_components.psv
SELECT component || '|' ||
       ROUND(current_size / 1024 / 1024 / 1024, 2) || '|' ||
       ROUND(min_size / 1024 / 1024 / 1024, 2) || '|' ||
       ROUND(max_size / 1024 / 1024 / 1024, 2)
FROM v\$sga_dynamic_components
WHERE current_size > 0 OR LOWER(component) = 'streams pool'
ORDER BY current_size DESC;
SPOOL OFF

-- 04. Streams Pool Size, Total Allocated & Current Usage %
SPOOL ${CUR_STATS_DIR}/04_streams_pool.psv
SELECT ROUND(current_size / 1024 / 1024 / 1024, 3) || '|' ||
       ROUND(total_memory_allocated / 1024 / 1024 / 1024, 3) || '|' ||
       CASE WHEN NVL(current_size, 0) > 0
            THEN ROUND((total_memory_allocated / current_size) * 100, 2)
            ELSE 0
       END || '|' ||
       ROUND(NVL(sga_target_value, 0) / 1024 / 1024 / 1024, 2) || '|' ||
       NVL(shrink_phase, 0)
FROM v\$streams_pool_statistics;
SPOOL OFF

-- 05. Top Streams Pool Consumers in V$SGASTAT
SPOOL ${CUR_STATS_DIR}/05_streams_sgastat.psv
SELECT * FROM (
    SELECT pool || '|' || name || '|' ||
           ROUND(bytes / 1024 / 1024, 2) || '|' ||
           ROUND(bytes / 1024 / 1024 / 1024, 3)
    FROM v\$sgastat
    WHERE LOWER(pool) = 'streams pool'
    ORDER BY bytes DESC
) WHERE ROWNUM <= 15;
SPOOL OFF

-- 06. Replicat Memory Allocation & Parallelism Parameters (DBA_APPLY_PARAMETERS)
SPOOL ${CUR_STATS_DIR}/06_rep_params.psv
SELECT parameter || '|' || NVL(value, '(DEFAULT)') || '|' || NVL(set_by_user, 'NO')
FROM dba_apply_parameters
WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}')
  AND UPPER(parameter) IN ('MAX_SGA_SIZE', 'PARALLELISM', 'MAX_PARALLELISM', 'EAGER_SIZE', 'BATCHSQL_MODE', 'COMMIT_SERIALIZATION', 'TXN_LCR_SPILL_THRESHOLD')
ORDER BY parameter;
SPOOL OFF

-- 06b. All Active GG Apply & Capture MAX_SGA_SIZE Reservations Across DB
SPOOL ${CUR_STATS_DIR}/06b_all_gg_sga.psv
SELECT 'APPLY|' || apply_name || '|' || NVL(value, 'INFINITE')
FROM dba_apply_parameters
WHERE UPPER(parameter) = 'MAX_SGA_SIZE'
UNION ALL
SELECT 'CAPTURE|' || capture_name || '|' || NVL(value, 'INFINITE')
FROM dba_capture_parameters
WHERE UPPER(parameter) = 'MAX_SGA_SIZE'
ORDER BY 1;
SPOOL OFF

-- 07. Replicat Process-Level Memory Usage (PGA Used / Allocated / Max)
SPOOL ${CUR_STATS_DIR}/07_rep_pga.psv
WITH rep_sids AS (
    SELECT 'RECEIVER' AS role, sid, serial# FROM v\$gg_apply_receiver WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}')
    UNION ALL
    SELECT 'COORDINATOR' AS role, sid, serial# FROM v\$gg_apply_coordinator WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}')
    UNION ALL
    SELECT 'READER' AS role, sid, serial# FROM v\$gg_apply_reader WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}')
    UNION ALL
    SELECT 'APPLY_SRV_' || server_id AS role, sid, serial# FROM v\$gg_apply_server WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}')
)
SELECT r.role || '|' || s.sid || '|' || s.serial# || '|' || NVL(p.pname, p.program) || '|' ||
       ROUND(p.pga_used_mem / 1024 / 1024, 2) || '|' ||
       ROUND(p.pga_alloc_mem / 1024 / 1024, 2) || '|' ||
       ROUND(p.pga_max_mem / 1024 / 1024, 2)
FROM rep_sids r
JOIN v\$session s ON s.sid = r.sid AND s.serial# = r.serial#
JOIN v\$process p ON p.addr = s.paddr
ORDER BY r.role, s.sid;
SPOOL OFF

-- 08. Buffered Queues & Spill Activity (Queried only for Parallel Replicats; bypassed for Non-Parallel)
SPOOL ${CUR_STATS_DIR}/08_buf_queues.psv
SELECT queue_schema || '|' || queue_name || '|' ||
       NVL(num_msgs, 0) || '|' || NVL(spill_msgs, 0) || '|' || NVL(cspill_msgs, 0)
FROM v\$buffered_queues
WHERE ${IS_PARALLEL_REP} = 1
ORDER BY NVL(num_msgs, 0) + NVL(spill_msgs, 0) DESC;
SPOOL OFF

-- 09. Apply Coordinator Watermark & Applied Message Timestamps
SPOOL ${CUR_STATS_DIR}/09_coord_watermark.psv
SELECT apply_name || '|' || state || '|' ||
       NVL(TO_CHAR(lwm_message_create_time, 'DD-MON-YYYY HH24:MI:SS'), 'N/A') || '|' ||
       NVL(TO_CHAR(hwm_message_create_time, 'DD-MON-YYYY HH24:MI:SS'), 'N/A') || '|' ||
       NVL(TO_CHAR(lwm_time, 'DD-MON-YYYY HH24:MI:SS'), 'N/A') || '|' ||
       NVL(ROUND((CAST(SYSDATE AS DATE) - CAST(lwm_message_create_time AS DATE)) * 86400, 2), 0)
FROM v\$gg_apply_coordinator
WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}');
SPOOL OFF

-- 10. Recent Database Apply Errors (DBA_APPLY_ERROR)
SPOOL ${CUR_STATS_DIR}/10_apply_errors.psv
SELECT * FROM (
    SELECT apply_name || '|' ||
           TO_CHAR(error_creation_time, 'DD-MON-YYYY HH24:MI:SS') || '|' ||
           NVL(error_number, 0) || '|' ||
           NVL(local_transaction_id, '-') || '|' ||
           NVL(message_count, 0) || '|' ||
           REPLACE(REPLACE(REPLACE(SUBSTR(NVL(error_message, '-'), 1, 140), CHR(10), ' '), CHR(13), ' '), '|', ' ')
    FROM dba_apply_error
    WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}')
    ORDER BY error_creation_time DESC
) WHERE ROWNUM <= 15;
SPOOL OFF

-- 11. Apply Receiver Current Position (Target Replicat)
SPOOL ${CUR_STATS_DIR}/11_receiver_target.psv
SELECT sid || '|' || serial# || '|' || apply_name || '|' ||
       TO_CHAR(startup_time, 'DD-MON-YYYY HH24:MI:SS') || '|' || state || '|' || current_position
FROM v\$gg_apply_receiver
WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}')
ORDER BY current_position DESC;
SPOOL OFF

-- 12. All Active / Non-Idle Apply Receivers
SPOOL ${CUR_STATS_DIR}/12_receiver_active.psv
SELECT sid || '|' || serial# || '|' || apply_name || '|' ||
       TO_CHAR(startup_time, 'DD-MON-YYYY HH24:MI:SS') || '|' || state || '|' || current_position
FROM v\$gg_apply_receiver
WHERE state NOT LIKE 'Waiting for message from client%'
ORDER BY apply_name;
SPOOL OFF

-- 13. Apply Coordinator Details (Target Replicat)
SPOOL ${CUR_STATS_DIR}/13_coord_target.psv
SELECT sid || '|' || serial# || '|' || apply_name || '|' || state || '|' ||
       NVL(total_received, 0) || '|' || NVL(total_assigned, 0) || '|' ||
       NVL(total_applied, 0) || '|' || NVL(total_errors, 0) || '|' ||
       NVL(total_wait_deps, 0) || '|' || NVL(total_wait_commits, 0)
FROM v\$gg_apply_coordinator
WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}');
SPOOL OFF

-- 14. All Apply Coordinators Overview
SPOOL ${CUR_STATS_DIR}/14_coord_all.psv
SELECT apply_name || '|' || state || '|' || NVL(total_applied, 0) || '|' || NVL(total_errors, 0)
FROM v\$gg_apply_coordinator
ORDER BY apply_name;
SPOOL OFF

-- 15. Apply Server Workers (Target Replicat)
SPOOL ${CUR_STATS_DIR}/15_apply_servers.psv
SELECT sid || '|' || serial# || '|' || server_id || '|' || apply_name || '|' ||
       state || '|' || NVL(message_sequence, 0) || '|' ||
       NVL(total_messages_applied, 0) || '|' ||
       ROUND(NVL(elapsed_apply_time, 0) / 100, 2) || '|' ||
       NVL(transaction_id, '-')
FROM v\$gg_apply_server
WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}')
ORDER BY server_id;
SPOOL OFF

-- 15b. Current Active Transaction Detail (T1 Baseline for 5s Movement Probe + DO-NOT-RESTART Guard)
SPOOL ${CUR_STATS_DIR}/15b_current_txn_detail.psv
SELECT a.server_id || '|' || a.sid || '|' || a.serial# || '|' || a.state || '|' ||
       NVL(a.transaction_id, '-') || '|' || NVL(a.message_sequence, 0) || '|' ||
       NVL(a.total_messages_applied, 0) || '|' || ROUND(NVL(a.elapsed_apply_time, 0) / 100, 2) || '|' ||
       NVL(CASE WHEN tx.xidusn IS NOT NULL THEN tx.xidusn || '.' || tx.xidslot || '.' || tx.xidsqn ELSE '-' END, '-') || '|' ||
       NVL(TO_CHAR(tx.start_date, 'DD-MON-YYYY HH24:MI:SS'), 'N/A') || '|' ||
       NVL(ROUND((SYSDATE - tx.start_date) * 86400), 0) || '|' ||
       NVL(tx.used_urec, 0) || '|' ||
       ROUND(NVL(tx.used_ublk, 0) * NVL((SELECT TO_NUMBER(value) FROM v\$parameter WHERE name = 'db_block_size'), 8192) / 1048576, 2) || '|' ||
       0 || '|' ||
       NVL(ses.sql_id, '-') || '|' ||
       COALESCE(
           (SELECT MAX(o.owner || '.' || o.object_name)
              FROM v\$locked_object lo JOIN dba_objects o ON o.object_id = lo.object_id
             WHERE lo.session_id = a.sid AND o.object_type = 'TABLE'
               AND UPPER(o.object_name) NOT LIKE '%HEARTBEAT%' AND UPPER(o.object_name) NOT LIKE '%CHKPT%'
               AND UPPER(NVL(o.owner,'X')) NOT LIKE '%GGADMIN%'),
           (SELECT MAX(p.object_owner || '.' || p.object_name)
              FROM v\$sql_plan p
             WHERE p.sql_id = ses.sql_id AND p.child_number = ses.sql_child_number
               AND p.object_type LIKE 'TABLE%' AND p.object_name IS NOT NULL
               AND UPPER(p.object_name) NOT LIKE '%HEARTBEAT%' AND UPPER(NVL(p.object_owner,'X')) NOT LIKE '%GGADMIN%'),
           'N/A'
       ) || '|' ||
       NVL(ses.event, '-') || '|' ||
       NVL(TO_CHAR(ses.blocking_session), '-') || '|' ||
       NVL(q.buffer_gets, 0) || '|' || NVL(q.rows_processed, 0) || '|' || NVL(q.executions, 0) || '|' ||
       NVL(TO_CHAR(a.apply_time, 'DD-MON-YYYY HH24:MI:SS'), 'N/A') || '|' ||
       NVL(TO_CHAR(a.applied_message_create_time, 'DD-MON-YYYY HH24:MI:SS'), 'N/A') || '|' ||
       ROUND((SYSDATE - TO_DATE('1970-01-01','YYYY-MM-DD')) * 86400)
FROM v\$gg_apply_server a
LEFT JOIN v\$session ses ON ses.sid = a.sid AND ses.serial# = a.serial#
LEFT JOIN v\$transaction tx ON tx.ses_addr = ses.saddr
LEFT JOIN v\$sql q ON q.sql_id = ses.sql_id AND q.child_number = ses.sql_child_number
WHERE UPPER(a.apply_name) = UPPER('${CUR_APPLY_NAME}')
ORDER BY a.server_id;
SPOOL OFF

-- 15d. Last Completed DML Transactions on Apply Server Workers (Fast V$ASH - Aggregate Before DBA_OBJECTS)
SPOOL ${CUR_STATS_DIR}/15d_last_txn_history.psv
SELECT 'V$ASH|' || a.session_id || '|' || a.session_serial# || '|' ||
       a.xid_hex || '|' || a.sql_id || '|' ||
       NVL(CASE WHEN o.object_type = 'TABLE'
                 AND UPPER(o.object_name) NOT LIKE '%HEARTBEAT%'
                 AND UPPER(o.object_name) NOT LIKE '%CHKPT%'
                 AND UPPER(NVL(o.owner,'X')) NOT IN ('SYS','SYSTEM','XDB','AUDSYS')
                 AND UPPER(NVL(o.owner,'X')) NOT LIKE '%GGADMIN%'
                THEN o.owner || '.' || o.object_name END, 'N/A') || '|' ||
       a.first_ts || '|' || a.last_ts || '|' || a.dur_sec || '|' || a.samps || '|0|' || a.top_ev
FROM (
    SELECT * FROM (
        SELECT h.session_id, h.session_serial#,
               RAWTOHEX(h.xid) AS xid_hex,
               NVL(MAX(h.sql_id), '-') AS sql_id,
               MAX(CASE WHEN h.current_obj# > 0 THEN h.current_obj# END) AS obj_id,
               TO_CHAR(MIN(h.sample_time), 'DD-MON-YYYY HH24:MI:SS') AS first_ts,
               TO_CHAR(MAX(h.sample_time), 'DD-MON-YYYY HH24:MI:SS') AS last_ts,
               ROUND((CAST(MAX(h.sample_time) AS DATE) - CAST(MIN(h.sample_time) AS DATE)) * 86400) AS dur_sec,
               COUNT(*) AS samps,
               NVL(MAX(h.event), 'ON CPU') AS top_ev
        FROM v\$active_session_history h
        WHERE h.xid IS NOT NULL
          AND h.sql_opcode IN (2, 6, 7, 189)
          AND h.sample_time >= SYSTIMESTAMP - INTERVAL '2' HOUR
          AND (
              h.session_id IN (SELECT sid FROM v\$gg_apply_server WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}'))
              OR UPPER(NVL(h.module, ' ')) LIKE '%' || UPPER('${CUR_APPLY_NAME}') || '%'
              OR UPPER(NVL(h.action, ' ')) LIKE '%' || UPPER('${CUR_REP_SHORT}') || '%'
          )
        GROUP BY h.session_id, h.session_serial#, h.xid
        ORDER BY MAX(h.sample_time) DESC
    ) WHERE ROWNUM <= 10
) a
LEFT JOIN dba_objects o ON o.object_id = a.obj_id;
SPOOL OFF

-- 15e. Coordinator Last Commit Metadata
SPOOL ${CUR_STATS_DIR}/15e_coord_last_commit.psv
SELECT apply_name || '|' || state || '|' ||
       NVL(TO_CHAR(lwm_time, 'DD-MON-YYYY HH24:MI:SS'), 'N/A') || '|' ||
       NVL(TO_CHAR(lwm_message_create_time, 'DD-MON-YYYY HH24:MI:SS'), 'N/A') || '|' ||
       NVL(TO_CHAR(hwm_message_create_time, 'DD-MON-YYYY HH24:MI:SS'), 'N/A') || '|' ||
       NVL(total_applied, 0) || '|' ||
       NVL(TO_CHAR(startup_time, 'DD-MON-YYYY HH24:MI:SS'), 'N/A') || '|' ||
       ROUND(NVL(elapsed_schedule_time, 0) / 100, 2)
FROM v\$gg_apply_coordinator
WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}');
SPOOL OFF

-- 16. GoldenGate Table Stats for Last ${CUR_HRS} Hours (Consolidated 1 Row Per Table Across All Apply Servers; Heartbeat Excluded)
SPOOL ${CUR_STATS_DIR}/16_table_stats.psv
SELECT * FROM (
    SELECT UPPER(TRIM(destination_table_owner)) || '|' || UPPER(TRIM(destination_table_name)) || '|' ||
           SUM(NVL(total_inserts, 0)) || '|' ||
           SUM(NVL(total_updates, 0)) || '|' ||
           SUM(NVL(total_deletes, 0)) || '|' ||
           SUM(NVL(total_inserts, 0) + NVL(total_updates, 0) + NVL(total_deletes, 0)) || '|' ||
           SUM(NVL(wait_dependencies, 0)) || '|' ||
           SUM(NVL(insert_collisions, 0) + NVL(update_collisions, 0) + NVL(delete_collisions, 0) + NVL(reperror_records, 0)) || '|' ||
           TO_CHAR(MAX(last_update), 'DD-MON-YYYY HH24:MI:SS')
    FROM v\$goldengate_table_stats
    WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}')
      AND last_update >= SYSDATE - (${CUR_HRS} / 24)
      AND UPPER(destination_table_name) NOT LIKE '%HEARTBEAT%'
      AND UPPER(destination_table_name) NOT LIKE '%GG_HB%'
      AND UPPER(destination_table_name) NOT LIKE '%GG_CHKPT%'
      AND UPPER(destination_table_name) NOT LIKE '%CHKPT%'
      AND UPPER(NVL(destination_table_owner, 'X')) NOT LIKE '%GGADMIN%'
    GROUP BY UPPER(TRIM(destination_table_owner)), UPPER(TRIM(destination_table_name))
    ORDER BY SUM(NVL(total_inserts, 0) + NVL(total_updates, 0) + NVL(total_deletes, 0)) DESC
) WHERE ROWNUM <= 30;
SPOOL OFF

-- 17. Optimizer Stats Freshness & Stale % for Active Replicat Tables (Heartbeat Tables EXCLUDED)
SPOOL ${CUR_STATS_DIR}/17_stale_stats.psv
WITH active_tbls AS (
    SELECT DISTINCT destination_table_owner AS owner, destination_table_name AS table_name
    FROM v\$goldengate_table_stats
    WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}')
      AND last_update >= SYSDATE - (${CUR_HRS} / 24)
      AND UPPER(destination_table_name) NOT LIKE '%HEARTBEAT%'
      AND UPPER(destination_table_name) NOT LIKE '%GG_HB%'
      AND UPPER(destination_table_name) NOT LIKE '%GG_CHKPT%'
      AND UPPER(destination_table_name) NOT LIKE '%CHKPT%'
      AND UPPER(NVL(destination_table_owner, 'X')) NOT LIKE '%GGADMIN%'
)
SELECT * FROM (
    SELECT t.owner || '|' || t.table_name || '|' || NVL(t.num_rows, 0) || '|' ||
           NVL(TO_CHAR(t.last_analyzed, 'DD-MON-YYYY HH24:MI:SS'), 'NEVER') || '|' ||
           NVL(st.stale_stats, 'UNKNOWN') || '|' ||
           NVL(m.inserts, 0) || '|' || NVL(m.updates, 0) || '|' || NVL(m.deletes, 0) || '|' ||
           ROUND(((NVL(m.inserts, 0) + NVL(m.updates, 0) + NVL(m.deletes, 0)) /
                  CASE WHEN NVL(t.num_rows, 0) = 0 THEN 1 ELSE t.num_rows END) * 100, 2)
    FROM active_tbls a
    JOIN dba_tables t
      ON t.owner = a.owner AND t.table_name = a.table_name
    LEFT JOIN dba_tab_statistics st
      ON st.owner = t.owner AND st.table_name = t.table_name AND st.partition_name IS NULL
    LEFT JOIN (
        SELECT table_owner, table_name,
               SUM(inserts) AS inserts, SUM(updates) AS updates, SUM(deletes) AS deletes
        FROM dba_tab_modifications
        GROUP BY table_owner, table_name
    ) m
      ON m.table_owner = t.owner AND m.table_name = t.table_name
    ORDER BY ROUND(((NVL(m.inserts, 0) + NVL(m.updates, 0) + NVL(m.deletes, 0)) /
             CASE WHEN NVL(t.num_rows, 0) = 0 THEN 1 ELSE t.num_rows END) * 100, 2) DESC
) WHERE ROWNUM <= 30;
SPOOL OFF

-- 18. Active GoldenGate / Apply Sessions w/ Table Name Resolution (Heartbeat SQL EXCLUDED)
SPOOL ${CUR_STATS_DIR}/18_active_sessions.psv
SELECT * FROM (
    SELECT s.sid || '|' || s.serial# || '|' || NVL(s.username, 'BG') || '|' ||
           NVL(s.program, '-') || '|' || s.sql_id || '|' ||
           COALESCE(
               (SELECT MAX(p.object_owner || '.' || p.object_name)
                  FROM v\$sql_plan p
                 WHERE p.sql_id = s.sql_id
                   AND p.child_number = s.sql_child_number
                   AND p.operation IN ('UPDATE', 'DELETE', 'INSERT', 'MERGE', 'LOAD TABLE CONVENTIONAL')
                   AND p.object_name IS NOT NULL
                   AND UPPER(p.object_name) NOT LIKE '%HEARTBEAT%'
                   AND UPPER(p.object_name) NOT LIKE '%GG_CHKPT%'
                   AND UPPER(p.object_name) NOT LIKE '%CHKPT%'
                   AND UPPER(NVL(p.object_owner, 'X')) NOT LIKE '%GGADMIN%'),
               (SELECT MAX(p.object_owner || '.' || p.object_name)
                  FROM v\$sql_plan p
                 WHERE p.sql_id = s.sql_id
                   AND p.child_number = s.sql_child_number
                   AND p.object_type LIKE 'TABLE%'
                   AND p.object_name IS NOT NULL
                   AND UPPER(p.object_name) NOT LIKE '%HEARTBEAT%'
                   AND UPPER(p.object_name) NOT LIKE '%GG_CHKPT%'
                   AND UPPER(p.object_name) NOT LIKE '%CHKPT%'
                   AND UPPER(NVL(p.object_owner, 'X')) NOT LIKE '%GGADMIN%'),
               (SELECT MAX(ix.table_owner || '.' || ix.table_name)
                  FROM v\$sql_plan p
                  JOIN dba_indexes ix
                    ON ix.owner = p.object_owner AND ix.index_name = p.object_name
                 WHERE p.sql_id = s.sql_id
                   AND p.child_number = s.sql_child_number
                   AND p.object_type LIKE 'INDEX%'
                   AND UPPER(ix.table_name) NOT LIKE '%HEARTBEAT%'
                   AND UPPER(ix.table_name) NOT LIKE '%GG_CHKPT%'
                   AND UPPER(ix.table_name) NOT LIKE '%CHKPT%'
                   AND UPPER(NVL(ix.table_owner, 'X')) NOT LIKE '%GGADMIN%'),
               (SELECT MAX(o.owner || '.' || o.object_name)
                  FROM v\$locked_object lo
                  JOIN dba_objects o ON o.object_id = lo.object_id
                 WHERE lo.session_id = s.sid
                   AND o.object_type = 'TABLE'
                   AND UPPER(o.object_name) NOT LIKE '%HEARTBEAT%'
                   AND UPPER(o.object_name) NOT LIKE '%GG_CHKPT%'
                   AND UPPER(o.object_name) NOT LIKE '%CHKPT%'
                   AND UPPER(NVL(o.owner, 'X')) NOT LIKE '%GGADMIN%'),
               UPPER(REPLACE(REGEXP_SUBSTR(
                   REGEXP_REPLACE(DBMS_LOB.SUBSTR(q.sql_fulltext, 4000, 1), '/\*.*?\*/', ' '),
                   '(UPDATE|DELETE[[:space:]]+FROM|DELETE|INSERT[[:space:]]+INTO|MERGE[[:space:]]+INTO)[[:space:]]+("?[A-Za-z0-9_$#]+"?(\.("?[A-Za-z0-9_$#]+"?))?)',
                   1, 1, 'i', 2
               ), '"', '')),
               'N/A'
           ) || '|' ||
           NVL(s.event, '-') || '|' || NVL(s.wait_class, '-') || '|' ||
           NVL(s.seconds_in_wait, 0) || '|' || NVL(s.last_call_et, 0) || '|' ||
           REPLACE(REPLACE(REPLACE(SUBSTR(DBMS_LOB.SUBSTR(q.sql_fulltext, 300, 1), 1, 180), CHR(10), ' '), CHR(13), ' '), '|', ' ')
    FROM v\$session s
    JOIN v\$sql q ON s.sql_id = q.sql_id AND s.sql_child_number = q.child_number
    WHERE s.status = 'ACTIVE'
      AND s.sql_id IS NOT NULL
      AND UPPER(DBMS_LOB.SUBSTR(q.sql_fulltext, 400, 1)) NOT LIKE '%HEARTBEAT%'
      AND UPPER(DBMS_LOB.SUBSTR(q.sql_fulltext, 400, 1)) NOT LIKE '%GG_CHKPT%'
      AND UPPER(DBMS_LOB.SUBSTR(q.sql_fulltext, 400, 1)) NOT LIKE '%CHKPT%'
      AND (
          UPPER(NVL(s.username, ' ')) LIKE '%GG%'
          OR s.sid IN (SELECT sid FROM v\$gg_apply_server WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}'))
          OR s.sid IN (SELECT sid FROM v\$gg_apply_coordinator WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}'))
          OR s.sid IN (SELECT sid FROM v\$gg_apply_receiver WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}'))
      )
    ORDER BY s.last_call_et DESC
) WHERE ROWNUM <= 25;
SPOOL OFF

-- 19. Uncommitted Transactions w/ Locked Table Name (V$SESSION + V$TRANSACTION + V$LOCKED_OBJECT)
SPOOL ${CUR_STATS_DIR}/19_uncommitted_txns.psv
SELECT * FROM (
    SELECT s.sid || '|' || s.serial# || '|' || s.username || '|' ||
           NVL(s.action, '-') || '|' ||
           NVL((SELECT MAX(o.owner || '.' || o.object_name)
                  FROM v\$locked_object lo
                  JOIN dba_objects o ON o.object_id = lo.object_id
                 WHERE lo.session_id = s.sid
                   AND o.object_type = 'TABLE'
                   AND UPPER(o.object_name) NOT LIKE '%HEARTBEAT%'
                   AND UPPER(o.object_name) NOT LIKE '%GG_CHKPT%'
                   AND UPPER(o.object_name) NOT LIKE '%CHKPT%'
                   AND UPPER(NVL(o.owner, 'X')) NOT LIKE '%GGADMIN%'), 'N/A') || '|' ||
           TO_CHAR(t.start_date, 'DD-MON-YYYY HH24:MI:SS') || '|' ||
           t.status || '|' || NVL(t.used_urec, 0)
    FROM v\$session s
    JOIN v\$transaction t ON s.saddr = t.ses_addr
    WHERE s.username IS NOT NULL
      AND UPPER(NVL(s.action, ' ')) NOT LIKE '%HEARTBEAT%'
    ORDER BY t.start_time ASC
) WHERE ROWNUM <= 25;
SPOOL OFF

-- 20. Running Long Operations (V$SESSION_LONGOPS)
SPOOL ${CUR_STATS_DIR}/20_longops.psv
SELECT NVL(sql_id, '-') || '|' || sid || '|' || opname || '|' ||
       TO_CHAR(start_time, 'DD-MON HH24:MI:SS') || '|' ||
       totalwork || '|' || sofar || '|' ||
       TO_CHAR(CASE WHEN totalwork > 0 THEN (sofar / totalwork) * 100 ELSE 0 END, 'FM990.00') || '%|' ||
       TO_CHAR(SYSDATE + NVL(time_remaining, 0) / 86400, 'DD-MON HH24:MI:SS')
FROM v\$session_longops
WHERE totalwork > sofar
  AND (UPPER(username) LIKE 'SYS%' OR UPPER(username) LIKE '%GG%')
ORDER BY start_time;
SPOOL OFF

-- 20b. Active Database Backup Detection (RMAN Status + Longops + Hot Tablespace Backup + RMAN Sessions)
SPOOL ${CUR_STATS_DIR}/20b_active_backups.psv
SELECT 'RMAN_LONGOP|' || sid || '|' || opname || '|' ||
       TO_CHAR(CASE WHEN totalwork > 0 THEN (sofar / totalwork) * 100 ELSE 0 END, 'FM990.00') || '% DONE|' ||
       'Start=' || TO_CHAR(start_time, 'DD-MON HH24:MI') || ' EstEnd=' || TO_CHAR(SYSDATE + NVL(time_remaining, 0) / 86400, 'DD-MON HH24:MI:SS')
FROM v\$session_longops
WHERE totalwork > sofar
  AND (UPPER(opname) LIKE '%RMAN%' OR UPPER(opname) LIKE '%BACKUP%')
UNION ALL
SELECT 'RMAN_STATUS|' || NVL(TO_CHAR(session_recid), '-') || '|' || NVL(operation, 'BACKUP') || ' (' || NVL(object_type, 'DB') || ')|' ||
       status || '|' || 'Start=' || TO_CHAR(start_time, 'DD-MON HH24:MI:SS')
FROM v\$rman_status
WHERE UPPER(status) = 'RUNNING'
UNION ALL
SELECT 'HOT_BACKUP|' || COUNT(*) || ' file(s)|ALTER TABLESPACE BEGIN BACKUP ACTIVE|ACTIVE|Since=' || TO_CHAR(MIN(time), 'DD-MON HH24:MI:SS')
FROM v\$backup
WHERE UPPER(status) = 'ACTIVE'
HAVING COUNT(*) > 0
UNION ALL
SELECT 'RMAN_SESSION|' || sid || '|' || NVL(program, 'RMAN') || ' / ' || NVL(module, '-') || '|ACTIVE (' || NVL(event, '-') || ')|Elap=' || NVL(last_call_et, 0) || 's'
FROM v\$session
WHERE status = 'ACTIVE'
  AND (UPPER(NVL(program, ' ')) LIKE '%RMAN%' OR UPPER(NVL(module, ' ')) LIKE '%BACKUP%' OR UPPER(NVL(client_info, ' ')) LIKE '%RMAN%');
SPOOL OFF

-- 25. Zero-Wait Historical Rate: Coordinator Startup Time, Uptime & Cumulative Applied
SPOOL ${CUR_STATS_DIR}/25_hist_coord_uptime.psv
SELECT NVL(TO_CHAR(startup_time, 'DD-MON-YYYY HH24:MI:SS'), 'N/A') || '|' ||
       NVL(ROUND((SYSDATE - startup_time) * 86400), 0) || '|' ||
       NVL(total_applied, 0) || '|' ||
       state || '|' ||
       NVL(ROUND((CAST(SYSDATE AS DATE) - CAST(lwm_message_create_time AS DATE)) * 86400, 2), 0)
FROM v\$gg_apply_coordinator
WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}');
SPOOL OFF

-- 26. Zero-Wait Historical Heartbeat Velocity (Last ${CUR_HRS}h; gracefully skipped if table absent)
SPOOL ${CUR_STATS_DIR}/26_hist_hb_vel.psv
SELECT ROUND((CAST(heartbeat_received_ts AS DATE) - TO_DATE('1970-01-01','YYYY-MM-DD')) * 86400) || '|' ||
       ROUND((CAST(incoming_heartbeat_ts AS DATE) - TO_DATE('1970-01-01','YYYY-MM-DD')) * 86400) || '|' ||
       ROUND(
           EXTRACT(DAY    FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 86400 +
           EXTRACT(HOUR   FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 3600 +
           EXTRACT(MINUTE FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 60 +
           EXTRACT(SECOND FROM (heartbeat_received_ts - incoming_heartbeat_ts)), 2
       ) || '|' ||
       ROUND(
           EXTRACT(DAY    FROM (heartbeat_received_ts - COALESCE(incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts))) * 86400 +
           EXTRACT(HOUR   FROM (heartbeat_received_ts - COALESCE(incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts))) * 3600 +
           EXTRACT(MINUTE FROM (heartbeat_received_ts - COALESCE(incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts))) * 60 +
           EXTRACT(SECOND FROM (heartbeat_received_ts - COALESCE(incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts))), 2
       ) || '|' ||
       TO_CHAR(FROM_TZ(CAST(heartbeat_received_ts AS TIMESTAMP), 'UTC') AT TIME ZONE 'US/Eastern', 'DD-MON HH24') || ':00'
FROM ${LAG_HB_TABLE:-C##GGADMIN.HEARTBEAT_HISTORY}
WHERE UPPER(incoming_replicat) = UPPER('${CUR_REP_SHORT}')
  AND heartbeat_received_ts >= CAST(SYSTIMESTAMP AT TIME ZONE 'UTC' AS TIMESTAMP) - NUMTODSINTERVAL(${CUR_HRS}, 'HOUR')
ORDER BY heartbeat_received_ts ASC;
SPOOL OFF

-- 27. Current DB Memory Parameters (Cached locally for post-export Prod comparison - NO Prod DB login!)
SPOOL ${CUR_STATS_DIR}/27_cur_db_mem_raw.psv
SELECT name || '|' || NVL(value, '0') || '|' || NVL(display_value, NVL(value, '0'))
FROM v\$parameter
WHERE LOWER(name) IN (
    'sga_max_size','sga_target','streams_pool_size','db_cache_size',
    'shared_pool_size','large_pool_size','pga_aggregate_target',
    'pga_aggregate_limit','memory_target','memory_max_target',
    'processes','open_cursors','undo_retention'
)
ORDER BY name;
SPOOL OFF

EXIT
EOF_CUR_SQL

            chmod 600 "${CUR_SQL_FILE}"

            "${SQLPLUS_BIN}" -s /nolog @"${CUR_SQL_FILE}" > "${CUR_ERR_LOG}" 2>&1
            CUR_RC=$?
            rm -f "${CUR_SQL_FILE}"

            if [ ${CUR_RC} -ne 0 ] || ! grep "^DB_CONNECTED|" "${CUR_STATS_DIR}/00_db_conn_meta.psv" >/dev/null 2>&1; then
                print_alert "STATUS: UNSUCCESSFUL (Target DB query session failed or did not connect!)"
                cat "${CUR_ERR_LOG}"
                [ -s "${CUR_STATS_DIR}/00_db_conn_meta.psv" ] && cat "${CUR_STATS_DIR}/00_db_conn_meta.psv"
                echo ""
                continue
            fi

            for _PF in "${CUR_STATS_DIR}"/*.psv; do
                if [ -f "${_PF}" ]; then
                    awk 'NF > 0 && /\|/ && !/^(ORA-|SP2-)/' "${_PF}" > "${_PF}.clean"
                    mv "${_PF}.clean" "${_PF}"
                fi
            done

            # 12b2. Automatic 5-second Micro-Probe if an Active Transaction is Executing (Answers: "Is it moving?")
            _HAS_ACT_TXN=0
            if [ -s "${CUR_STATS_DIR}/15b_current_txn_detail.psv" ]; then
                awk -F'|' '$4 ~ /EXECUTE/ || ($12+0) > 0 { found=1; exit } END { exit (found ? 0 : 1) }' "${CUR_STATS_DIR}/15b_current_txn_detail.psv" && _HAS_ACT_TXN=1
            fi
            if [ "${_HAS_ACT_TXN}" -eq 1 ]; then
                echo ">>> [Step 3/3] Active transaction detected on ${CUR_APPLY_NAME} -- running quick 5s movement probe..."
                sleep 5
                _P2_SQL="${WORKDIR}/_cur_probe2_${CUR_RUN_TS}.sql"
                cat << EOF_P2_SQL > "${_P2_SQL}"
WHENEVER OSERROR EXIT FAILURE
WHENEVER SQLERROR EXIT SQL.SQLCODE
SET ECHO OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 4000
SET TRIMSPOOL ON TAB OFF TERMOUT OFF COLSEP '|' NUMWIDTH 20
SET DEFINE OFF
CONNECT ${LAG_CONN_STR}
WHENEVER SQLERROR CONTINUE
SPOOL ${CUR_STATS_DIR}/15c_current_txn_probe2.psv
SELECT a.server_id || '|' || a.sid || '|' || a.state || '|' ||
       NVL(a.transaction_id, '-') || '|' || NVL(a.message_sequence, 0) || '|' ||
       NVL(a.total_messages_applied, 0) || '|' || NVL(tx.used_urec, 0) || '|' ||
       ROUND(NVL(tx.used_ublk, 0) * NVL((SELECT TO_NUMBER(value) FROM v\$parameter WHERE name = 'db_block_size'), 8192) / 1048576, 2) || '|' ||
       NVL(ses.sql_id, '-') || '|' || NVL(ses.event, '-') || '|' ||
       NVL(TO_CHAR(ses.blocking_session), '-') || '|' ||
       NVL(q.buffer_gets, 0) || '|' || NVL(q.rows_processed, 0) || '|' || NVL(q.executions, 0) || '|' ||
       ROUND((SYSDATE - TO_DATE('1970-01-01','YYYY-MM-DD')) * 86400)
FROM v\$gg_apply_server a
LEFT JOIN v\$session ses ON ses.sid = a.sid AND ses.serial# = a.serial#
LEFT JOIN v\$transaction tx ON tx.ses_addr = ses.saddr
LEFT JOIN v\$sql q ON q.sql_id = ses.sql_id AND q.child_number = ses.sql_child_number
WHERE UPPER(a.apply_name) = UPPER('${CUR_APPLY_NAME}')
ORDER BY a.server_id;
SPOOL OFF
EXIT
EOF_P2_SQL
                chmod 600 "${_P2_SQL}"
                "${SQLPLUS_BIN}" -s /nolog @"${_P2_SQL}" > /dev/null 2>&1
                rm -f "${_P2_SQL}"
                if [ -f "${CUR_STATS_DIR}/15c_current_txn_probe2.psv" ]; then
                    awk 'NF > 0 && /\|/ && !/^(ORA-|SP2-)/' "${CUR_STATS_DIR}/15c_current_txn_probe2.psv" > "${CUR_STATS_DIR}/15c_current_txn_probe2.psv.clean"
                    mv "${CUR_STATS_DIR}/15c_current_txn_probe2.psv.clean" "${CUR_STATS_DIR}/15c_current_txn_probe2.psv"
                fi
            else
                echo ">>> [Step 3/3] Analyzing Streams Pool, Historical Speed & Transaction Progress..."
            fi

            # Run embedded Perl analyzers
            if [ -x "/usr/bin/perl" ]; then
                /usr/bin/perl "${WORKDIR}/analyze_streams_pool.pl" \
                    "${CUR_STATS_DIR}" "${CUR_REP_SHORT}" "${CUR_APPLY_NAME}" \
                    "${CUR_STATS_DIR}/04b_streams_recommendation.psv"
                /usr/bin/perl "${WORKDIR}/analyze_hist_velocity.pl" \
                    "${CUR_STATS_DIR}" "${CUR_REP_SHORT}" "${CUR_APPLY_NAME}" "${CUR_HRS}"
                /usr/bin/perl "${WORKDIR}/analyze_txn_progress.pl" \
                    "${CUR_STATS_DIR}" "${CUR_REP_SHORT}" "${CUR_APPLY_NAME}" "5"
            fi

            # Remember stale / high-DML non-heartbeat tables for Option [14] Generate Table Stats
            if [ -s "${CUR_STATS_DIR}/17_stale_stats.psv" ]; then
                awk -F'|' 'NF >= 5 { t=toupper($1"."$2); if (t !~ /HEARTBEAT|GG_CHKPT|CHKPT|GGADMIN/) print t }' "${CUR_STATS_DIR}/17_stale_stats.psv" >> "${WORKDIR}/recent_tables.txt"
            fi

            # ------------------------------------------------------------------
            # Evaluate Active Table, True Lag (Time Since Chkpt), DO-NOT-RESTART & Build Upfront RED Alerts
            # ------------------------------------------------------------------
            _ALERTS_PSV="${CUR_STATS_DIR}/00_active_alerts.psv"
            cat /dev/null > "${_ALERTS_PSV}"

            # Detect primary active lagging table
            ACTIVE_LAG_TABLE=""
            if [ -s "${CUR_STATS_DIR}/15b_current_txn_detail.psv" ]; then
                ACTIVE_LAG_TABLE=`awk -F'|' 'NF >= 16 && ($4 ~ /EXECUTE/ || ($12+0) > 0) && $16 ~ /^[A-Z0-9_$#]+\.[A-Z0-9_$#]+$/ && $16 !~ /^(SYS\.|SYSTEM\.|.*HEARTBEAT|.*GG_CHKPT|.*CHKPT|.*GGADMIN)/ { print $16; exit }' "${CUR_STATS_DIR}/15b_current_txn_detail.psv"`
            fi
            if [ -z "${ACTIVE_LAG_TABLE}" ] && [ -s "${CUR_STATS_DIR}/18_active_sessions.psv" ]; then
                ACTIVE_LAG_TABLE=`awk -F'|' 'NF >= 6 && $6 ~ /^[A-Z0-9_$#]+\.[A-Z0-9_$#]+$/ && $6 !~ /^(SYS\.|SYSTEM\.|.*HEARTBEAT|.*GG_CHKPT|.*CHKPT|.*GGADMIN)/ { print $6; exit }' "${CUR_STATS_DIR}/18_active_sessions.psv"`
            fi
            if [ -z "${ACTIVE_LAG_TABLE}" ] && [ -s "${CUR_STATS_DIR}/19_uncommitted_txns.psv" ]; then
                ACTIVE_LAG_TABLE=`awk -F'|' 'NF >= 5 && $5 ~ /^[A-Z0-9_$#]+\.[A-Z0-9_$#]+$/ && $5 !~ /^(SYS\.|SYSTEM\.|.*HEARTBEAT|.*GG_CHKPT|.*CHKPT|.*GGADMIN)/ { print $5; exit }' "${CUR_STATS_DIR}/19_uncommitted_txns.psv"`
            fi
            if [ -z "${ACTIVE_LAG_TABLE}" ] && [ -s "${CUR_STATS_DIR}/16_table_stats.psv" ]; then
                ACTIVE_LAG_TABLE=`awk -F'|' 'NR==1 && NF >= 2 { print $1"."$2 }' "${CUR_STATS_DIR}/16_table_stats.psv"`
            fi

            # Parse Checkpoint Lag, Time Since Chkpt (MOST IMPORTANT!), True Lag, Frozen Flag & Behind Count
            _CHK_LAG_SEC=0
            _CHK_SINCE_SEC=0
            _CHK_BEHIND=0
            _CHK_FROZEN=0
            _CHK_STAT=""
            _CHK_TS="N/A"
            _CHK_LAG_HMS="N/A"
            _CHK_SINCE_HMS="N/A"
            _CHK_TRUE_HMS="N/A"
            if [ -s "${CUR_STATS_DIR}/00_chkpt_assessment.psv" ]; then
                _CHK_STAT=`awk -F'|' 'NR==1 {print $2}' "${CUR_STATS_DIR}/00_chkpt_assessment.psv"`
                _CHK_TS=`awk -F'|' 'NR==1 {print $6}' "${CUR_STATS_DIR}/00_chkpt_assessment.psv"`
                _CHK_LAG_HMS=`awk -F'|' 'NR==1 {print $7}' "${CUR_STATS_DIR}/00_chkpt_assessment.psv"`
                _CHK_SINCE_HMS=`awk -F'|' 'NR==1 {print $8}' "${CUR_STATS_DIR}/00_chkpt_assessment.psv"`
                _CHK_BEHIND=`awk -F'|' 'NR==1 {print ($11 ~ /^[0-9]+$/ ? $11+0 : 0)}' "${CUR_STATS_DIR}/00_chkpt_assessment.psv"`
                _CHK_SINCE_SEC=`awk -F'|' 'NR==1 {print ($15 ~ /^[0-9]+$/ ? $15+0 : 0)}' "${CUR_STATS_DIR}/00_chkpt_assessment.psv"`
                _CHK_TRUE_HMS=`awk -F'|' 'NR==1 {print $16}' "${CUR_STATS_DIR}/00_chkpt_assessment.psv"`
                _CHK_FROZEN=`awk -F'|' 'NR==1 {print ($17 ~ /^[0-9]+$/ ? $17+0 : 0)}' "${CUR_STATS_DIR}/00_chkpt_assessment.psv"`
                _CHK_LAG_SEC=`echo "${_CHK_LAG_HMS}" | awk -F':' 'NF==3 {print ($1*3600)+($2*60)+$3; exit} {print 0}'`
            fi
            _MAX_SESS_ELAP=0
            if [ -s "${CUR_STATS_DIR}/18_active_sessions.psv" ]; then
                _MAX_SESS_ELAP=`awk -F'|' 'NF>=10 {if ($10+0 > m) m=$10+0} END {print m+0}' "${CUR_STATS_DIR}/18_active_sessions.psv"`
            fi
            _MAX_UNDO_REC=0
            if [ -s "${CUR_STATS_DIR}/19_uncommitted_txns.psv" ]; then
                _MAX_UNDO_REC=`awk -F'|' 'NF>=8 {if ($8+0 > m) m=$8+0} END {print m+0}' "${CUR_STATS_DIR}/19_uncommitted_txns.psv"`
            fi
            _DML_RATE_S=0
            if [ -s "${CUR_STATS_DIR}/00_hist_vel_summary.psv" ]; then
                _DML_RATE_S=`awk -F'|' '/Table DML Avg Rate/ { if (match($2, /\([0-9.]+ rows\/sec\)/)) { s=substr($2, RSTART+1, RLENGTH-11); print int(s+0); exit } } END { print 0 }' "${CUR_STATS_DIR}/00_hist_vel_summary.psv" | head -n 1`
            fi

            # 0) CRITICAL DO-NOT-RESTART ALERT (Topmost priority if big txn is in progress!)
            if [ -s "${CUR_STATS_DIR}/00_donot_restart.psv" ]; then
                _DNR_MSG=`awk -F'|' 'NR==1 {print $17}' "${CUR_STATS_DIR}/00_donot_restart.psv"`
                echo "CRITICAL|DO NOT RESTART|${_DNR_MSG}" >> "${_ALERTS_PSV}"
            fi

            # Compute exact hours heartbeat has not arrived from Source
            _HB_AGE_HRS=`awk -v s="${_CHK_SINCE_SEC}" 'BEGIN { printf "%.2f", s / 3600.0 }'`
            _ACT_TXN_TAG=""
            if [ -s "${CUR_STATS_DIR}/15b_current_txn_detail.psv" ]; then
                _ACT_TXN_TAG=`awk -F'|' '($4 ~ /EXECUTE/ || ($12+0) > 0) && $5 != "-" { printf "TXN_ID=%s on %s", $5, $16; exit }' "${CUR_STATS_DIR}/15b_current_txn_detail.psv"`
            fi

            # 1) HIGH LAG / STALE HEARTBEAT ALERT (Prioritizes Time Since Chkpt over deceptive Checkpoint Lag!)
            if [ "${_CHK_STAT}" = "ABENDED" ] || [ "${_CHK_STAT}" = "STOPPED" ]; then
                echo "CRITICAL|REPLICAT STATUS|${CUR_REP_SHORT} is ${_CHK_STAT}! Heartbeat NOT arrived from Source for ${_CHK_SINCE_HMS} (${_HB_AGE_HRS} hrs; Last Commit: ${_CHK_TS}; ${_CHK_BEHIND} trail file(s) behind peers)!" >> "${_ALERTS_PSV}"
            elif [ "${_CHK_SINCE_SEC}" -ge 300 ] || [ "${_CHK_LAG_SEC}" -ge 1800 ] || [ "${_CHK_BEHIND}" -ge 2 ]; then
                if [ "${_CHK_FROZEN}" -eq 1 ] || [ "${_CHK_SINCE_SEC}" -ge 300 ]; then
                    echo "CRITICAL|STALE HEARTBEAT / LAG|Heartbeat has NOT arrived from Source for ${_CHK_SINCE_HMS} (~${_HB_AGE_HRS} hrs; Last Commit/HB: ${_CHK_TS}; True Lag ~${_CHK_TRUE_HMS}; ${_CHK_BEHIND} trail file(s) behind)! OGG Checkpoint Lag (${_CHK_LAG_HMS}) is FROZEN/DECEPTIVE -- trails are read serially so current big txn (${_ACT_TXN_TAG:-open txn}) blocks newer heartbeats until it commits!" >> "${_ALERTS_PSV}"
                else
                    echo "ALERT|HIGH LAG|${CUR_REP_SHORT} Time Since Chkpt: ${_CHK_SINCE_HMS} (${_HB_AGE_HRS} hrs) | True Lag ~${_CHK_TRUE_HMS} (Last Commit: ${_CHK_TS}; ${_CHK_BEHIND} trail file(s) behind peers)." >> "${_ALERTS_PSV}"
                fi
            fi

            # 1b) Active Transaction Movement Status Alert (if STALLED or SLOW SCAN)
            if [ -s "${CUR_STATS_DIR}/00_txn_movement.psv" ]; then
                _MV_ST=`awk -F'|' 'NR==1 {print $2}' "${CUR_STATS_DIR}/00_txn_movement.psv"`
                _MV_DT=`awk -F'|' 'NR==1 {print $3}' "${CUR_STATS_DIR}/00_txn_movement.psv"`
                case "${_MV_ST}" in
                    STALLED*|SLOW*)
                        echo "CRITICAL|TXN MOVEMENT|${_MV_ST}: ${_MV_DT}" >> "${_ALERTS_PSV}"
                        ;;
                esac
            fi

            # 2) ABEND / Restart Alert (Only flag CRITICAL/WARNING when actively behind restart or currently DOWN!)
            _IS_BEHIND_RESTART=0
            if [ "${_CHK_STATUS}" = "ABENDED" ] || [ "${_CHK_STATUS}" = "STOPPED" ]; then
                _IS_BEHIND_RESTART=1
            elif [ -s "${CUR_STATS_DIR}/00_chkpt_assessment.psv" ]; then
                _SA_CHK_A=`awk -F'|' 'NR==1 {print $18+0}' "${CUR_STATS_DIR}/00_chkpt_assessment.psv"`
                [ "${_SA_CHK_A}" -eq 1 ] && _IS_BEHIND_RESTART=1
            fi
            if [ -s "${CUR_STATS_DIR}/00_abend_impact_summary.psv" ]; then
                _ABI_MODE=`awk -F'|' 'NR==1 {print $12}' "${CUR_STATS_DIR}/00_abend_impact_summary.psv"`
                _ABI_LINE=`awk -F'|' 'NR==1 {print $10}' "${CUR_STATS_DIR}/00_abend_impact_summary.psv"`
                if [ "${_ABI_MODE}" != "HISTORICAL_RECOVERED" ]; then
                    echo "CRITICAL|ABEND/RESTART IMPACT|${_ABI_LINE}" >> "${_ALERTS_PSV}"
                fi
            elif [ -s "${CUR_STATS_DIR}/00_abend_impact.psv" ] && [ "${_IS_BEHIND_RESTART}" -eq 1 ]; then
                _ABI_LINE=`awk -F'|' 'NR==1 {print $9}' "${CUR_STATS_DIR}/00_abend_impact.psv"`
                echo "CRITICAL|ABEND/RESTART IMPACT|${_ABI_LINE}" >> "${_ALERTS_PSV}"
            elif [ -s "${CUR_STATS_DIR}/00_abend_events.psv" ] && [ "${_IS_BEHIND_RESTART}" -eq 1 ]; then
                _AB_LINE=`awk -F'|' 'NR==1 { printf "[%s] Down=%s Up=%s (%s)", $2, $3, $4, $7 }' "${CUR_STATS_DIR}/00_abend_events.psv"`
                echo "WARNING|ABEND / RESTART|Recent ABEND/STOP/RESTART event detected in ${CUR_REP_SHORT}: ${_AB_LINE}" >> "${_ALERTS_PSV}"
            fi

            # 3) Wait-on-Memory & Disk Spill Alert
            _HAS_MEM_WAIT=0
            [ -s "${CUR_STATS_DIR}/01_mem_waits.psv" ] && _HAS_MEM_WAIT=1
            _SPILL_TXN_CNT=0
            [ -s "${CUR_STATS_DIR}/01b_apply_spill_txn.psv" ] && _SPILL_TXN_CNT=`wc -l < "${CUR_STATS_DIR}/01b_apply_spill_txn.psv" | tr -d ' \t'`
            _HAS_IND_SPILL=0
            if [ -s "${CUR_STATS_DIR}/01c_spill_indicators.psv" ]; then
                grep -E "^(QUEUE_SPILL|SGA_SPILL)\||SPILL" "${CUR_STATS_DIR}/01c_spill_indicators.psv" >/dev/null 2>&1 && _HAS_IND_SPILL=1
            fi
            if [ "${_HAS_MEM_WAIT}" -eq 1 ] && { [ "${_SPILL_TXN_CNT}" -gt 0 ] || [ "${_HAS_IND_SPILL}" -eq 1 ]; }; then
                echo "CRITICAL|MEMORY + DISK SPILL|WAIT-ON-MEMORY PRESSURE IS CAUSING DISK SPILL TO SYSAUX (${_SPILL_TXN_CNT} spilled txn(s)) for ${CUR_APPLY_NAME}!" >> "${_ALERTS_PSV}"
            elif [ "${_HAS_MEM_WAIT}" -eq 1 ]; then
                echo "ALERT|WAIT FOR MEMORY|Receiver for ${CUR_APPLY_NAME} is in 'Waiting for memory' state (NO disk spill yet; backlog held in SGA Streams Pool)." >> "${_ALERTS_PSV}"
            elif [ "${_SPILL_TXN_CNT}" -gt 0 ] || [ "${_HAS_IND_SPILL}" -eq 1 ]; then
                echo "ALERT|DISK SPILL|Disk spill detected in SYSAUX (${_SPILL_TXN_CNT} spilled txn(s) in DBA_APPLY_SPILL_TXN) for ${CUR_APPLY_NAME}!" >> "${_ALERTS_PSV}"
            fi

            # 4) Streams Pool Saturation Alert
            if [ -s "${CUR_STATS_DIR}/04_streams_pool.psv" ]; then
                _SP_PCT_INT=`awk -F'|' 'NR==1 {print int($3+0)}' "${CUR_STATS_DIR}/04_streams_pool.psv"`
                _SP_USED_S=`awk -F'|' 'NR==1 {printf "%s / %s GB (%s%%)", $2, $1, $3}' "${CUR_STATS_DIR}/04_streams_pool.psv"`
                if [ "${_SP_PCT_INT}" -ge 85 ]; then
                    echo "CRITICAL|STREAMS POOL|Streams Pool SATURATED at ${_SP_USED_S}! Cap MAX_SGA_SIZE (avoid INFINITE), check stale table stats/indexes, KEYCOLS & rebalance idle Replicats." >> "${_ALERTS_PSV}"
                elif [ "${_SP_PCT_INT}" -ge 70 ]; then
                    echo "WARNING|STREAMS POOL|Streams Pool usage elevated at ${_SP_USED_S}." >> "${_ALERTS_PSV}"
                fi
            fi

            # 5) Active Backup in Progress Alert
            if [ -s "${CUR_STATS_DIR}/20b_active_backups.psv" ]; then
                _BKP_CNT=`wc -l < "${CUR_STATS_DIR}/20b_active_backups.psv" | tr -d ' \t'`
                _BKP_TOP=`awk -F'|' 'NR==1 { printf "%s (%s - %s)", $3, $4, $5 }' "${CUR_STATS_DIR}/20b_active_backups.psv"`
                echo "ALERT|BACKUP IN PROGRESS|${_BKP_CNT} DB Backup process(es) active: ${_BKP_TOP} -- competes with Redo/Apply I/O!" >> "${_ALERTS_PSV}"
            fi

            # 6) DBA_APPLY_ERROR Alert
            if [ -s "${CUR_STATS_DIR}/10_apply_errors.psv" ]; then
                _ERR_CNT=`wc -l < "${CUR_STATS_DIR}/10_apply_errors.psv" | tr -d ' \t'`
                echo "CRITICAL|DB APPLY ERRORS|${_ERR_CNT} error(s) found in DBA_APPLY_ERROR for ${CUR_APPLY_NAME}!" >> "${_ALERTS_PSV}"
            fi

            # 7) Stale Stats Alert
            if [ -s "${CUR_STATS_DIR}/17_stale_stats.psv" ]; then
                _STALE_CNT=`awk -F'|' '$5=="YES" || ($9+0) >= 10 {c++} END {print c+0}' "${CUR_STATS_DIR}/17_stale_stats.psv"`
                if [ "${_STALE_CNT}" -gt 0 ]; then
                    echo "WARNING|STALE TABLE STATS|${_STALE_CNT} active table(s) have STALE optimizer stats (>=10% change) - run Option [14]!" >> "${_ALERTS_PSV}"
                fi
            fi

            # 8) KEYCOLS & Disable Constraints Speedup Recommendation Trigger
            NEED_KEYCOL_REC=0
            if [ "${_CHK_SINCE_SEC}" -ge 1800 ] || [ "${_CHK_LAG_SEC}" -ge 1800 ] || [ "${_CHK_BEHIND}" -ge 2 ] || [ "${_MAX_SESS_ELAP}" -ge 1800 ] || [ "${_MAX_UNDO_REC}" -ge 100000 ]; then
                if [ "${_DML_RATE_S}" -lt 100 ] || [ "${_MAX_SESS_ELAP}" -ge 600 ]; then
                    NEED_KEYCOL_REC=1
                    echo "ALERT|SPEEDUP RECOMMENDATION|Big lag (Time Since Chkpt: ${_CHK_SINCE_HMS}) / slow apply on [${ACTIVE_LAG_TABLE:-target table}]! Employ KEYCOLS + DISABLE CONSTRAINTS (guided advisor available after export)." >> "${_ALERTS_PSV}"
                fi
            fi

            _LIVE_RPT_FILE="${CUR_STATS_DIR}/live_diagnostics_report.txt"
            _LIVE_RPT_TS=`date "+%a %d-%b-%Y %H:%M:%S %Z"`
            {
            echo ""
            echo "=========================================================================="
            echo " LIVE DIAGNOSTICS REPORT: ${CUR_REP_SHORT} (${CUR_APPLY_NAME}) | Mode: ${CUR_REP_MODE} | Window: Last ${CUR_HRS}h"
            echo " Report Time: ${_LIVE_RPT_TS} | Deployment: ${DEPLOYMENT} | Target DB: ${DB_VFY_INST:-N/A}/${DB_VFY_CON:-N/A} (${DB_VFY_USER:-N/A})"
            echo "=========================================================================="

            # --- [00-DNR] DEDICATED CRITICAL DO-NOT-RESTART BANNER (WHEN BIG TXN IS IN PROGRESS) ---
            if [ -s "${CUR_STATS_DIR}/00_donot_restart.psv" ]; then
                echo ""
                print_alert_banner "!!! DO NOT RESTART ${CUR_REP_SHORT} -- BIG TRANSACTION CURRENTLY IN PROGRESS !!!"
                awk -F'|' -v red="${C_RED}" -v bg="${C_RED_BG}" -v rst="${C_RST}" '{
                    printf "%s  Active TXN#        : TXN_ID=%s  (DB XID: %s)  |  SID=%s, SERIAL#=%s%s\n", red, $2, $3, $4, $5, rst
                    printf "%s  SQL_ID / Table     : %s  on  %s%s\n", red, $6, $7, rst
                    printf "%s  Already Running    : %s  (Started: %s)%s\n", red, $9, $8, rst
                    printf "%s  Uncommitted Work   : %s Undo Records (%s)  |  %s LCRs Applied (Buffered: %s)%s\n", red, $10, $11, $12, $13, rst
                    printf "%s  Live 5s Movement   : %s%s\n", red, $14, rst
                    printf "%s  Current Wait Event : %s  (Blocking SID: %s)%s\n", red, $15, $16, rst
                    printf "%s  REASON NOT TO STOP : %s%s\n", bg, $17, rst
                }' "${CUR_STATS_DIR}/00_donot_restart.psv"
                printf '%s==========================================================================%s\n' "${C_RED}" "${C_RST}"
            fi

            # --- [00] UPFRONT RED ALERTS & WARNINGS SUMMARY ---
            if [ -s "${_ALERTS_PSV}" ]; then
                _TOT_ALERTS=`wc -l < "${_ALERTS_PSV}" | tr -d ' \t'`
                echo ""
                print_alert_banner "!!! ACTIVE ALERTS & WARNINGS SUMMARY (${_TOT_ALERTS} ITEM(S) FOUND) !!!"
                awk -F'|' -v red="${C_RED}" -v bg="${C_RED_BG}" -v rst="${C_RST}" \
                    '{ printf "  %s %-8s %s %s[%-22s] %s%s\n", bg, $1, rst, red, $2, $3, rst }' "${_ALERTS_PSV}"
                printf '%s==========================================================================%s\n' "${C_RED}" "${C_RST}"
            else
                echo ""
                print_ok "No critical alerts or warnings detected for ${CUR_REP_SHORT}."
            fi

            # --- 0a. Checkpoint Status & True Lag Assessment ---
            echo ""
            echo ">>> [0a] CHECKPOINT STATUS & TRUE LAG ASSESSMENT (${CUR_REP_SHORT}):"
            _PAR_YN="NO";  [ "${IS_PARALLEL_REP}" -eq 1 ]   && _PAR_YN="YES"
            _INT_YN="NO";  [ "${IS_INTEGRATED_REP}" -eq 1 ] && _INT_YN="YES"
            echo "    Replicat Mode     : ${CUR_REP_MODE} (Parallel: ${_PAR_YN} | Integrated: ${_INT_YN})"
            if [ -s "${CUR_STATS_DIR}/00_chkpt_assessment.psv" ]; then
                awk -F'|' -v red="${C_RED}" -v bg="${C_RED_BG}" -v grn="${C_GRN}" -v rst="${C_RST}" '{
                    printf "    Status            : %s  (Last Started: %s)\n", $2, $14
                    printf "    Current Trail File: %s  (Seq: %s | RBA: %s)\n", $3, $4, $5
                    printf "    Last Commit / HB  : %s\n", $6
                    if (($15+0) >= 600) {
                        printf "%s    Time Since Chkpt  : %s  |  TRUE EFFECTIVE LAG: ~%s  <-- MOST IMPORTANT!%s\n", red, $8, $16, rst
                    } else {
                        printf "    Time Since Chkpt  : %s  |  True Effective Lag: ~%s\n", $8, $16
                    }
                    if (($17+0) == 1) {
                        printf "%s    OGG Chkpt Lag Col : %s  (FROZEN / DECEPTIVE -- last commit was %s; heartbeats blocked!)%s\n", red, $7, $6, rst
                    } else {
                        printf "    OGG Chkpt Lag Col : %s\n", $7
                    }
                    printf "    Peer Max Trail Seq: %s (on %s | Scope: %s) -> Behind by %s trail file(s)\n", $9, $10, $12, $11
                    if ($13 ~ /^(ABENDED|STOPPED|BEHIND|NOT FOUND)/) {
                        printf "    %s VERDICT %s %s%s%s\n", bg, rst, red, $13, rst
                    } else {
                        printf "    VERDICT           : %s%s%s\n", grn, $13, rst
                    }
                }' "${CUR_STATS_DIR}/00_chkpt_assessment.psv"
            else
                print_warn "Unable to parse checkpoint from adminclient"
            fi

            # Dedicated Old-Heartbeat / Serial Trail Processing Explanation
            if [ "${_CHK_SINCE_SEC}" -ge 300 ] || [ "${_CHK_FROZEN}" -eq 1 ]; then
                echo ""
                print_alert "OLD HEARTBEAT NOTICE: No heartbeat has arrived from Source for ${_CHK_SINCE_HMS} (~${_HB_AGE_HRS} hrs) [Last HB/Commit: ${_CHK_TS}]!"
                printf '%s    Why Heartbeats Are Blocked (Serial Trail Reading):%s
' "${C_RED}" "${C_RST}"
                printf '      - GoldenGate Replicat reads trail files SERIALLY (strictly in order).
'
                printf '      - When a big transaction arrives, Replicat MUST process that big transaction FIRST before reading newer records.
'
                printf '      - The current big transaction (%s) is blocking newer heartbeats waiting behind it in the trail/Streams Pool.
' "${_ACT_TXN_TAG:-currently executing transaction}"
                printf '      - As soon as this big transaction finishes and commits, newer heartbeats will be processed and CHECKPOINT_TS will move forward.
'
            fi

            # --- 0b. Trail File & Peer Replicats Comparison (Includes SINCE_CHKPT!) ---
            echo ""
            echo ">>> [0b] TRAIL FILE COMPARISON (TARGET vs. ALL PEER REPLICATS):"
            if [ -s "${CUR_STATS_DIR}/00_peer_trails.psv" ]; then
                awk -F'|' -v red="${C_RED}" -v rst="${C_RST}" -v warn_sec=300 '
                    function hms_to_sec(t,   a, n) {
                        if (t ~ /^[0-9]+:[0-9][0-9]:[0-9][0-9]$/) {
                            n = split(t, a, ":")
                            if (n == 3) return (a[1] + 0) * 3600 + (a[2] + 0) * 60 + (a[3] + 0)
                        }
                        return -1
                    }
                    BEGIN {
                        printf "    %-11s %-8s %-24s %7s %11s %-20s %-9s %-11s %6s %-6s\n", "REPLICAT", "STATUS", "TRAIL FILE", "SEQNO", "RBA", "CHECKPOINT_TS", "CHK_LAG", "SINCE_CHKPT", "BEHIND", "ROLE"
                        printf "    %-11s %-8s %-24s %7s %11s %-20s %-9s %-11s %6s %-6s\n", "-----------", "--------", "------------------------", "-------", "-----------", "-------------------", "---------", "-----------", "------", "------"
                    }
                    {
                        st = toupper($2)
                        lag_sec   = hms_to_sec($7)
                        since_sec = hms_to_sec($8)
                        beh_num   = ($9 ~ /^[0-9]+$/) ? ($9 + 0) : 0

                        reasons = ""
                        if (st != "RUNNING")       reasons = st
                        if (lag_sec >= warn_sec)   reasons = (reasons != "" ? reasons " | " : "") "HIGH LAG " $7
                        if (since_sec >= warn_sec) reasons = (reasons != "" ? reasons " | " : "") "HIGH SINCE_CHKPT " $8
                        if (beh_num > 0)           reasons = (reasons != "" ? reasons " | " : "") beh_num " TRAIL(S) BEHIND"

                        if (reasons != "") {
                            printf "%s  ! %-11s %-8s %-24s %7s %11s %-20s %-9s %-11s %6s %-6s  <-- [WARNING: %s]%s\n", red, substr($1,1,11), substr($2,1,8), substr($3,1,24), $4, $5, $6, $7, $8, $9, $10, reasons, rst
                        } else {
                            printf "    %-11s %-8s %-24s %7s %11s %-20s %-9s %-11s %6s %-6s\n", substr($1,1,11), substr($2,1,8), substr($3,1,24), $4, $5, $6, $7, $8, $9, $10
                        }
                    }
                ' "${CUR_STATS_DIR}/00_peer_trails.psv"
            else
                echo "    (No peer replicat trail details parsed)"
            fi

            # --- 0c. ABEND / Outage Detection & NEGATIVE IMPACT ON INTERRUPTED TRANSACTIONS ---
            echo ""
            echo ">>> [0c] ABEND / OUTAGE CHECK & NEGATIVE IMPACT ANALYSIS (${CUR_REP_SHORT}):"
            if [ -s "${CUR_STATS_DIR}/00_abend_events.psv" ]; then
                if [ "${_IS_BEHIND_RESTART}" -eq 1 ]; then
                    print_alert "ABEND/STOP/RESTART EVENT(S) FOUND IN ${CUR_REP_SHORT} REPORT (REPLICAT STILL BEHIND RESTART)!"
                    awk -F'|' -v red="${C_RED}" -v rst="${C_RST}" '{ printf "%s    [%s] Down: %-19s -> Up: %-19s (Downtime: %s) | %s: %s%s\n", red, $2, $3, $4, $6, $7, substr($8,1,75), rst }' "${CUR_STATS_DIR}/00_abend_events.psv"
                else
                    print_ok "Historical restart/event found in ${CUR_REP_SHORT} report, but Replicat is RUNNING & caught up past it (NO active impact):"
                    awk -F'|' -v cyn="${C_CYN}" -v rst="${C_RST}" '{ printf "%s    [%s] Down: %-19s -> Up: %-19s (Downtime: %s) | %s: %s%s\n", cyn, $2, $3, $4, $6, $7, substr($8,1,75), rst }' "${CUR_STATS_DIR}/00_abend_events.psv"
                fi
                echo "    Tip: Run Menu Option [13] Investigate ABEND Logs for full report, Admin Server & ggserr.log extracts."
            else
                print_ok "No ABEND or STOP events detected in active report of ${CUR_REP_SHORT}."
            fi
            if [ "${_NEED_ABEND_IMPACT}" -eq 1 ]; then
                printf '    %s[ON-DEMAND AWR CHECK] Detailed ABEND/Restart Negative Impact analysis (rolled-back & replaying DML/undo)%s\n' "${C_CYN}" "${C_RST}"
                printf '    %s                      is skipped here to keep [Step 2/3] fast -- select [y] at the prompt right after this report!%s\n' "${C_CYN}" "${C_RST}"
            fi

            # --- 0d. Historical Replicat Speed & Catch-Up Rate (Zero-Wait!) ---
            if [ -s "${CUR_STATS_DIR}/00_hist_vel_summary.psv" ]; then
                echo ""
                echo ">>> [0d] HISTORICAL REPLICAT SPEED & CATCH-UP RATE (ZERO-WAIT | Last ${CUR_HRS}h):"
                awk -F'|' -v red="${C_RED}" -v rst="${C_RST}" '{
                    if ($2 ~ /FALLING BEHIND|NOT CATCHING UP/) {
                        printf "%s    %-40s : %-32s | %s%s\n", red, $1, $2, $3, rst
                    } else {
                        printf "    %-40s : %-32s | %s\n", $1, $2, $3
                    }
                }' "${CUR_STATS_DIR}/00_hist_vel_summary.psv"
                if [ -s "${CUR_STATS_DIR}/00_hist_hourly.psv" ]; then
                    echo "    --- Historical Hourly Lag Burn Rate (Last 12 Active Hours, EST) ---"
                    awk -F'|' 'BEGIN { printf "    %-14s %7s %10s %10s %10s %12s %10s  %s\n", "HOUR (EST)", "SAMPLES", "START(s)", "END(s)", "MAX(s)", "BURN(s/min)", "SPEED", "TREND"
                                       printf "    %-14s %7s %10s %10s %10s %12s %10s  %s\n", "--------------", "-------", "----------", "----------", "----------", "------------", "----------", "--------------" }
                               { printf "    %-14s %7s %10s %10s %10s %12s %10s  %s\n", $1, $2, $3, $4, $5, $6, $7, $8 }' "${CUR_STATS_DIR}/00_hist_hourly.psv"
                fi
            fi

            # --- 0e. ACTIVE TRANSACTION MOVEMENT & LAST COMPLETED TRANSACTION DETAILS ---
            if [ -s "${CUR_STATS_DIR}/00_txn_movement.psv" ]; then
                echo ""
                echo ">>> [0e] TRANSACTION MOVEMENT CHECK & LAST TRANSACTION DETAILS (${CUR_APPLY_NAME}):"
                awk -F'|' -v red="${C_RED}" -v grn="${C_GRN}" -v bg="${C_RED_BG}" -v rst="${C_RST}" '{
                    if ($2 ~ /^(STALLED|SLOW SQL)/) {
                        printf "    %-38s : %s %s %s | %s%s%s\n", $1, bg, $2, rst, red, $3, rst
                    } else if ($2 ~ /^MOVING/) {
                        printf "    %-38s : %s%-34s%s | %s\n", $1, grn, $2, rst, $3
                    } else {
                        printf "    %-38s : %-34s | %s\n", $1, $2, $3
                    }
                }' "${CUR_STATS_DIR}/00_txn_movement.psv"
                if [ -s "${CUR_STATS_DIR}/00_last_txns.psv" ]; then
                    echo "    --- Recent Completed DML Transactions Processed (Full Date/Time & Rows) ---"
                    awk -F'|' 'BEGIN { printf "    %-18s %-11s %-14s %-28s %-21s %-21s %-10s %s\n", "TXN# (XID)", "SID,SER#", "SQL_ID", "TABLE", "START_DATE_TIME", "END_DATE_TIME", "DURATION", "PROCESSED"
                                       printf "    %-18s %-11s %-14s %-28s %-21s %-21s %-10s %s\n", "------------------", "-----------", "--------------", "----------------------------", "---------------------", "---------------------", "----------", "-------------------------" }
                               { printf "    %-18s %-11s %-14s %-28s %-21s %-21s %-10s %s\n", $1, $2, $3, $4, $5, $6, $7, $8 }' "${CUR_STATS_DIR}/00_last_txns.psv"
                fi
            fi

            # --- 1. Memory Waits & Wait-on-Memory Disk Spill Check ---
            echo ""
            echo ">>> [1] MEMORY WAITS & DISK SPILL PRESSURE CHECK (${CUR_APPLY_NAME}):"
            if [ "${IS_INTEGRATED_REP}" -eq 0 ]; then
                print_bypass "Integrated Apply Memory Wait & SYSAUX Spill checks skipped -- ${CUR_REP_SHORT} is ${CUR_REP_MODE} (not Integrated)."
            else
                if [ -s "${CUR_STATS_DIR}/01_mem_waits.psv" ]; then
                    print_alert "RECEIVER(S) WAITING FOR MEMORY DETECTED!"
                    awk -F'|' -v red="${C_RED}" -v rst="${C_RST}" '{ printf "%s    SID=%-6s SERIAL#=%-7s APPLY=%-16s STATE=%-24s POS=%s%s\n", red, $1, $2, $3, $5, $6, rst }' "${CUR_STATS_DIR}/01_mem_waits.psv"
                else
                    print_ok "No GoldenGate Apply Receivers currently in 'Waiting for memory' state."
                fi

                echo "    --- Disk Spill Under Memory Pressure (DBA_APPLY_SPILL_TXN + Reader/SGA Spill) ---"
                if [ -s "${CUR_STATS_DIR}/01b_apply_spill_txn.psv" ]; then
                    if [ "${_HAS_MEM_WAIT}" -eq 1 ]; then
                        print_alert "WAIT_ON_MEMORY PRESSURE IS ACTIVELY CAUSING DISK SPILL TO SYSAUX! (${_SPILL_TXN_CNT} spilled txn(s))"
                    else
                        print_alert "DISK SPILL DETECTED IN SYSAUX (${_SPILL_TXN_CNT} spilled txn(s) in DBA_APPLY_SPILL_TXN)!"
                    fi
                    awk -F'|' -v red="${C_RED}" -v rst="${C_RST}" \
                        'BEGIN { printf "%s    %-16s %-16s %-22s %12s %-22s%s\n", red, "APPLY_NAME", "TXN_XID", "FIRST_MSG_TS", "SPILLED_MSGS", "SPILL_CREATED", rst }
                         { printf "%s    %-16s %-16s %-22s %12s %-22s%s\n", red, $1, $2, $3, $4, $5, rst }' "${CUR_STATS_DIR}/01b_apply_spill_txn.psv"
                elif [ "${_HAS_IND_SPILL}" -eq 1 ]; then
                    print_alert "DISK SPILL INDICATOR ACTIVE FOR ${CUR_APPLY_NAME} (Queue/Reader/SGA Spill Detected)!"
                    awk -F'|' -v red="${C_RED}" -v rst="${C_RST}" '{ printf "%s    [%s] %s | Value=%s | Extra=%s%s\n", red, $1, $2, $3, $4, rst }' "${CUR_STATS_DIR}/01c_spill_indicators.psv"
                elif [ "${_HAS_MEM_WAIT}" -eq 1 ]; then
                    print_warn "Waiting for memory is ACTIVE, but Disk Spill = 0 right now (transactions held in SGA Streams Pool / eager-streaming; high risk of SYSAUX spill or ORA-04031 if lag grows!)."
                else
                    print_ok "No disk spill detected (0 rows in DBA_APPLY_SPILL_TXN, no active Reader/Queue spilling)."
                fi
                if [ -s "${CUR_STATS_DIR}/01c_spill_indicators.psv" ]; then
                    awk -F'|' '$1=="READER_STATE" { printf "    [READER] Apply=%-16s State=%-28s Dequeued=%s\n", $2, $3, $4 }' "${CUR_STATS_DIR}/01c_spill_indicators.psv"
                fi
            fi

            # --- 2. Total SGA, Streams Pool Room Left & Replicat Memory Recommendation (GB) ---
            echo ""
            echo ">>> [2] TOTAL SGA, STREAMS POOL ROOM LEFT & REPLICAT MEMORY RECOMMENDATION (GB):"
            if [ -s "${CUR_STATS_DIR}/04b_streams_recommendation.psv" ]; then
                awk -F'|' -v red="${C_RED}" -v rst="${C_RST}" '{
                    if ($2 ~ /TIGHT|SATURATED|MODERATE/ || $3 ~ /DO NOT increase|ALERT:/) {
                        printf "%s    %-45s : %-22s | %s%s\n", red, $1, $2, $3, rst
                    } else {
                        printf "    %-45s : %-22s | %s\n", $1, $2, $3
                    }
                }' "${CUR_STATS_DIR}/04b_streams_recommendation.psv"
            fi
            if [ -s "${CUR_STATS_DIR}/03_sga_components.psv" ]; then
                echo "    --- Dynamic SGA Components ---"
                awk -F'|' 'BEGIN { printf "    %-28s %10s %10s %10s\n", "COMPONENT", "CURR(GB)", "MIN(GB)", "MAX(GB)" }
                           { printf "    %-28s %10s %10s %10s\n", $1, $2, $3, $4 }' "${CUR_STATS_DIR}/03_sga_components.psv"
            fi
            if [ -s "${CUR_STATS_DIR}/05_streams_sgastat.psv" ]; then
                echo "    --- Top Streams Pool Sub-Allocations (Top 8) ---"
                head -n 8 "${CUR_STATS_DIR}/05_streams_sgastat.psv" | awk -F'|' '{ printf "    %-36s %10s MB (%s GB)\n", $2, $3, $4 }'
            fi

            # --- 3. Replicat Memory Allocated vs Used ---
            echo ""
            echo ">>> [3] REPLICAT MEMORY ALLOCATED vs. USED (${CUR_APPLY_NAME}):"
            if [ "${IS_INTEGRATED_REP}" -eq 0 ]; then
                print_bypass "DBA_APPLY_PARAMETERS & Integrated Apply PGA checks skipped -- ${CUR_REP_SHORT} is ${CUR_REP_MODE} (not Integrated)."
            else
                if [ -s "${CUR_STATS_DIR}/06_rep_params.psv" ]; then
                    echo "    --- Configured Inbound Apply Parameters (MAX_SGA_SIZE / Parallelism) ---"
                    awk -F'|' -v red="${C_RED}" -v rst="${C_RST}" '{
                        if ($1 == "MAX_SGA_SIZE" && toupper($2) == "INFINITE") {
                            printf "%s    %-26s = %-16s (User Set: %s)  <-- WARNING: Uncapped SGA!%s\n", red, $1, $2, $3, rst
                        } else {
                            printf "    %-26s = %-16s (User Set: %s)\n", $1, $2, $3
                        }
                    }' "${CUR_STATS_DIR}/06_rep_params.psv"
                else
                    echo "    (No DBA_APPLY_PARAMETERS rows returned for ${CUR_APPLY_NAME})"
                fi
                if [ -s "${CUR_STATS_DIR}/07_rep_pga.psv" ]; then
                    echo "    --- Active Replicat Process Memory (PGA Used vs Allocated) ---"
                    awk -F'|' 'BEGIN { printf "    %-14s %-6s %-7s %-16s %10s %10s %10s\n", "ROLE", "SID", "SERIAL", "PROCESS", "USED(MB)", "ALLOC(MB)", "MAX(MB)" }
                               { u+=$5; a+=$6; m+=$7; printf "    %-14s %-6s %-7s %-16s %10.2f %10.2f %10.2f\n", $1, $2, $3, substr($4,1,16), $5+0, $6+0, $7+0 }
                               END { printf "    %-46s %10.2f %10.2f %10.2f\n", "TOTAL REPLICAT PGA (MB):", u, a, m }' "${CUR_STATS_DIR}/07_rep_pga.psv"
                else
                    echo "    (No active Integrated Apply sessions found for ${CUR_APPLY_NAME})"
                fi
            fi

            # Bypass Parallel-Only Check (Buffered Queue & Spill Status) when Replicat is NOT Parallel!
            echo "    --- Buffered Queue & Spill Status (Parallel Replicat Check) ---"
            if [ "${IS_PARALLEL_REP}" -eq 1 ]; then
                if [ -s "${CUR_STATS_DIR}/08_buf_queues.psv" ]; then
                    awk -F'|' -v red="${C_RED}" -v rst="${C_RST}" '{
                        if (($4+0) > 0 || ($5+0) > 0) {
                            printf "%s    %s.%-28s Msgs=%-8s Spill=%-8s CumSpill=%s  <-- SPILL!%s\n", red, $1, $2, $3, $4, $5, rst
                        } else {
                            printf "    %s.%-28s Msgs=%-8s Spill=%-8s CumSpill=%s\n", $1, $2, $3, $4, $5
                        }
                    }' "${CUR_STATS_DIR}/08_buf_queues.psv"
                else
                    echo "    (No active rows returned from V\$BUFFERED_QUEUES)"
                fi
            else
                print_bypass "Buffered Queue & Spill Status (V\$BUFFERED_QUEUES) bypassed -- ${CUR_REP_SHORT} is ${CUR_REP_MODE} (NOT a PARALLEL Replicat; see Section [1] for SYSAUX disk spill check)."
            fi

            # --- 4. Apply Coordinator Watermarks & DB Apply Errors ---
            echo ""
            echo ">>> [4] APPLY COORDINATOR WATERMARK & APPLY ERRORS (${CUR_APPLY_NAME}):"
            if [ "${IS_INTEGRATED_REP}" -eq 0 ]; then
                print_bypass "Apply Coordinator Watermark & DBA_APPLY_ERROR checks skipped -- ${CUR_REP_SHORT} is ${CUR_REP_MODE} (not Integrated)."
            else
                if [ -s "${CUR_STATS_DIR}/09_coord_watermark.psv" ]; then
                    awk -F'|' '{ printf "    Apply=%-14s State=%-12s LWM_Create=%-20s HWM_Create=%-20s Applied=%-20s Lag=%ss\n", $1, $2, $3, $4, $5, $6 }' "${CUR_STATS_DIR}/09_coord_watermark.psv"
                fi
                if [ -s "${CUR_STATS_DIR}/10_apply_errors.psv" ]; then
                    print_alert "ERRORS FOUND IN DBA_APPLY_ERROR FOR ${CUR_APPLY_NAME}!"
                    awk -F'|' -v red="${C_RED}" -v rst="${C_RST}" '{ printf "%s    Time=%-20s ORA-%-6s Txn=%-14s Msg=%s%s\n", red, $2, $3, $4, substr($6,1,75), rst }' "${CUR_STATS_DIR}/10_apply_errors.psv"
                else
                    print_ok "No errors in DBA_APPLY_ERROR for ${CUR_APPLY_NAME}."
                fi
            fi

            # --- 5. Receiver, Coordinator & Apply Server Workers ---
            echo ""
            echo ">>> [5] APPLY RECEIVER, COORDINATOR & SERVER WORKERS (${CUR_APPLY_NAME}):"
            if [ "${IS_INTEGRATED_REP}" -eq 0 ]; then
                print_bypass "V\$GG_APPLY_RECEIVER / COORDINATOR / SERVER checks skipped -- ${CUR_REP_SHORT} is ${CUR_REP_MODE} (not Integrated)."
            else
                if [ -s "${CUR_STATS_DIR}/11_receiver_target.psv" ]; then
                    awk -F'|' -v red="${C_RED}" -v rst="${C_RST}" '{
                        if (toupper($5) ~ /WAITING FOR MEMORY/) {
                            printf "%s    [RECEIVER]    SID=%-5s STATE=%-28s START=%-20s POS=%s%s\n", red, $1, $5, $4, $6, rst
                        } else {
                            printf "    [RECEIVER]    SID=%-5s STATE=%-28s START=%-20s POS=%s\n", $1, $5, $4, $6
                        }
                    }' "${CUR_STATS_DIR}/11_receiver_target.psv"
                fi
                if [ -s "${CUR_STATS_DIR}/13_coord_target.psv" ]; then
                    awk -F'|' '{ printf "    [COORDINATOR] SID=%-5s STATE=%-14s Rcv=%s Asgn=%s App=%s Err=%s WaitDep=%s WaitCmt=%s\n", $1, $4, $5, $6, $7, $8, $9, $10 }' "${CUR_STATS_DIR}/13_coord_target.psv"
                fi
                if [ -s "${CUR_STATS_DIR}/15_apply_servers.psv" ]; then
                    echo "    --- Apply Server Workers ---"
                    awk -F'|' 'BEGIN { printf "    %-6s %-5s %-22s %10s %12s %10s  %s\n", "SID", "SRVID", "STATE", "MSG_SEQ", "MSGS_APPL", "ELAP(s)", "TXN_ID" }
                               { printf "    %-6s %-5s %-22s %10s %12s %10s  %s\n", $1, $3, substr($5,1,22), $6, $7, $8, $9 }' "${CUR_STATS_DIR}/15_apply_servers.psv"
                fi
                if [ -s "${CUR_STATS_DIR}/12_receiver_active.psv" ]; then
                    echo "    --- Other Non-Idle Apply Receivers ---"
                    awk -F'|' -v red="${C_RED}" -v rst="${C_RST}" '{
                        if (toupper($5) ~ /WAITING FOR MEMORY/) {
                            printf "%s    APPLY=%-16s SID=%-6s STATE=%-28s POS=%s%s\n", red, $3, $1, $5, $6, rst
                        } else {
                            printf "    APPLY=%-16s SID=%-6s STATE=%-28s POS=%s\n", $3, $1, $5, $6
                        }
                    }' "${CUR_STATS_DIR}/12_receiver_active.psv"
                fi
            fi

            # --- 6. Table DML Stats & Stale Stats (Heartbeat Tables Excluded) ---
            echo ""
            echo ">>> [6] TOP REPLICATED TABLES (V\$GOLDENGATE_TABLE_STATS - Last ${CUR_HRS}h | 1 Row/Table | Heartbeat Excluded):"
            if [ -s "${CUR_STATS_DIR}/16_table_stats.psv" ]; then
                head -n 15 "${CUR_STATS_DIR}/16_table_stats.psv" | awk -F'|' '
                    BEGIN {
                        printf "    %-34s %11s %11s %11s %12s %8s %8s  %-20s\n", "OWNER.TABLE", "INSERTS", "UPDATES", "DELETES", "TOTAL_DML", "WAIT_DEP", "ERR/COL", "LAST_UPDATE"
                        printf "    %-34s %11s %11s %11s %12s %8s %8s  %-20s\n", "----------------------------------", "-----------", "-----------", "-----------", "------------", "--------", "--------", "--------------------"
                        s_ins = 0; s_upd = 0; s_del = 0; s_tot = 0; s_wd = 0; s_err = 0; cnt = 0
                    }
                    {
                        ins = $3 + 0; upd = $4 + 0; del = $5 + 0; tot = $6 + 0; wd = $7 + 0; er = $8 + 0
                        s_ins += ins; s_upd += upd; s_del += del; s_tot += tot; s_wd += wd; s_err += er; cnt++
                        printf "    %-34s %11.0f %11.0f %11.0f %12.0f %8.0f %8.0f  %-20s\n", substr($1"."$2,1,34), ins, upd, del, tot, wd, er, substr($9,1,20)
                    }
                    END {
                        if (cnt > 1) {
                            printf "    %-34s %11s %11s %11s %12s %8s %8s\n", "----------------------------------", "-----------", "-----------", "-----------", "------------", "--------", "--------"
                            printf "    %-34s %11.0f %11.0f %11.0f %12.0f %8.0f %8.0f\n", "TOTAL (" cnt " table(s) shown)", s_ins, s_upd, s_del, s_tot, s_wd, s_err
                        }
                    }
                '
            else
                echo "    (No non-heartbeat table activity recorded in V\$GOLDENGATE_TABLE_STATS for ${CUR_APPLY_NAME} in last ${CUR_HRS}h)"
            fi

            echo ""
            echo ">>> [7] OPTIMIZER STATS FRESHNESS & STALE % (Active Replicat Tables | Heartbeat Excluded):"
            if [ -s "${CUR_STATS_DIR}/17_stale_stats.psv" ]; then
                head -n 15 "${CUR_STATS_DIR}/17_stale_stats.psv" | awk -F'|' -v red="${C_RED}" -v rst="${C_RST}" \
                    'BEGIN { printf "    %-34s %11s %-20s %-6s %10s\n", "OWNER.TABLE", "NUM_ROWS", "LAST_ANALYZED", "STALE", "%_CHANGE" }
                     {
                         if ($5 == "YES" || ($9+0) >= 10) {
                             printf "%s    %-34s %11s %-20s %-6s %9s%%  <-- STALE!%s\n", red, substr($1"."$2,1,34), $3, $4, $5, $9, rst
                         } else {
                             printf "    %-34s %11s %-20s %-6s %9s%%\n", substr($1"."$2,1,34), $3, $4, $5, $9
                         }
                     }'
            else
                echo "    (No active non-heartbeat table stats to evaluate)"
            fi

            # --- 8. Active GG Sessions, Uncommitted Txns, Active Backups & Longops ---
            echo ""
            echo ">>> [8] ACTIVE GG SESSIONS, UNCOMMITTED TXNS, BACKUP CHECK & LONGOPS (Heartbeat Excluded):"
            if [ -s "${CUR_STATS_DIR}/20b_active_backups.psv" ]; then
                print_alert "DATABASE BACKUP IN PROGRESS DETECTED! (Competes with Online Redo Log switches & Replicat apply I/O)"
                awk -F'|' -v red="${C_RED}" -v rst="${C_RST}" \
                    '{ printf "%s    [%s] ID=%-6s OP=%-30s STATUS=%-18s %s%s\n", red, $1, $2, substr($3,1,30), $4, $5, rst }' "${CUR_STATS_DIR}/20b_active_backups.psv"
            else
                print_ok "No active RMAN or Hot Tablespace Backup detected."
            fi

            if [ -s "${CUR_STATS_DIR}/18_active_sessions.psv" ]; then
                echo "    --- Active GG / Apply Sessions (with Table Involved) ---"
                head -n 10 "${CUR_STATS_DIR}/18_active_sessions.psv" | awk -F'|' -v red="${C_RED}" -v rst="${C_RST}" \
                    '{
                        if (($10+0) >= 600 || tolower($7) ~ /log file switch|memory|enq:/) {
                            printf "%s    SID=%-5s USER=%-11s SQL_ID=%-14s TABLE=%-32s ELAP=%-6ss EVENT=%-22s%s\n              SQL: %s\n", red, $1, substr($3,1,11), $5, substr($6,1,32), $10, substr($7,1,22), rst, substr($11,1,95)
                        } else {
                            printf "    SID=%-5s USER=%-11s SQL_ID=%-14s TABLE=%-32s ELAP=%-6ss EVENT=%-22s\n              SQL: %s\n", $1, substr($3,1,11), $5, substr($6,1,32), $10, substr($7,1,22), substr($11,1,95)
                        }
                    }'
                awk -F'|' 'NF >= 6 { t=toupper($6); gsub(/^[ \t]+|[ \t]+$/, "", t); if (t ~ /^[A-Z0-9_$#]+\.[A-Z0-9_$#]+$/ && t !~ /HEARTBEAT|GG_CHKPT|CHKPT|GGADMIN/) print t }' "${CUR_STATS_DIR}/18_active_sessions.psv" >> "${WORKDIR}/recent_tables.txt"
            else
                echo "    [Active GG Sessions] None currently active."
            fi
            if [ -s "${CUR_STATS_DIR}/19_uncommitted_txns.psv" ]; then
                echo "    --- Open Uncommitted Transactions (Top 10 - with Locked Table) ---"
                head -n 10 "${CUR_STATS_DIR}/19_uncommitted_txns.psv" | awk -F'|' -v red="${C_RED}" -v rst="${C_RST}" \
                    '{
                        if (($8+0) >= 100000) {
                            printf "%s    SID=%-5s SERIAL=%-6s USER=%-11s TABLE=%-30s START=%-20s STATUS=%-7s UNDO_RECS=%s  <-- HUGE TXN!%s\n", red, $1, $2, substr($3,1,11), substr($5,1,30), $6, $7, $8, rst
                        } else {
                            printf "    SID=%-5s SERIAL=%-6s USER=%-11s TABLE=%-30s START=%-20s STATUS=%-7s UNDO_RECS=%s\n", $1, $2, substr($3,1,11), substr($5,1,30), $6, $7, $8
                        }
                    }'
            else
                echo "    [Uncommitted Txns] None open."
            fi
            if [ -s "${CUR_STATS_DIR}/20_longops.psv" ]; then
                echo "    --- Running Long Operations ---"
                awk -F'|' -v red="${C_RED}" -v rst="${C_RST}" '{
                    if (toupper($3) ~ /RMAN|BACKUP/) {
                        printf "%s    SID=%-5s SQL_ID=%-14s OP=%-24s DONE=%-8s EST_END=%s  <-- BACKUP!%s\n", red, $2, $1, substr($3,1,24), $7, $8, rst
                    } else {
                        printf "    SID=%-5s SQL_ID=%-14s OP=%-24s DONE=%-8s EST_END=%s\n", $2, $1, substr($3,1,24), $7, $8
                    }
                }' "${CUR_STATS_DIR}/20_longops.psv"
            else
                echo "    [Long Operations] None running."
            fi

            # --- 9. KEYCOLS & DISABLE CONSTRAINTS SPEEDUP RECOMMENDATION ---
            if [ "${NEED_KEYCOL_REC}" -eq 1 ]; then
                echo ""
                print_alert_banner ">>> [9] LAG SPEEDUP RECOMMENDATION: KEYCOLS & DISABLE CONSTRAINTS <<<"
                printf '%s    Active Lagging Table : %s%s\n' "${C_RED}" "${ACTIVE_LAG_TABLE:-<Check Section [6]/[8]>}" "${C_RST}"
                printf '%s    Why Recommended      : Time Since Chkpt=%s (True Lag ~%s; %s trail file(s) behind) with slow apply (~%s rows/sec).%s\n' "${C_RED}" "${_CHK_SINCE_HMS}" "${_CHK_TRUE_HMS}" "${_CHK_BEHIND}" "${_DML_RATE_S}" "${C_RST}"
                printf '%s    1) KEYCOLS           : Define explicit unique KEYCOLS(...) on MAP for [%s] to avoid Full Table Scans.%s\n' "${C_RED}" "${ACTIVE_LAG_TABLE:-target table}" "${C_RST}"
                printf '%s    2) DISABLE CONSTRAINTS: Temporarily disable Foreign Key / Check constraints during catch-up (re-enable after 00:00:00 lag!).%s\n' "${C_RED}" "${C_RST}"
                if [ "${IS_PARALLEL_REP}" -eq 0 ]; then
                    printf '%s    3) PARALLEL INTEGRATED: Consider converting %s (%s) -> PARALLEL INTEGRATED (SPLIT_TRANS_RECS 50000) after catch-up.%s\n' "${C_RED}" "${CUR_REP_SHORT}" "${CUR_REP_MODE}" "${C_RST}"
                fi
                echo "    (Interactive KEYCOLS & Constraints Advisor will be offered after Excel export!)"
            fi
            echo "=========================================================================="
            echo ""
            } > "${_LIVE_RPT_FILE}"

            echo ""
            echo ">>> Displaying LIVE DIAGNOSTICS REPORT page-by-page (Press SPACEBAR for next page, 'b' for back, 'q' to continue)..."
            page_report_file "${_LIVE_RPT_FILE}" "LIVE DIAGNOSTICS REPORT (${CUR_REP_SHORT})"
            echo "    (Full text copy saved to: ${_LIVE_RPT_FILE})"
            echo ""

            # 12c2. NEW OPTIONAL SECTION: Negative Impact of Last Restart / ABEND (On-Demand AWR/ASH!)
            #       Separated from [Step 2/3] so the main diagnostics script stays fast (v10.15 speed)!
            #       v10.29: Dynamically honors user lookback (${CUR_HRS}) + restart age, queries HEARTBEAT_HISTORY
            #       for exact lag-start/lag-cleared bounds, and distinguishes ACTIVE_IMPACT vs HISTORICAL_RECOVERED!
            echo "=========================================================================="
            echo " OPTIONAL: NEGATIVE IMPACT OF LAST RESTART / ABEND (AWR / ASH ANALYSIS)"
            echo "=========================================================================="
            if [ "${_IS_BEHIND_RESTART}" -eq 1 ]; then
                print_warn "ACTIVE ABEND/Restart impact detected for ${CUR_REP_SHORT} -- Replicat is still behind the restart point!"
            elif [ "${_NEED_ABEND_IMPACT}" -eq 1 ]; then
                print_ok "A past restart was found in ${CUR_REP_SHORT} logs, but Replicat is currently caught up (no active lag/issue)."
                echo "  (Select [y] if you want a historical post-mortem of that past restart using AWR/ASH + HEARTBEAT_HISTORY.)"
            else
                echo "  (No ABEND/Restart flagged in active report; you can still run this on-demand AWR/ASH check if desired.)"
            fi
            printf "Do you want to see the negative impact of the last restart/ABEND for %s? [y/n, Default: n]: " "${CUR_REP_SHORT}"
            read RAW_ABIMP < /dev/tty
            _DO_ABIMP=`echo "${RAW_ABIMP}" | tr -d '\015 \011'`
            case "${_DO_ABIMP}" in
                [yY])
                    # Dynamically compute AWR lookback window: max(CUR_HRS, hours_since_restart + 48, 36), capped at 240h
                    _AB_RP_ISO=""
                    _AB_LOOKBACK_HRS="${CUR_HRS}"
                    if [ -x "/usr/bin/perl" ]; then
                        _AB_META=`/usr/bin/perl -e '
                            use strict; use warnings; use Time::Local qw(timelocal);
                            my ($ab_f, $chk_f, $cur_h) = @ARGV;
                            $cur_h = ($cur_h =~ /^[0-9.]+$/) ? $cur_h + 0 : 24;
                            my $rp_iso = ""; my $rp_ep = undef;
                            if (-s $ab_f && open(my $fh, "<", $ab_f)) {
                                while (my $l = <$fh>) {
                                    $l =~ s/\r?\n$//;
                                    my @c = split(/\|/, $l, -1);
                                    my $ts = ($c[2] && $c[2] ne "N/A") ? $c[2] : ($c[3] || "");
                                    if ($ts =~ /^(\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2})(?::(\d{2}))?/) {
                                        my $ep = eval { timelocal(defined($6)?$6:0, $5, $4, $3, $2-1, $1) };
                                        if (defined($ep) && (!defined($rp_ep) || $ep > $rp_ep)) {
                                            $rp_ep  = $ep;
                                            $rp_iso = sprintf("%04d-%02d-%02d %02d:%02d:%02d", $1,$2,$3,$4,$5,defined($6)?$6:0);
                                        }
                                    }
                                }
                                close($fh);
                            }
                            if (!defined($rp_ep) && -s $chk_f && open(my $cf, "<", $chk_f)) {
                                my $l = <$cf>; close($cf);
                                if (defined $l) {
                                    my @c = split(/\|/, $l, -1);
                                    my $ts = $c[13] || "";
                                    if ($ts =~ /^(\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2})(?::(\d{2}))?/) {
                                        $rp_ep  = eval { timelocal(defined($6)?$6:0, $5, $4, $3, $2-1, $1) };
                                        $rp_iso = sprintf("%04d-%02d-%02d %02d:%02d:%02d", $1,$2,$3,$4,$5,defined($6)?$6:0);
                                    }
                                }
                            }
                            my $need_h = ($cur_h > 36) ? $cur_h : 36;
                            if (defined $rp_ep) {
                                my $age_h = (time() - $rp_ep) / 3600.0;
                                my $span_h = int($age_h + 48.99);
                                $need_h = $span_h if $span_h > $need_h;
                            }
                            $need_h = 240 if $need_h > 240;
                            $need_h = 36  if $need_h < 36;
                            printf "%d|%s\n", int($need_h + 0.5), $rp_iso;
                        ' "${CUR_STATS_DIR}/00_abend_events.psv" "${CUR_STATS_DIR}/00_chkpt_assessment.psv" "${CUR_HRS}" 2>/dev/null`
                        _AB_H_PARSED=`echo "${_AB_META}" | awk -F'|' '{print $1}'`
                        _AB_RP_ISO=`echo "${_AB_META}" | awk -F'|' '{print $2}'`
                        [ -n "${_AB_H_PARSED}" ] && _AB_LOOKBACK_HRS="${_AB_H_PARSED}"
                    fi
                    [ -z "${_AB_LOOKBACK_HRS}" ] && _AB_LOOKBACK_HRS="36"

                    _AB_RP_ORDER_EXPR="act_sec DESC, max_ts DESC"
                    if [ -n "${_AB_RP_ISO}" ]; then
                        _AB_RP_ORDER_EXPR="CASE WHEN min_ts <= TO_TIMESTAMP('${_AB_RP_ISO}','YYYY-MM-DD HH24:MI:SS') + INTERVAL '48' HOUR AND max_ts >= TO_TIMESTAMP('${_AB_RP_ISO}','YYYY-MM-DD HH24:MI:SS') - INTERVAL '48' HOUR THEN 0 ELSE 1 END ASC, act_sec DESC, max_ts DESC"
                    fi

                    echo ">>> Querying Target DB AWR/ASH & HEARTBEAT_HISTORY (Lookback: ${_AB_LOOKBACK_HRS}h | Restart Ref: ${_AB_RP_ISO:-Live}) for ${CUR_REP_SHORT}..."
                    _ABIMP_SQL="${WORKDIR}/_cur_abend_imp_${CUR_RUN_TS}.sql"
                    _ABIMP_LOG="${WORKDIR}/_cur_abend_imp_${CUR_RUN_TS}.log"
                    cat << EOF_ABIMP_SQL > "${_ABIMP_SQL}"
WHENEVER OSERROR EXIT FAILURE
WHENEVER SQLERROR EXIT FAILURE
SET ECHO OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 4000
SET TRIMSPOOL ON TAB OFF TERMOUT OFF COLSEP '|' NUMWIDTH 20 LONG 4000
SET DEFINE OFF
CONNECT ${LAG_CONN_STR}
WHENEVER SQLERROR CONTINUE

-- 29c. Optional HEARTBEAT_HISTORY Lag Episode Bounds (>300s) for Exact Pre-Restart Lag Start & Post-Restart Lag Cleared TS
SPOOL ${CUR_STATS_DIR}/29c_abend_hb_window.psv
SELECT TO_CHAR(FROM_TZ(CAST(incoming_heartbeat_ts AS TIMESTAMP), 'UTC') AT TIME ZONE 'US/Eastern', 'YYYY-MM-DD HH24:MI:SS') || '|' ||
       TO_CHAR(FROM_TZ(CAST(heartbeat_received_ts AS TIMESTAMP), 'UTC') AT TIME ZONE 'US/Eastern', 'YYYY-MM-DD HH24:MI:SS') || '|' ||
       ROUND(
           EXTRACT(DAY    FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 86400 +
           EXTRACT(HOUR   FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 3600 +
           EXTRACT(MINUTE FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 60 +
           EXTRACT(SECOND FROM (heartbeat_received_ts - incoming_heartbeat_ts)), 2
       ) || '|' ||
       ROUND(
           EXTRACT(DAY    FROM (heartbeat_received_ts - COALESCE(incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts))) * 86400 +
           EXTRACT(HOUR   FROM (heartbeat_received_ts - COALESCE(incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts))) * 3600 +
           EXTRACT(MINUTE FROM (heartbeat_received_ts - COALESCE(incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts))) * 60 +
           EXTRACT(SECOND FROM (heartbeat_received_ts - COALESCE(incoming_routing_ts, incoming_extract_ts, incoming_heartbeat_ts))), 2
       )
FROM ${LAG_HB_TABLE:-C##GGADMIN.HEARTBEAT_HISTORY}
WHERE UPPER(TRIM(incoming_replicat)) = UPPER('${CUR_REP_SHORT}')
  AND heartbeat_received_ts >= CAST(SYSTIMESTAMP AT TIME ZONE 'UTC' AS TIMESTAMP) - NUMTODSINTERVAL(${_AB_LOOKBACK_HRS}, 'HOUR')
  AND (
      EXTRACT(DAY    FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 86400 +
      EXTRACT(HOUR   FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 3600 +
      EXTRACT(MINUTE FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 60 +
      EXTRACT(SECOND FROM (heartbeat_received_ts - incoming_heartbeat_ts))
  ) > 300
ORDER BY incoming_heartbeat_ts ASC;
SPOOL OFF

-- 29. Partition-Pruned DML-Only Interrupted/Replaying Transactions (V$ASH + Pruned DBA_HIST_ASH)
--     Filters: sql_opcode IN (2=INS, 6=UPD, 7=DEL, 189=MERGE) + XID IS NOT NULL + excludes SYS/X$/GGADMIN!
--     v10.29: Uses dynamic ${_AB_LOOKBACK_HRS}h window & prioritizes heavy DML around the restart timestamp!
SPOOL ${CUR_STATS_DIR}/29_abend_txn_impact.psv
WITH snap_win AS (
    SELECT /*+ MATERIALIZE */
           d.dbid, i.instance_number,
           NVL(MIN(sn.snap_id), 0) AS min_snap,
           NVL(MAX(sn.snap_id), 0) AS max_snap
    FROM v\$database d
    CROSS JOIN v\$instance i
    LEFT JOIN dba_hist_snapshot sn
      ON sn.dbid = d.dbid
     AND sn.instance_number = i.instance_number
     AND sn.end_interval_time >= SYSTIMESTAMP - NUMTODSINTERVAL(${_AB_LOOKBACK_HRS}, 'HOUR')
    GROUP BY d.dbid, i.instance_number
),
raw_ash AS (
    SELECT h.session_id, h.session_serial#,
           RAWTOHEX(h.xid) AS xid_hex,
           h.sql_id,
           MAX(CASE WHEN h.current_obj# > 0 THEN h.current_obj# END) AS obj_id,
           MIN(h.sample_time) AS min_ts,
           MAX(h.sample_time) AS max_ts,
           COUNT(*) AS act_sec,
           SUM(CASE WHEN LOWER(NVL(h.event, ' ')) LIKE '%rollback%' OR LOWER(NVL(h.event, ' ')) LIKE '%undo%' THEN 1 ELSE 0 END) AS rbk_sec,
           NVL(MAX(h.event), 'ON CPU') AS top_ev
    FROM v\$active_session_history h
    WHERE h.sql_id IS NOT NULL
      AND h.xid IS NOT NULL
      AND h.sql_opcode IN (2, 6, 7, 189)
      AND (
          UPPER(NVL(h.module, ' ')) LIKE '%' || UPPER('${CUR_APPLY_NAME}') || '%'
          OR UPPER(NVL(h.action, ' ')) LIKE '%' || UPPER('${CUR_REP_SHORT}') || '%'
          OR h.session_id IN (SELECT sid FROM v\$gg_apply_server WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}'))
      )
    GROUP BY h.session_id, h.session_serial#, h.xid, h.sql_id
    HAVING COUNT(*) >= 3
    UNION ALL
    SELECT h.session_id, h.session_serial#,
           RAWTOHEX(h.xid) AS xid_hex,
           h.sql_id,
           MAX(CASE WHEN h.current_obj# > 0 THEN h.current_obj# END) AS obj_id,
           MIN(h.sample_time) AS min_ts,
           MAX(h.sample_time) AS max_ts,
           COUNT(*) * 10 AS act_sec,
           SUM(CASE WHEN LOWER(NVL(h.event, ' ')) LIKE '%rollback%' OR LOWER(NVL(h.event, ' ')) LIKE '%undo%' THEN 10 ELSE 0 END) AS rbk_sec,
           NVL(MAX(h.event), 'ON CPU') AS top_ev
    FROM dba_hist_active_sess_history h
    JOIN snap_win w
      ON h.dbid = w.dbid
     AND h.instance_number = w.instance_number
     AND h.snap_id BETWEEN w.min_snap AND w.max_snap
    WHERE w.max_snap > 0
      AND h.sql_id IS NOT NULL
      AND h.xid IS NOT NULL
      AND h.sql_opcode IN (2, 6, 7, 189)
      AND (
          UPPER(NVL(h.module, ' ')) LIKE '%' || UPPER('${CUR_APPLY_NAME}') || '%'
          OR UPPER(NVL(h.action, ' ')) LIKE '%' || UPPER('${CUR_REP_SHORT}') || '%'
          OR h.program LIKE '%(AS%'
      )
    GROUP BY h.session_id, h.session_serial#, h.xid, h.sql_id
    HAVING COUNT(*) >= 2
),
merged_ash AS (
    SELECT session_id, session_serial#, xid_hex, sql_id,
           MAX(obj_id) AS obj_id,
           MIN(min_ts) AS min_ts,
           MAX(max_ts) AS max_ts,
           SUM(act_sec) AS act_sec,
           SUM(rbk_sec) AS rbk_sec,
           MAX(top_ev) AS top_ev
    FROM raw_ash
    GROUP BY session_id, session_serial#, xid_hex, sql_id
),
top_ash AS (
    SELECT * FROM (
        SELECT * FROM merged_ash ORDER BY ${_AB_RP_ORDER_EXPR}
    ) WHERE ROWNUM <= 40
)
SELECT a.session_id || '|' || a.session_serial# || '|' || a.xid_hex || '|' || a.sql_id || '|' ||
       NVL(CASE WHEN o.object_type = 'TABLE'
                 AND UPPER(o.object_name) NOT LIKE '%HEARTBEAT%'
                 AND UPPER(o.object_name) NOT LIKE '%CHKPT%'
                 AND UPPER(o.object_name) NOT LIKE 'X$%'
                 AND UPPER(NVL(o.owner,'X')) NOT IN ('SYS','SYSTEM','XDB','AUDSYS')
                 AND UPPER(NVL(o.owner,'X')) NOT LIKE '%GGADMIN%'
                THEN o.owner || '.' || o.object_name END, 'N/A') || '|' ||
       TO_CHAR(a.min_ts, 'DD-MON-YYYY HH24:MI:SS') || '|' ||
       TO_CHAR(a.max_ts, 'DD-MON-YYYY HH24:MI:SS') || '|' ||
       ROUND((CAST(a.max_ts AS DATE) - CAST(a.min_ts AS DATE)) * 86400) || '|' ||
       a.act_sec || '|' || a.rbk_sec || '|' || a.top_ev
FROM top_ash a
LEFT JOIN dba_objects o ON o.object_id = a.obj_id
WHERE NOT (UPPER(NVL(o.owner,'OK')) IN ('SYS','SYSTEM') OR UPPER(NVL(o.object_name,'OK')) LIKE 'X$%')
ORDER BY a.min_ts ASC;
SPOOL OFF

-- 29b. Partition-Pruned AWR SQLSTAT Rows & Elapsed Time for DML Apply Server SQL_IDs
SPOOL ${CUR_STATS_DIR}/29b_abend_sqlstat.psv
WITH snap_win AS (
    SELECT /*+ MATERIALIZE */
           d.dbid, i.instance_number,
           NVL(MIN(sn.snap_id), 0) AS min_snap,
           NVL(MAX(sn.snap_id), 0) AS max_snap
    FROM v\$database d
    CROSS JOIN v\$instance i
    LEFT JOIN dba_hist_snapshot sn
      ON sn.dbid = d.dbid
     AND sn.instance_number = i.instance_number
     AND sn.end_interval_time >= SYSTIMESTAMP - NUMTODSINTERVAL(${_AB_LOOKBACK_HRS}, 'HOUR')
    GROUP BY d.dbid, i.instance_number
),
dml_sqls AS (
    SELECT /*+ MATERIALIZE */ DISTINCT h.sql_id
    FROM v\$active_session_history h
    WHERE h.sql_id IS NOT NULL AND h.xid IS NOT NULL AND h.sql_opcode IN (2, 6, 7, 189)
      AND (UPPER(NVL(h.module, ' ')) LIKE '%' || UPPER('${CUR_APPLY_NAME}') || '%'
           OR UPPER(NVL(h.action, ' ')) LIKE '%' || UPPER('${CUR_REP_SHORT}') || '%'
           OR h.session_id IN (SELECT sid FROM v\$gg_apply_server WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}')))
    UNION
    SELECT DISTINCT h.sql_id
    FROM dba_hist_active_sess_history h
    JOIN snap_win w
      ON h.dbid = w.dbid AND h.instance_number = w.instance_number AND h.snap_id BETWEEN w.min_snap AND w.max_snap
    WHERE w.max_snap > 0 AND h.sql_id IS NOT NULL AND h.xid IS NOT NULL AND h.sql_opcode IN (2, 6, 7, 189)
      AND (UPPER(NVL(h.module, ' ')) LIKE '%' || UPPER('${CUR_APPLY_NAME}') || '%'
           OR UPPER(NVL(h.action, ' ')) LIKE '%' || UPPER('${CUR_REP_SHORT}') || '%'
           OR h.program LIKE '%(AS%')
)
SELECT * FROM (
    SELECT st.sql_id || '|' ||
           TO_CHAR(MIN(sn.begin_interval_time), 'DD-MON-YYYY HH24:MI:SS') || '|' ||
           TO_CHAR(MAX(sn.end_interval_time),   'DD-MON-YYYY HH24:MI:SS') || '|' ||
           SUM(NVL(st.executions_delta, 0)) || '|' ||
           SUM(NVL(st.rows_processed_delta, 0)) || '|' ||
           ROUND(SUM(NVL(st.elapsed_time_delta, 0)) / 1e6, 1) || '|' ||
           SUM(NVL(st.buffer_gets_delta, 0)) || '|' ||
           NVL((SELECT MAX(p.object_owner || '.' || p.object_name)
                  FROM dba_hist_sql_plan p
                 WHERE p.dbid = w.dbid AND p.sql_id = st.sql_id
                   AND p.object_type LIKE 'TABLE%'
                   AND UPPER(p.object_name) NOT LIKE '%HEARTBEAT%'
                   AND UPPER(p.object_name) NOT LIKE 'X$%'
                   AND UPPER(NVL(p.object_owner,'X')) NOT IN ('SYS','SYSTEM')
                   AND UPPER(NVL(p.object_owner,'X')) NOT LIKE '%GGADMIN%'), 'N/A')
    FROM dba_hist_sqlstat st
    JOIN snap_win w
      ON st.dbid = w.dbid AND st.instance_number = w.instance_number AND st.snap_id BETWEEN w.min_snap AND w.max_snap
    JOIN dba_hist_snapshot sn
      ON sn.dbid = st.dbid AND sn.instance_number = st.instance_number AND sn.snap_id = st.snap_id
    JOIN dml_sqls ds ON ds.sql_id = st.sql_id
    WHERE w.max_snap > 0
    GROUP BY w.dbid, st.sql_id
    ORDER BY SUM(NVL(st.elapsed_time_delta, 0)) DESC
) WHERE ROWNUM <= 20;
SPOOL OFF

EXIT
EOF_ABIMP_SQL
                    chmod 600 "${_ABIMP_SQL}"
                    "${SQLPLUS_BIN}" -s /nolog @"${_ABIMP_SQL}" > "${_ABIMP_LOG}" 2>&1
                    _ABIMP_RC=$?
                    rm -f "${_ABIMP_SQL}"

                    for _PF29 in "${CUR_STATS_DIR}/29_abend_txn_impact.psv" "${CUR_STATS_DIR}/29b_abend_sqlstat.psv" "${CUR_STATS_DIR}/29c_abend_hb_window.psv"; do
                        if [ -f "${_PF29}" ]; then
                            awk 'NF > 0 && /\|/ && !/^(ORA-|SP2-)/' "${_PF29}" > "${_PF29}.clean"
                            mv "${_PF29}.clean" "${_PF29}"
                        fi
                    done

                    if [ ${_ABIMP_RC} -eq 0 ] && [ -x "/usr/bin/perl" ]; then
                        /usr/bin/perl "${WORKDIR}/analyze_abend_impact.pl" "${CUR_STATS_DIR}" "${CUR_REP_SHORT}" "${CUR_APPLY_NAME}" "${_AB_LOOKBACK_HRS}"
                    fi

                    _ABIMP_RPT="${CUR_STATS_DIR}/_abend_impact_report.txt"
                    {
                        echo ""
                        if [ -s "${CUR_STATS_DIR}/00_abend_impact_summary.psv" ]; then
                            _AB_SUM_MODE=`awk -F'|' 'NR==1 {print $12}' "${CUR_STATS_DIR}/00_abend_impact_summary.psv"`
                            if [ "${_AB_SUM_MODE}" = "HISTORICAL_RECOVERED" ]; then
                                print_ok "NO ACTIVE IMPACT RIGHT NOW -- ${CUR_REP_SHORT} is RUNNING and already caught up past its last restart."
                                printf '%s>>> HISTORICAL POST-MORTEM OF LAST RESTART / ABEND (%s):%s\n' "${C_CYN}" "${CUR_REP_SHORT}" "${C_RST}"
                                awk -F'|' -v cyn="${C_CYN}" -v grn="${C_GRN}" -v ylw="${C_YLW}" -v rst="${C_RST}" 'NR==1 {
                                    printf "%s    Current Live Status       : %s%s\n", grn, $14, rst
                                    printf "    Lag Started (Pre-Restart) : %s\n", $2
                                    printf "%s    ABEND / Restart Time      : %s  (Pre-Restart Lag Window: %s)%s\n", ylw, $3, $5, rst
                                    printf "    Lag Cleared (Recovered)   : %s  (Post-Restart Recovery: %s)\n", $4, $13
                                    printf "    Total Lag Incident Span   : %s\n", $6
                                    printf "    Historical DML Summary    : %s\n", $7
                                    printf "    Estimated Rows / Undo     : %s  |  %s\n", $8, $9
                                    printf "%s    Post-Mortem Verdict       : %s%s\n", cyn, $10, rst
                                }' "${CUR_STATS_DIR}/00_abend_impact_summary.psv"
                                if [ -s "${CUR_STATS_DIR}/00_abend_impact.psv" ]; then
                                    echo ""
                                    echo "    --- Historical DML Transactions Around Restart Window (AWR/ASH) ---"
                                    awk -F'|' -v ylw="${C_YLW}" -v cyn="${C_CYN}" -v rst="${C_RST}" '
                                        {
                                            clr = ($1 ~ /POST-RESTART/) ? cyn : ylw
                                            printf "%s    [%d] %s  |  SID,SERIAL#: %s  |  TXN_ID/XID: %s%s\n", clr, NR, $1, $2, $3, rst
                                            printf "        SQL_ID & Table     : %s  -->  %s\n", $4, $5
                                            printf "        Activity Window    : %s\n", $6
                                            printf "        Rows / LCR Volume  : %s\n", $7
                                            printf "        Undo / Rollback    : %s\n", $8
                                        }
                                    ' "${CUR_STATS_DIR}/00_abend_impact.psv"
                                fi
                            else
                                print_alert "NEGATIVE IMPACT OF LAST RESTART / ABEND (${CUR_REP_SHORT}):"
                                awk -F'|' -v red="${C_RED}" -v bg="${C_RED_BG}" -v rst="${C_RST}" 'NR==1 {
                                    printf "%s    Start (Last HB/Commit) : %s  (Trail: %s)%s\n", red, $2, $11, rst
                                    printf "%s    ABEND / Restart Time   : %s  (Pre-Restart Work Lost: %s)%s\n", red, $3, $5, rst
                                    printf "%s    Current Report Time    : %s  (Total Lost/Replay Window: %s)%s\n", red, $4, $6, rst
                                    printf "%s    Impacted TXNs Summary  : %s%s\n", red, $7, rst
                                    printf "%s    Estimated Rows / Undo  : %s  |  %s%s\n", red, $8, $9, rst
                                    printf "%s    Impact Verdict         : %s%s\n", bg, $10, rst
                                }' "${CUR_STATS_DIR}/00_abend_impact_summary.psv"
                                if [ -s "${CUR_STATS_DIR}/00_abend_impact.psv" ]; then
                                    echo ""
                                    echo "    --- Impacted DML Transactions (Complete Start/End Date & Time + Full Rows/Undo) ---"
                                    awk -F'|' -v red="${C_RED}" -v cyn="${C_CYN}" -v rst="${C_RST}" '
                                        {
                                            clr = ($1 ~ /REPLAYING NOW/) ? cyn : red
                                            printf "%s    [%d] %s  |  SID,SERIAL#: %s  |  TXN_ID/XID: %s%s\n", clr, NR, $1, $2, $3, rst
                                            printf "        SQL_ID & Table     : %s  -->  %s\n", $4, $5
                                            printf "        Activity Window    : %s\n", $6
                                            printf "        Rows / LCR Volume  : %s\n", $7
                                            printf "        Undo / Rollback    : %s\n", $8
                                        }
                                    ' "${CUR_STATS_DIR}/00_abend_impact.psv"
                                fi
                            fi
                        else
                            print_ok "No ABEND or Restart negative impact detected for ${CUR_REP_SHORT} (no restart/ABEND found ahead of current Checkpoint TS)."
                        fi
                        echo ""
                    } > "${_ABIMP_RPT}"
                    cat "${_ABIMP_RPT}"
                    cat "${_ABIMP_RPT}" >> "${_LIVE_RPT_FILE}"
                    ;;
                *)
                    echo "Skipped on-demand ABEND/Restart Negative Impact AWR query."
                    ;;
            esac
            echo ""

            # 12d. Export all stats to formatted 4-Tab Excel (.xlsx) FIRST!
            OUT_CUR_XLS=""
            printf "Do you want to export all current LAG & memory stats to a formatted Excel (.xlsx) file? [y/n]: "
            read RAW_CEXP < /dev/tty
            CONFIRM_CEXP=`echo "${RAW_CEXP}" | tr -d '\015 \t '`
            case "${CONFIRM_CEXP}" in
                [yY])
                    DEF_CUR_XLS="${LAG_REPORT_DIR}/ogg_current_stats_${DEPLOYMENT}_${CUR_REP_SHORT}_${CUR_RUN_TS}.xlsx"
                    printf "Enter output Excel path [Press Enter for: %s]: " "${DEF_CUR_XLS}"
                    read RAW_CXLS < /dev/tty
                    OUT_CUR_XLS=`echo "${RAW_CXLS}" | tr -d '\015 \t '`
                    [ -z "${OUT_CUR_XLS}" ] && OUT_CUR_XLS="${DEF_CUR_XLS}"

                    if [ -x "/usr/bin/perl" ]; then
                        echo ">>> Generating formatted 4-Tab Excel workbook..."
                        _CEXP_OUT=`/usr/bin/perl "${WORKDIR}/cur_stats_to_excel.pl" \
                            "${CUR_STATS_DIR}" \
                            "${OUT_CUR_XLS}" \
                            "${DEPLOYMENT}" \
                            "${CUR_REP_SHORT}" \
                            "${CUR_APPLY_NAME}" \
                            "${CUR_HRS}" \
                            "${CUR_REP_MODE}" 2>&1`
                        _CEXP_RC=$?
                        if [ ${_CEXP_RC} -eq 0 ]; then
                            _CFINAL=`echo "${_CEXP_OUT}" | awk -F'|' '/^CUR_STATS_EXCEL_OK/ {print $2}'`
                            OUT_CUR_XLS="${_CFINAL:-${OUT_CUR_XLS}}"
                            print_ok "Formatted Excel File: ${OUT_CUR_XLS}"
                            echo "    Worksheets Included : [Overview & Memory] + [Apply Processes] + [Table & Stale Stats] + [Sessions & Txns]"
                        else
                            print_alert "ERROR generating Excel file:"
                            echo "${_CEXP_OUT}"
                        fi
                    else
                        print_warn "/usr/bin/perl not found. Raw stats saved in: ${CUR_STATS_DIR}"
                    fi
                    ;;
                *)
                    echo "Skipped Excel export. Raw stats retained in: ${CUR_STATS_DIR}"
                    ;;
            esac

            # 12e. Post-Export Prod vs. Current DB Memory & Replicat Parameter Comparisons
            #      (Strictly reads local prod_db_memory_params.cfg & prod_replicat_params.cfg -- ZERO Prod DB Connection!)
            _RAN_POST_CMP=0
            echo ""
            echo "=========================================================================="
            echo " OPTIONAL: PROD vs. CURRENT COMPARISON (LOCAL CONFIG FILES ONLY) | `date "+%d-%b-%Y %H:%M:%S %Z"`"
            echo "=========================================================================="
            echo "  (Uses already-collected stats from ${LAG_DB_TNS:-current DB} vs. local files in ${SCRIPT_DIR} -- NO Prod DB login!)"
            printf "Do you want to compare DB Memory Parameters against Prod (%s)? [y/n, Default: n]: " "${PROD_DB_MEM_FILE}"
            read RAW_PMCMP < /dev/tty
            _IN_PMCMP=`echo "${RAW_PMCMP}" | tr -d '\015 \t '`
            case "${_IN_PMCMP}" in
                [yY])
                    echo "    Select Prod DB section inside ${PROD_DB_MEM_FILE}:"
                    echo "      1] PROD_SOURCE   2] PROD_STAGING   3] PROD_TARGET"
                    printf "    Selection [1-3, Default: %s]: " "${PROD_MEM_TIER}"
                    read RAW_PT12 < /dev/tty
                    _IN_PT12=`echo "${RAW_PT12}" | tr -d '\015 \t '`
                    if [ "${_IN_PT12}" = "1" ]; then PROD_MEM_TIER="PROD_SOURCE"
                    elif [ "${_IN_PT12}" = "2" ]; then PROD_MEM_TIER="PROD_STAGING"
                    elif [ "${_IN_PT12}" = "3" ]; then PROD_MEM_TIER="PROD_TARGET"
                    fi
                    if [ -x "/usr/bin/perl" ]; then
                        echo ">>> Comparing Current DB (${LAG_DB_TNS:-connected DB}) vs. [${PROD_MEM_TIER}] in ${PROD_DB_MEM_FILE}..."
                        /usr/bin/perl "${WORKDIR}/compare_db_memory.pl" \
                            "${PROD_DB_MEM_FILE}" "${PROD_MEM_TIER}" \
                            "${CUR_STATS_DIR}/27_cur_db_mem_raw.psv" \
                            "${CUR_STATS_DIR}/03_sga_components.psv" \
                            "${CUR_STATS_DIR}/27_prod_db_mem_cmp.psv" >/dev/null 2>&1
                        display_db_memory_comparison "${CUR_STATS_DIR}/27_prod_db_mem_cmp.psv" "${PROD_MEM_TIER}"
                        _RAN_POST_CMP=1
                    fi
                    ;;
            esac

            printf "Do you want to compare %s Replicat parameters against Prod (%s)? [y/n, Default: n]: " "${CUR_REP_SHORT}" "${PROD_REP_PRM_FILE}"
            read RAW_PRCMP < /dev/tty
            _IN_PRCMP=`echo "${RAW_PRCMP}" | tr -d '\015 \t '`
            case "${_IN_PRCMP}" in
                [yY])
                    if [ -x "/usr/bin/perl" ]; then
                        echo ">>> Comparing ${CUR_REP_SHORT} .prm vs. [${CUR_REP_SHORT}] in ${PROD_REP_PRM_FILE}..."
                        /usr/bin/perl "${WORKDIR}/compare_rep_params.pl" \
                            "${PROD_REP_PRM_FILE}" "${CUR_REP_SHORT}" "${_PRM_CLEAN}" \
                            "${CUR_STATS_DIR}/06_rep_params.psv" "${CUR_REP_MODE}" \
                            "${CUR_STATS_DIR}/28_prod_rep_prm_cmp.psv" >/dev/null 2>&1
                        display_rep_param_comparison "${CUR_STATS_DIR}/28_prod_rep_prm_cmp.psv" "${CUR_REP_SHORT}"
                        _RAN_POST_CMP=1
                    fi
                    ;;
            esac

            if [ "${_RAN_POST_CMP}" -eq 1 ] && [ -n "${OUT_CUR_XLS}" ] && [ -x "/usr/bin/perl" ]; then
                printf "Update Excel workbook [%s] with these Prod comparison tables too? [y/n, Default: y]: " "${OUT_CUR_XLS}"
                read RAW_UPDCMP < /dev/tty
                _IN_UPDCMP=`echo "${RAW_UPDCMP}" | tr -d '\015 \t '`
                case "${_IN_UPDCMP}" in
                    [nN]) ;;
                    *)
                        /usr/bin/perl "${WORKDIR}/cur_stats_to_excel.pl" \
                            "${CUR_STATS_DIR}" "${OUT_CUR_XLS}" "${DEPLOYMENT}" \
                            "${CUR_REP_SHORT}" "${CUR_APPLY_NAME}" "${CUR_HRS}" "${CUR_REP_MODE}" >/dev/null 2>&1 && \
                            print_ok "Updated Excel workbook with Prod comparison tables: ${OUT_CUR_XLS}"
                        ;;
                esac
            fi

            # 12f. Post-Export Interactive KEYCOLS & DISABLE CONSTRAINTS Advisor
            if [ "${NEED_KEYCOL_REC}" -eq 1 ] || [ -n "${ACTIVE_LAG_TABLE}" ]; then
                echo ""
                echo "=========================================================================="
                echo " OPTIONAL: KEYCOLS & DISABLE CONSTRAINTS GUIDED ADVISOR | `date "+%d-%b-%Y %H:%M:%S %Z"`"
                echo "=========================================================================="
                printf "Do you need guidance on KEYCOLS and DISABLE CONSTRAINTS for table [%s]? [y/n, Default: n]: " "${ACTIVE_LAG_TABLE:-OWNER.TABLE}"
                read RAW_DO_KC < /dev/tty
                _DO_KC=`echo "${RAW_DO_KC}" | tr -d '\015 \t '`
                case "${_DO_KC}" in
                    [yY])
                        printf "Confirm or enter Target Table [OWNER.TABLE, Default: %s]: " "${ACTIVE_LAG_TABLE}"
                        read RAW_KCTBL < /dev/tty
                        _IN_KCTBL=`echo "${RAW_KCTBL}" | tr -d '\015 \t ' | tr '[:lower:]' '[:upper:]'`
                        [ -n "${_IN_KCTBL}" ] && KC_TBL="${_IN_KCTBL}" || KC_TBL="${ACTIVE_LAG_TABLE}"
                        KC_OWN=`echo "${KC_TBL}" | awk -F'.' '{print $1}'`
                        KC_TNM=`echo "${KC_TBL}" | awk -F'.' '{print $2}'`
                        if [ -z "${KC_TNM}" ]; then
                            KC_OWN="APP_OWNER"
                            KC_TNM="${KC_TBL}"
                            KC_TBL="${KC_OWN}.${KC_TNM}"
                        fi

                        KC_SAFE=`echo "${KC_TNM}" | tr -cd 'A-Za-z0-9_'`
                        KC_SUBDIR="${CUR_STATS_DIR}/keycols_guidance"
                        mkdir -p "${KC_SUBDIR}"
                        KC_EXTRACT_SQL="${KC_SUBDIR}/extract_table_index_struct_${KC_SAFE}.sql"
                        KC_STRUCT_FILE="${KC_SUBDIR}/table_index_structure_${KC_SAFE}.txt"

                        cat << EOF_KC_SQL > "${KC_EXTRACT_SQL}"
-- Run this SQL on Target DB (e.g., ${LAG_DB_TNS:-TGTDB}) to extract Table, Index, Constraint & Trigger structure
-- Output file saved in subfolder: ${KC_STRUCT_FILE}
SET ECHO OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 4000 TRIMSPOOL ON TAB OFF
SPOOL ${KC_STRUCT_FILE}
PROMPT SECTION:TABLE_STATS
SELECT owner || '|' || table_name || '|' || NVL(num_rows,0) || '|' || NVL(TO_CHAR(last_analyzed,'DD-MON-YYYY HH24:MI:SS'),'NEVER') || '|' || NVL(partitioned,'NO')
FROM dba_tables
WHERE owner = UPPER('${KC_OWN}') AND table_name = UPPER('${KC_TNM}');
PROMPT SECTION:COLUMNS
SELECT column_id || '|' || column_name || '|' || data_type || '|' || nullable || '|' || NVL(num_distinct,0) || '|' || NVL(num_nulls,0)
FROM dba_tab_columns
WHERE owner = UPPER('${KC_OWN}') AND table_name = UPPER('${KC_TNM}')
ORDER BY column_id;
PROMPT SECTION:INDEXES
SELECT i.index_name || '|' || i.uniqueness || '|' || i.index_type || '|' || i.status || '|' || NVL(i.distinct_keys,0) || '|' || NVL(i.num_rows,0) || '|' ||
       LISTAGG(c.column_name, ',') WITHIN GROUP (ORDER BY c.column_position)
FROM dba_indexes i
JOIN dba_ind_columns c ON c.index_owner = i.owner AND c.index_name = i.index_name
WHERE i.table_owner = UPPER('${KC_OWN}') AND i.table_name = UPPER('${KC_TNM}')
GROUP BY i.index_name, i.uniqueness, i.index_type, i.status, i.distinct_keys, i.num_rows
ORDER BY i.uniqueness DESC, i.index_name;
PROMPT SECTION:CONSTRAINTS
SELECT 'SELF|' || c.owner || '|' || c.table_name || '|' || c.constraint_name || '|' || c.constraint_type || '|' ||
       c.status || '|' || NVL(c.validated,'-') || '|' || NVL(c.r_owner,'-') || '|' || NVL(c.r_constraint_name,'-') || '|' ||
       NVL((SELECT LISTAGG(cc.column_name, ',') WITHIN GROUP (ORDER BY cc.position)
              FROM dba_cons_columns cc
             WHERE cc.owner = c.owner AND cc.constraint_name = c.constraint_name), '-')
FROM dba_constraints c
WHERE c.owner = UPPER('${KC_OWN}') AND c.table_name = UPPER('${KC_TNM}')
UNION ALL
SELECT 'CHILD|' || ch.owner || '|' || ch.table_name || '|' || ch.constraint_name || '|' || ch.constraint_type || '|' ||
       ch.status || '|' || NVL(ch.validated,'-') || '|' || NVL(ch.r_owner,'-') || '|' || NVL(ch.r_constraint_name,'-') || '|' ||
       NVL((SELECT LISTAGG(cc.column_name, ',') WITHIN GROUP (ORDER BY cc.position)
              FROM dba_cons_columns cc
             WHERE cc.owner = ch.owner AND cc.constraint_name = ch.constraint_name), '-')
FROM dba_constraints ch
JOIN dba_constraints p ON p.owner = ch.r_owner AND p.constraint_name = ch.r_constraint_name
WHERE ch.constraint_type = 'R'
  AND p.owner = UPPER('${KC_OWN}') AND p.table_name = UPPER('${KC_TNM}');
PROMPT SECTION:TRIGGERS
SELECT owner || '|' || trigger_name || '|' || trigger_type || '|' || status
FROM dba_triggers
WHERE table_owner = UPPER('${KC_OWN}') AND table_name = UPPER('${KC_TNM}');
SPOOL OFF
EOF_KC_SQL

                        echo ""
                        echo ">>> SQL QUERY TO EXTRACT TABLE, INDEX, CONSTRAINT & TRIGGER STRUCTURE FOR [${KC_TBL}]:"
                        echo "    (Saved in subfolder: ${KC_EXTRACT_SQL})"
                        echo "--------------------------------------------------------------------------"
                        cat "${KC_EXTRACT_SQL}"
                        echo "--------------------------------------------------------------------------"
                        echo ""
                        echo "How would you like to provide the structure for [${KC_TBL}]?"
                        echo "  1] Upload / place the structure file into ${KC_SUBDIR} (supports SQL output above OR raw DDL)"
                        echo "  2] Auto-run the SQL query right now on connected DB (${LAG_DB_TNS:-current}) & save to ${KC_STRUCT_FILE}"
                        printf "Selection [1-2, Default: 1]: "
                        read RAW_KCMODE < /dev/tty
                        _KCMODE=`echo "${RAW_KCMODE}" | tr -d '\015 \t '`
                        [ -z "${_KCMODE}" ] && _KCMODE="1"

                        _KC_IN_FILE="${KC_STRUCT_FILE}"
                        if [ "${_KCMODE}" = "2" ]; then
                            echo ">>> Running structure extraction SQL on connected Target DB..."
                            _KC_RUN_SQL="${WORKDIR}/_kc_autorun_${CUR_RUN_TS}.sql"
                            cat << EOF_KCA > "${_KC_RUN_SQL}"
WHENEVER OSERROR EXIT FAILURE
WHENEVER SQLERROR EXIT SQL.SQLCODE
SET TERMOUT OFF DEFINE OFF
CONNECT ${LAG_CONN_STR}
WHENEVER SQLERROR CONTINUE
@${KC_EXTRACT_SQL}
EXIT
EOF_KCA
                            chmod 600 "${_KC_RUN_SQL}"
                            "${SQLPLUS_BIN}" -s /nolog @"${_KC_RUN_SQL}" > "${WORKDIR}/_kc_autorun.log" 2>&1
                            rm -f "${_KC_RUN_SQL}"
                            if [ -s "${KC_STRUCT_FILE}" ]; then
                                print_ok "Extracted table/index structure to: ${KC_STRUCT_FILE}"
                            else
                                print_alert "Auto-extraction returned empty file. Check ${WORKDIR}/_kc_autorun.log or upload manually."
                            fi
                        else
                            echo ""
                            echo ">>> Please upload/save the table & index structure file into subfolder: ${KC_SUBDIR}"
                            printf "Enter filename in %s (or full path) [Default: %s]: " "${KC_SUBDIR}" "${KC_STRUCT_FILE}"
                            read RAW_KCF < /dev/tty
                            _IN_KCF=`echo "${RAW_KCF}" | tr -d '\015 \t '`
                            if [ -n "${_IN_KCF}" ]; then
                                case "${_IN_KCF}" in
                                    /*) _KC_IN_FILE="${_IN_KCF}" ;;
                                    *)  _KC_IN_FILE="${KC_SUBDIR}/${_IN_KCF}" ;;
                                esac
                            fi
                        fi

                        if [ -s "${_KC_IN_FILE}" ] && [ -x "/usr/bin/perl" ]; then
                            _KC_ADV_OUT="${KC_SUBDIR}/keycols_constraints_advice_${KC_SAFE}.txt"
                            echo ""
                            /usr/bin/perl "${WORKDIR}/analyze_keycols_constraints.pl" "${_KC_IN_FILE}" "${KC_TBL}" "${_KC_ADV_OUT}" | \
                                awk -v red="${C_RED}" -v bg="${C_RED_BG}" -v grn="${C_GRN}" -v rst="${C_RST}" '{
                                    if ($0 ~ /\[ALERT|\[CRITICAL|\[SAFETY GUARDRAIL|\[REQUIRED SAFETY CHECK|\[WARN/) {
                                        printf "%s%s%s\n", red, $0, rst
                                    } else {
                                        print $0
                                    }
                                }'
                            print_ok "Full KEYCOLS & Constraints advisory saved to: ${_KC_ADV_OUT}"
                        else
                            print_warn "File not found or empty: [${_KC_IN_FILE}]. Upload it to ${KC_SUBDIR} and re-run Option [12] anytime."
                        fi
                        ;;
                esac
            fi

            # 12g. Post-Export Optional LIVE Replicat Speed / Velocity Capture (T1 -> Countdown -> T2)
            echo ""
            echo "=========================================================================="
            echo " OPTIONAL: LIVE REPLICAT SPEED / VELOCITY CAPTURE (Real-Time Stopwatch) | `date "+%d-%b-%Y %H:%M:%S %Z"`"
            echo "=========================================================================="
            echo " (Direct DB + Checkpoint delta; immune to OGG-25116 send/stats timeouts)"
            printf "Run LIVE Replicat speed capture now for %s? [y/n, Default: n]: " "${CUR_REP_SHORT}"
            read RAW_DO_LIVE < /dev/tty
            CONFIRM_LIVE=`echo "${RAW_DO_LIVE}" | tr -d '\015 \t '`
            case "${CONFIRM_LIVE}" in
                [yY])
                    CUR_VEL_SEC=""
                    while [ -z "${CUR_VEL_SEC}" ]; do
                        printf "Enter live stopwatch wait time in SECONDS [Recommended: 30 or 60, Default: 30]: "
                        read RAW_CVEL < /dev/tty
                        _IN_VEL=`echo "${RAW_CVEL}" | tr -d '\015 \t '`
                        [ -z "${_IN_VEL}" ] && _IN_VEL="30"
                        echo "${_IN_VEL}" | grep -E '^[0-9]+$' > /dev/null
                        if [ $? -ne 0 ] || [ "${_IN_VEL}" -le 0 ]; then
                            print_warn "Please enter a positive integer in seconds (e.g. 30 or 60)."
                            continue
                        fi
                        if [ "${_IN_VEL}" -gt 120 ]; then
                            _VEL_MIN=`awk -v s="${_IN_VEL}" 'BEGIN { printf "%.1f", s/60.0 }'`
                            print_warn "${_IN_VEL} seconds = ${_VEL_MIN} minute(s) of LIVE real-time waiting! (Live stopwatch, NOT historical lookback; 30-60s recommended.)"
                            printf "Are you sure you want to wait ${_VEL_MIN} minutes? [y/n, Default: n]: "
                            read RAW_LONGW < /dev/tty
                            _CONF_LW=`echo "${RAW_LONGW}" | tr -d '\015 \t '`
                            case "${_CONF_LW}" in
                                [yY]) CUR_VEL_SEC="${_IN_VEL}" ;;
                                *)    echo ">>> Good catch! Let's pick a shorter interval (e.g. 30 or 60)." ;;
                            esac
                        else
                            CUR_VEL_SEC="${_IN_VEL}"
                        fi
                    done

                    _VEL_T1_INFO="${CUR_STATS_DIR}/_vel_t1_info.raw"
                    _VEL_T2_INFO="${CUR_STATS_DIR}/_vel_t2_info.raw"
                    _VEL_T1_SQL="${WORKDIR}/_cur_vel_t1_${CUR_RUN_TS}.sql"
                    _VEL_T2_SQL="${WORKDIR}/_cur_vel_t2_${CUR_RUN_TS}.sql"
                    _VEL_T1_ERR="${WORKDIR}/_cur_vel_t1_${CUR_RUN_TS}.log"
                    _VEL_T2_ERR="${WORKDIR}/_cur_vel_t2_${CUR_RUN_TS}.log"

                    echo ""
                    echo ">>> [Live 1/3] Capturing T1 baseline snapshot for ${CUR_REP_SHORT}..."
                    run_ogg_cmd "${_VEL_T1_INFO}" "info replicat ${CUR_REP_SHORT} detail"
                    cat << EOF_VEL_T1 > "${_VEL_T1_SQL}"
WHENEVER OSERROR EXIT FAILURE
WHENEVER SQLERROR EXIT SQL.SQLCODE
SET ECHO OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 4000
SET TRIMSPOOL ON TAB OFF TERMOUT OFF COLSEP '|' NUMWIDTH 20
SET DEFINE OFF
CONNECT ${LAG_CONN_STR}
WHENEVER SQLERROR CONTINUE

SPOOL ${CUR_STATS_DIR}/21_vel_t1_meta.psv
SELECT ROUND((SYSDATE - TO_DATE('1970-01-01','YYYY-MM-DD')) * 86400) || '|' ||
       state || '|' || NVL(total_applied, 0) || '|' ||
       NVL(ROUND((CAST(lwm_message_create_time AS DATE) - TO_DATE('1970-01-01','YYYY-MM-DD')) * 86400), 0) || '|' ||
       NVL(ROUND((SYSDATE - CAST(lwm_message_create_time AS DATE)) * 86400, 2), 0) || '|' ||
       NVL(ROUND((CAST(hwm_message_create_time AS DATE) - TO_DATE('1970-01-01','YYYY-MM-DD')) * 86400), 0) || '|' ||
       NVL(TO_CHAR(lwm_message_create_time, 'DD-MON-YYYY HH24:MI:SS'), 'N/A')
FROM v\$gg_apply_coordinator
WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}');
SPOOL OFF

SPOOL ${CUR_STATS_DIR}/22_vel_t1_srv.psv
SELECT server_id || '|' || sid || '|' || state || '|' ||
       NVL(total_messages_applied, 0) || '|' || NVL(elapsed_apply_time, 0) || '|' ||
       NVL(transaction_id, '-')
FROM v\$gg_apply_server
WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}')
ORDER BY server_id;
SPOOL OFF

SPOOL ${CUR_STATS_DIR}/23_vel_t1_txn.psv
SELECT s.sid || '|' || s.serial# || '|' || NVL(s.sql_id, '-') || '|' ||
       NVL(s.event, '-') || '|' || NVL(TO_CHAR(s.blocking_session), '-') || '|' ||
       NVL(t.used_urec, 0) || '|' || NVL(t.used_ublk, 0) || '|' ||
       NVL(q.buffer_gets, 0) || '|' || NVL(q.rows_processed, 0) || '|' || NVL(q.executions, 0)
FROM v\$session s
LEFT JOIN v\$transaction t ON s.saddr = t.ses_addr
LEFT JOIN v\$sql q ON s.sql_id = q.sql_id AND s.sql_child_number = q.child_number
WHERE s.sid IN (SELECT sid FROM v\$gg_apply_server WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}'))
ORDER BY s.sid;
SPOOL OFF

SPOOL ${CUR_STATS_DIR}/24_vel_t1_tbl.psv
SELECT UPPER(TRIM(destination_table_owner)) || '.' || UPPER(TRIM(destination_table_name)) || '|' ||
       SUM(NVL(total_inserts, 0)) || '|' || SUM(NVL(total_updates, 0)) || '|' || SUM(NVL(total_deletes, 0)) || '|' ||
       SUM(NVL(total_inserts, 0) + NVL(total_updates, 0) + NVL(total_deletes, 0))
FROM v\$goldengate_table_stats
WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}')
  AND UPPER(destination_table_name) NOT LIKE '%HEARTBEAT%'
  AND UPPER(destination_table_name) NOT LIKE '%GG_HB%'
  AND UPPER(destination_table_name) NOT LIKE '%GG_CHKPT%'
  AND UPPER(destination_table_name) NOT LIKE '%CHKPT%'
  AND UPPER(NVL(destination_table_owner, 'X')) NOT LIKE '%GGADMIN%'
GROUP BY UPPER(TRIM(destination_table_owner)), UPPER(TRIM(destination_table_name));
SPOOL OFF

EXIT
EOF_VEL_T1
                    chmod 600 "${_VEL_T1_SQL}"
                    "${SQLPLUS_BIN}" -s /nolog @"${_VEL_T1_SQL}" > "${_VEL_T1_ERR}" 2>&1
                    rm -f "${_VEL_T1_SQL}"

                    echo ">>> [Live 2/3] Sampling ${CUR_REP_SHORT} for ${CUR_VEL_SEC}s (Live Countdown)..."
                    _REM="${CUR_VEL_SEC}"
                    while [ "${_REM}" -gt 0 ]; do
                        printf "\r    Waiting... %4ds remaining (Press Ctrl+C to cancel)   " "${_REM}"
                        if [ "${_REM}" -gt 10 ]; then
                            _STEP=5
                            [ `expr ${_REM} - 10` -lt 5 ] && _STEP=`expr ${_REM} - 10`
                        else
                            _STEP=1
                        fi
                        sleep "${_STEP}"
                        _REM=`expr ${_REM} - ${_STEP}`
                    done
                    printf "\r    Waiting...    0s remaining - Capturing T2 snapshot now!       \n"

                    echo ">>> [Live 3/3] Capturing T2 snapshot & computing live speed..."
                    run_ogg_cmd "${_VEL_T2_INFO}" "info replicat ${CUR_REP_SHORT} detail"
                    cat << EOF_VEL_T2 > "${_VEL_T2_SQL}"
WHENEVER OSERROR EXIT FAILURE
WHENEVER SQLERROR EXIT SQL.SQLCODE
SET ECHO OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 4000
SET TRIMSPOOL ON TAB OFF TERMOUT OFF COLSEP '|' NUMWIDTH 20
SET DEFINE OFF
CONNECT ${LAG_CONN_STR}
WHENEVER SQLERROR CONTINUE

SPOOL ${CUR_STATS_DIR}/21_vel_t2_meta.psv
SELECT ROUND((SYSDATE - TO_DATE('1970-01-01','YYYY-MM-DD')) * 86400) || '|' ||
       state || '|' || NVL(total_applied, 0) || '|' ||
       NVL(ROUND((CAST(lwm_message_create_time AS DATE) - TO_DATE('1970-01-01','YYYY-MM-DD')) * 86400), 0) || '|' ||
       NVL(ROUND((SYSDATE - CAST(lwm_message_create_time AS DATE)) * 86400, 2), 0) || '|' ||
       NVL(ROUND((CAST(hwm_message_create_time AS DATE) - TO_DATE('1970-01-01','YYYY-MM-DD')) * 86400), 0) || '|' ||
       NVL(TO_CHAR(lwm_message_create_time, 'DD-MON-YYYY HH24:MI:SS'), 'N/A')
FROM v\$gg_apply_coordinator
WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}');
SPOOL OFF

SPOOL ${CUR_STATS_DIR}/22_vel_t2_srv.psv
SELECT server_id || '|' || sid || '|' || state || '|' ||
       NVL(total_messages_applied, 0) || '|' || NVL(elapsed_apply_time, 0) || '|' ||
       NVL(transaction_id, '-')
FROM v\$gg_apply_server
WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}')
ORDER BY server_id;
SPOOL OFF

SPOOL ${CUR_STATS_DIR}/23_vel_t2_txn.psv
SELECT s.sid || '|' || s.serial# || '|' || NVL(s.sql_id, '-') || '|' ||
       NVL(s.event, '-') || '|' || NVL(TO_CHAR(s.blocking_session), '-') || '|' ||
       NVL(t.used_urec, 0) || '|' || NVL(t.used_ublk, 0) || '|' ||
       NVL(q.buffer_gets, 0) || '|' || NVL(q.rows_processed, 0) || '|' || NVL(q.executions, 0)
FROM v\$session s
LEFT JOIN v\$transaction t ON s.saddr = t.ses_addr
LEFT JOIN v\$sql q ON s.sql_id = q.sql_id AND s.sql_child_number = q.child_number
WHERE s.sid IN (SELECT sid FROM v\$gg_apply_server WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}'))
ORDER BY s.sid;
SPOOL OFF

SPOOL ${CUR_STATS_DIR}/24_vel_t2_tbl.psv
SELECT UPPER(TRIM(destination_table_owner)) || '.' || UPPER(TRIM(destination_table_name)) || '|' ||
       SUM(NVL(total_inserts, 0)) || '|' || SUM(NVL(total_updates, 0)) || '|' || SUM(NVL(total_deletes, 0)) || '|' ||
       SUM(NVL(total_inserts, 0) + NVL(total_updates, 0) + NVL(total_deletes, 0))
FROM v\$goldengate_table_stats
WHERE UPPER(apply_name) = UPPER('${CUR_APPLY_NAME}')
  AND UPPER(destination_table_name) NOT LIKE '%HEARTBEAT%'
  AND UPPER(destination_table_name) NOT LIKE '%GG_HB%'
  AND UPPER(destination_table_name) NOT LIKE '%GG_CHKPT%'
  AND UPPER(destination_table_name) NOT LIKE '%CHKPT%'
  AND UPPER(NVL(destination_table_owner, 'X')) NOT LIKE '%GGADMIN%'
GROUP BY UPPER(TRIM(destination_table_owner)), UPPER(TRIM(destination_table_name));
SPOOL OFF

EXIT
EOF_VEL_T2
                    chmod 600 "${_VEL_T2_SQL}"
                    "${SQLPLUS_BIN}" -s /nolog @"${_VEL_T2_SQL}" > "${_VEL_T2_ERR}" 2>&1
                    rm -f "${_VEL_T2_SQL}"

                    for _VPF in "${CUR_STATS_DIR}"/2*_vel_t*_*.psv; do
                        if [ -f "${_VPF}" ]; then
                            awk 'NF > 0 && /\|/ && !/^(ORA-|SP2-)/' "${_VPF}" > "${_VPF}.clean"
                            mv "${_VPF}.clean" "${_VPF}"
                        fi
                    done

                    if [ -x "/usr/bin/perl" ]; then
                        /usr/bin/perl "${WORKDIR}/analyze_rep_velocity.pl" \
                            "${CUR_STATS_DIR}" "${CUR_REP_SHORT}" "${CUR_APPLY_NAME}" \
                            "${_VEL_T1_INFO}" "${_VEL_T2_INFO}" "${CUR_VEL_SEC}"
                    fi

                    if [ -s "${CUR_STATS_DIR}/00_velocity_summary.psv" ]; then
                        echo ""
                        echo "=========================================================================="
                        echo " LIVE REPLICAT SPEED, VELOCITY & CATCH-UP ETA: ${CUR_REP_SHORT} (${CUR_VEL_SEC}s Sample)"
                        echo "=========================================================================="
                        awk -F'|' -v red="${C_RED}" -v grn="${C_GRN}" -v rst="${C_RST}" '{
                            if ($2 ~ /^(STALLED|NOT MOVING|SLOW SQL|FALLING)/) {
                                printf "%s    %-40s : %-32s | %s%s\n", red, $1, $2, $3, rst
                            } else if ($2 ~ /^(ALL CAUGHT UP|CATCHING UP)/) {
                                printf "    %-40s : %s%-32s%s | %s\n", $1, grn, $2, rst, $3
                            } else {
                                printf "    %-40s : %-32s | %s\n", $1, $2, $3
                            }
                        }' "${CUR_STATS_DIR}/00_velocity_summary.psv"
                        if [ -s "${CUR_STATS_DIR}/00_velocity_workers.psv" ]; then
                            echo "    --- Per-Worker Live Throughput (Apply Servers) ---"
                            awk -F'|' 'BEGIN { printf "    %-5s %-6s %-22s %10s %10s %10s %10s  %-14s %-18s %s\n", "SRVID", "SID", "STATE", "LCR/s", "UNDO/s", "GETS/s", "LCR_DEL", "SQL_ID", "WAIT_EVENT", "BLK_SID"
                                               printf "    %-5s %-6s %-22s %10s %10s %10s %10s  %-14s %-18s %s\n", "-----", "------", "----------------------", "----------", "----------", "----------", "----------", "--------------", "------------------", "-------" }
                                       { printf "    %-5s %-6s %-22s %10s %10s %10s %10s  %-14s %-18s %s\n", $1, $2, substr($3,1,22), $5, $7, $9, $4, substr($10,1,14), substr($11,1,18), $12 }' "${CUR_STATS_DIR}/00_velocity_workers.psv"
                        fi
                        if [ -s "${CUR_STATS_DIR}/00_velocity_tables.psv" ]; then
                            echo "    --- Actively Moving Tables During Sample Window (Top 10, Heartbeat Excluded) ---"
                            awk -F'|' 'BEGIN { printf "    %-36s %10s %10s %10s %11s %12s\n", "OWNER.TABLE", "INS_DELTA", "UPD_DELTA", "DEL_DELTA", "TOT_DELTA", "LIVE_ROWS/s"
                                               printf "    %-36s %10s %10s %10s %11s %12s\n", "------------------------------------", "----------", "----------", "----------", "-----------", "------------" }
                                       { printf "    %-36s %10s %10s %10s %11s %12s\n", substr($1,1,36), $2, $3, $4, $5, $6 }' "${CUR_STATS_DIR}/00_velocity_tables.psv"
                        fi
                        echo "=========================================================================="

                        if [ -x "/usr/bin/perl" ]; then
                            if [ -n "${OUT_CUR_XLS}" ]; then
                                printf "Update Excel workbook [%s] with these Live Speed results too? [y/n, Default: y]: " "${OUT_CUR_XLS}"
                                read RAW_UPD_XLS < /dev/tty
                                _CONF_UX=`echo "${RAW_UPD_XLS}" | tr -d '\015 \t '`
                                case "${_CONF_UX}" in
                                    [nN]) ;;
                                    *)
                                        _CEXP2=`/usr/bin/perl "${WORKDIR}/cur_stats_to_excel.pl" \
                                            "${CUR_STATS_DIR}" "${OUT_CUR_XLS}" "${DEPLOYMENT}" \
                                            "${CUR_REP_SHORT}" "${CUR_APPLY_NAME}" "${CUR_HRS}" "${CUR_REP_MODE}" 2>&1`
                                        if [ $? -eq 0 ]; then
                                            print_ok "Updated Excel workbook with Live Velocity results: ${OUT_CUR_XLS}"
                                        else
                                            print_alert "ERROR updating Excel file: ${_CEXP2}"
                                        fi
                                        ;;
                                esac
                            else
                                printf "Export full stats + Live Speed results to a formatted Excel (.xlsx) file now? [y/n, Default: n]: "
                                read RAW_NEW_XLS < /dev/tty
                                _CONF_NX=`echo "${RAW_NEW_XLS}" | tr -d '\015 \t '`
                                case "${_CONF_NX}" in
                                    [yY])
                                        DEF_CUR_XLS="${LAG_REPORT_DIR}/ogg_current_stats_${DEPLOYMENT}_${CUR_REP_SHORT}_${CUR_RUN_TS}.xlsx"
                                        printf "Enter output Excel path [Press Enter for: %s]: " "${DEF_CUR_XLS}"
                                        read RAW_CXLS2 < /dev/tty
                                        OUT_CUR_XLS=`echo "${RAW_CXLS2}" | tr -d '\015 \t '`
                                        [ -z "${OUT_CUR_XLS}" ] && OUT_CUR_XLS="${DEF_CUR_XLS}"
                                        _CEXP2=`/usr/bin/perl "${WORKDIR}/cur_stats_to_excel.pl" \
                                            "${CUR_STATS_DIR}" "${OUT_CUR_XLS}" "${DEPLOYMENT}" \
                                            "${CUR_REP_SHORT}" "${CUR_APPLY_NAME}" "${CUR_HRS}" "${CUR_REP_MODE}" 2>&1`
                                        if [ $? -eq 0 ]; then
                                            print_ok "Exported Excel workbook with Historical + Live Speed: ${OUT_CUR_XLS}"
                                        else
                                            print_alert "ERROR generating Excel file: ${_CEXP2}"
                                        fi
                                        ;;
                                esac
                            fi
                        fi
                    fi
                    ;;
                *)
                    echo "Skipped live velocity capture."
                    ;;
            esac

            # ==================================================================
            # 12z. OPTIONAL: PINPOINT RESPONSIBLE REPLICAT(S), SQL_ID & TABLE
            #      FOR A SPECIFIC TIME WINDOW (ASH-First -> AWR Fallback, DELETE/UPDATE ONLY)
            #      Uses prod_replicat_params.cfg to map tables to 1 or more Replicats
            # ==================================================================
            echo ""
            printf "Pinpoint exact Replicat(s), SQL_ID & Table(s) for a specific time window (ASH/AWR + prod_replicat_params.cfg)? [y/n, Default: n]: "
            read RAW_PIN < /dev/tty
            _DO_PIN=`echo "${RAW_PIN}" | tr -d '\015 \t '`
            case "${_DO_PIN}" in
                [yY])
                    _PIN_DEF_ST=`date +"%Y-%m-%d 00:00:00"`
                    _PIN_DEF_EN=`date +"%Y-%m-%d %H:%M:%S"`
                    printf "  Enter Start Time (US/Eastern) [YYYY-MM-DD or DD-MON-YYYY HH24:MI:SS, Default: %s]: " "${_PIN_DEF_ST}"
                    read RAW_PST < /dev/tty
                    _PIN_ST=`echo "${RAW_PST}" | tr -d '\015'`
                    [ -z "${_PIN_ST}" ] && _PIN_ST="${_PIN_DEF_ST}"

                    printf "  Enter End Time   (US/Eastern) [YYYY-MM-DD or DD-MON-YYYY HH24:MI:SS, Default: %s]: " "${_PIN_DEF_EN}"
                    read RAW_PEN < /dev/tty
                    _PIN_EN=`echo "${RAW_PEN}" | tr -d '\015'`
                    [ -z "${_PIN_EN}" ] && _PIN_EN="${_PIN_DEF_EN}"

                    if [ -x "/usr/bin/perl" ]; then
                        _PIN_ST=`/usr/bin/perl "${WORKDIR}/normalize_ts.pl" "${_PIN_ST}" "00:00:00"`
                        _PIN_EN=`/usr/bin/perl "${WORKDIR}/normalize_ts.pl" "${_PIN_EN}" "23:59:59"`
                    fi

                    printf "  Filter to Replicat [Enter for ALL on this DB, or %s]: " "${CUR_REP_SHORT}"
                    read RAW_PREP < /dev/tty
                    _PIN_REP=`echo "${RAW_PREP}" | tr -d '\015 \t ' | tr '[:lower:]' '[:upper:]'`
                    [ -z "${_PIN_REP}" ] && _PIN_REP="ALL"

                    _PIN_ASH_SQL="${WORKDIR}/_pin_ash_${CUR_RUN_TS}.sql"
                    _PIN_AWR_SQL="${WORKDIR}/_pin_awr_${CUR_RUN_TS}.sql"
                    _PIN_ASH_RAW="${WORKDIR}/_pin_ash_raw_${CUR_RUN_TS}.psv"
                    _PIN_AWR_RAW="${WORKDIR}/_pin_awr_raw_${CUR_RUN_TS}.psv"
                    _PIN_OUT_PSV="${CUR_STATS_DIR}/30_window_sql_attribution.psv"
                    _PIN_OUT_TXT="${CUR_STATS_DIR}/30_window_sql_attribution.txt"
                    cat /dev/null > "${_PIN_ASH_RAW}"
                    cat /dev/null > "${_PIN_AWR_RAW}"
                    cat /dev/null > "${_PIN_OUT_PSV}"

                    if [ "${_PIN_REP}" = "ALL" ]; then
                        _PIN_EXACT_EXPR="0"
                    else
                        _PIN_EXACT_EXPR="CASE WHEN UPPER(NVL(h.module,' ')) LIKE '%OGG$' || UPPER('${_PIN_REP}') || '%' OR UPPER(NVL(h.action,' ')) LIKE '%OGG$' || UPPER('${_PIN_REP}') || '%' OR UPPER(NVL(h.module,' ')) LIKE '%' || UPPER('${_PIN_REP}') || '%' OR UPPER(NVL(h.action,' ')) LIKE '%' || UPPER('${_PIN_REP}') || '%' OR UPPER(NVL(h.client_id,' ')) LIKE '%' || UPPER('${_PIN_REP}') || '%' THEN 1 ELSE 0 END"
                    fi

                    echo ">>> Querying Target DB ASH first (DELETE & UPDATE ONLY) for window [${_PIN_ST} -> ${_PIN_EN}]..."
                    cat << EOF_PIN_ASH > "${_PIN_ASH_SQL}"
WHENEVER OSERROR EXIT FAILURE
WHENEVER SQLERROR CONTINUE
SET ECHO OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 4000
SET TRIMSPOOL ON TAB OFF TERMOUT OFF COLSEP '|' NUMWIDTH 20 LONG 4000
SET DEFINE OFF SQLBLANKLINES ON
CONNECT ${LAG_CONN_STR}
SPOOL ${_PIN_ASH_RAW}
WITH awr_snaps AS (
    SELECT s.dbid, s.instance_number, s.snap_id
    FROM dba_hist_snapshot s
    WHERE s.end_interval_time   >= TO_TIMESTAMP('${_PIN_ST}', 'YYYY-MM-DD HH24:MI:SS')
      AND s.begin_interval_time <= TO_TIMESTAMP('${_PIN_EN}', 'YYYY-MM-DD HH24:MI:SS')
      AND s.dbid = (
          SELECT dbid FROM (
              SELECT dbid FROM dba_hist_snapshot
              WHERE end_interval_time   >= TO_TIMESTAMP('${_PIN_ST}', 'YYYY-MM-DD HH24:MI:SS')
                AND begin_interval_time <= TO_TIMESTAMP('${_PIN_EN}', 'YYYY-MM-DD HH24:MI:SS')
              ORDER BY snap_id DESC
          ) WHERE ROWNUM = 1
      )
),
ash_raw AS (
    SELECT
          h.dbid
         ,h.sql_id
         ,t.command_type
         ,CASE WHEN (${_PIN_EXACT_EXPR}) = 1 THEN 1 ELSE 2 END AS match_tier
         ,NVL(h.action, NVL(h.module, NVL(h.program, '-'))) AS sess_tag
         ,NULLIF(h.current_obj#, -1) AS cur_obj_id
         ,REPLACE(REPLACE(REPLACE(SUBSTR(DBMS_LOB.SUBSTR(t.sql_text, 500, 1), 1, 360), CHR(10), ' '), CHR(13), ' '), '|', ' ') AS sql_snippet
    FROM dba_hist_active_sess_history h
    JOIN awr_snaps sn
      ON sn.dbid = h.dbid AND sn.instance_number = h.instance_number AND sn.snap_id = h.snap_id
    JOIN dba_hist_sqltext t
      ON t.dbid = h.dbid AND t.sql_id = h.sql_id
    WHERE h.sample_time >= TO_TIMESTAMP('${_PIN_ST}', 'YYYY-MM-DD HH24:MI:SS')
      AND h.sample_time <= TO_TIMESTAMP('${_PIN_EN}', 'YYYY-MM-DD HH24:MI:SS')
      AND h.sql_id IS NOT NULL
      AND t.command_type IN (6, 7)
      AND UPPER(DBMS_LOB.SUBSTR(t.sql_text, 400, 1)) NOT LIKE '%HEARTBEAT%'
      AND UPPER(DBMS_LOB.SUBSTR(t.sql_text, 400, 1)) NOT LIKE '%GG_HB%'
      AND UPPER(DBMS_LOB.SUBSTR(t.sql_text, 400, 1)) NOT LIKE '%GG_LAG%'
      AND UPPER(DBMS_LOB.SUBSTR(t.sql_text, 400, 1)) NOT LIKE '%GG_CHKPT%'
      AND UPPER(DBMS_LOB.SUBSTR(t.sql_text, 400, 1)) NOT LIKE '%CHKPT%'
      AND (
             (${_PIN_EXACT_EXPR}) = 1
          OR UPPER(NVL(h.program,' ')) LIKE '%(AS%'
          OR UPPER(NVL(h.program,' ')) LIKE '%(AP%'
          OR UPPER(NVL(h.module,' '))  LIKE '%GOLDENGATE%'
          OR UPPER(NVL(h.module,' '))  LIKE '%OGG$%'
          OR UPPER(NVL(h.action,' '))  LIKE '%OGG$%'
          OR UPPER(NVL(h.action,' '))  LIKE '%APPLY SERVER%'
          OR UPPER(NVL(h.program,' ')) LIKE '%REPLICAT%'
      )
),
ash_agg AS (
    SELECT
          dbid, sql_id
         ,CASE command_type WHEN 6 THEN 'UPDATE' WHEN 7 THEN 'DELETE' ELSE 'DML' END AS op_type
         ,MIN(match_tier) AS best_tier
         ,COUNT(*) * 10 AS ash_sec
         ,MAX(CASE WHEN match_tier = 1 THEN sess_tag ELSE NULL END) AS exact_tag
         ,MAX(sess_tag) AS any_tag
         ,MAX(cur_obj_id) AS top_obj_id
         ,sql_snippet
    FROM ash_raw
    GROUP BY dbid, sql_id, command_type, sql_snippet
),
st_agg AS (
    SELECT
          st.dbid, st.sql_id
         ,ROUND(SUM(NVL(st.elapsed_time_delta, 0)) / 1000000, 2) AS elapsed_sec
         ,SUM(NVL(st.executions_delta, 0)) AS executions
         ,ROUND(CASE WHEN SUM(NVL(st.executions_delta, 0)) > 0 THEN (SUM(NVL(st.elapsed_time_delta, 0)) / 1000) / SUM(NVL(st.executions_delta, 0)) ELSE 0 END, 2) AS avg_ms_exec
         ,SUM(NVL(st.rows_processed_delta, 0)) AS rows_proc
         ,MAX(st.parsing_schema_name) AS parsing_schema
    FROM dba_hist_sqlstat st
    JOIN awr_snaps sn ON sn.dbid = st.dbid AND sn.instance_number = st.instance_number AND sn.snap_id = st.snap_id
    GROUP BY st.dbid, st.sql_id
),
ranked_ash AS (
    SELECT
          ROW_NUMBER() OVER (ORDER BY a.best_tier ASC, GREATEST(NVL(s.elapsed_sec, 0), a.ash_sec) DESC) AS rn
         ,CASE WHEN a.best_tier = 1 THEN 'ASH_EXACT' ELSE 'ASH_OGG' END AS src_tag
         ,a.sql_id, a.op_type
         ,COALESCE(
              (SELECT MAX(p.object_owner || '.' || p.object_name) FROM dba_hist_sql_plan p
                WHERE p.dbid = a.dbid AND p.sql_id = a.sql_id AND p.operation IN ('UPDATE','DELETE') AND p.object_name IS NOT NULL
                  AND UPPER(p.object_name) NOT LIKE '%HEARTBEAT%' AND UPPER(p.object_name) NOT LIKE '%CHKPT%' AND UPPER(NVL(p.object_owner,'X')) NOT LIKE '%GGADMIN%'),
              (SELECT MAX(o.owner || '.' || o.object_name) FROM dba_objects o
                WHERE o.object_id = a.top_obj_id AND o.object_type LIKE 'TABLE%' AND UPPER(o.owner) NOT IN ('SYS','SYSTEM','XDB','AUDSYS')
                  AND UPPER(o.object_name) NOT LIKE '%HEARTBEAT%' AND UPPER(o.object_name) NOT LIKE '%CHKPT%'),
              (SELECT MAX(p.object_owner || '.' || p.object_name) FROM dba_hist_sql_plan p
                WHERE p.dbid = a.dbid AND p.sql_id = a.sql_id AND p.object_type LIKE 'TABLE%' AND p.object_name IS NOT NULL),
              UPPER(REPLACE(REGEXP_SUBSTR(REGEXP_REPLACE(a.sql_snippet, '/\*.*?\*/', ' '),
                  '(UPDATE|DELETE[[:space:]]+FROM|DELETE)[[:space:]]+("?[A-Za-z0-9_$#]+"?(\.("?[A-Za-z0-9_$#]+"?))?)', 1, 1, 'i', 2), '"', '')),
              'N/A'
          ) AS table_involved
         ,GREATEST(NVL(s.elapsed_sec, 0), a.ash_sec) AS elapsed_sec
         ,NVL(s.executions, 0) AS executions
         ,NVL(s.avg_ms_exec, 0) AS avg_ms_exec
         ,NVL(s.rows_proc, 0) AS rows_proc
         ,NVL(s.parsing_schema, '-') AS parsing_schema
         ,a.sql_snippet
         ,REPLACE(NVL(a.exact_tag, a.any_tag), '|', ' ') AS sess_tag
    FROM ash_agg a
    LEFT JOIN st_agg s ON s.dbid = a.dbid AND s.sql_id = a.sql_id
)
SELECT 'WIN|' || src_tag || '|' || sql_id || '|' || op_type || '|' || table_involved || '|' ||
       elapsed_sec || '|' || executions || '|' || avg_ms_exec || '|' ||
       rows_proc || '|' || parsing_schema || '|' || sql_snippet || '|' || sess_tag
FROM ranked_ash
WHERE rn <= 25
ORDER BY rn;
SPOOL OFF
EXIT
EOF_PIN_ASH
                    chmod 600 "${_PIN_ASH_SQL}"
                    "${SQLPLUS_BIN}" -s /nolog @"${_PIN_ASH_SQL}" > /dev/null 2>&1
                    rm -f "${_PIN_ASH_SQL}"
                    awk 'NF > 0 && /\|/ && !/^(ORA-|SP2-)/' "${_PIN_ASH_RAW}" > "${_PIN_ASH_RAW}.clean"
                    mv "${_PIN_ASH_RAW}.clean" "${_PIN_ASH_RAW}"

                    if [ ! -s "${_PIN_ASH_RAW}" ]; then
                        echo ">>> 0 GoldenGate ASH rows found; falling back to DB-wide AWR (DELETE & UPDATE ONLY)..."
                        cat << EOF_PIN_AWR > "${_PIN_AWR_SQL}"
WHENEVER OSERROR EXIT FAILURE
WHENEVER SQLERROR CONTINUE
SET ECHO OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 4000
SET TRIMSPOOL ON TAB OFF TERMOUT OFF COLSEP '|' NUMWIDTH 20 LONG 4000
SET DEFINE OFF SQLBLANKLINES ON
CONNECT ${LAG_CONN_STR}
SPOOL ${_PIN_AWR_RAW}
WITH awr_snaps AS (
    SELECT s.dbid, s.instance_number, s.snap_id
    FROM dba_hist_snapshot s
    WHERE s.end_interval_time   >= TO_TIMESTAMP('${_PIN_ST}', 'YYYY-MM-DD HH24:MI:SS')
      AND s.begin_interval_time <= TO_TIMESTAMP('${_PIN_EN}', 'YYYY-MM-DD HH24:MI:SS')
      AND s.dbid = (
          SELECT dbid FROM (
              SELECT dbid FROM dba_hist_snapshot
              WHERE end_interval_time   >= TO_TIMESTAMP('${_PIN_ST}', 'YYYY-MM-DD HH24:MI:SS')
                AND begin_interval_time <= TO_TIMESTAMP('${_PIN_EN}', 'YYYY-MM-DD HH24:MI:SS')
              ORDER BY snap_id DESC
          ) WHERE ROWNUM = 1
      )
),
dml_agg AS (
    SELECT
          st.dbid, st.sql_id
         ,CASE t.command_type WHEN 6 THEN 'UPDATE' WHEN 7 THEN 'DELETE' ELSE 'DML' END AS op_type
         ,ROUND(SUM(NVL(st.elapsed_time_delta, 0)) / 1000000, 2) AS elapsed_sec
         ,SUM(NVL(st.executions_delta, 0)) AS executions
         ,ROUND(CASE WHEN SUM(NVL(st.executions_delta, 0)) > 0 THEN (SUM(NVL(st.elapsed_time_delta, 0)) / 1000) / SUM(NVL(st.executions_delta, 0)) ELSE 0 END, 2) AS avg_ms_exec
         ,SUM(NVL(st.rows_processed_delta, 0)) AS rows_proc
         ,MAX(st.parsing_schema_name) AS parsing_schema
         ,REPLACE(REPLACE(REPLACE(SUBSTR(DBMS_LOB.SUBSTR(t.sql_text, 500, 1), 1, 360), CHR(10), ' '), CHR(13), ' '), '|', ' ') AS sql_snippet
    FROM dba_hist_sqlstat st
    JOIN awr_snaps sn ON sn.dbid = st.dbid AND sn.instance_number = st.instance_number AND sn.snap_id = st.snap_id
    JOIN dba_hist_sqltext t ON t.dbid = st.dbid AND t.sql_id = st.sql_id
    WHERE t.command_type IN (6, 7)
      AND UPPER(DBMS_LOB.SUBSTR(t.sql_text, 400, 1)) NOT LIKE '%HEARTBEAT%'
      AND UPPER(DBMS_LOB.SUBSTR(t.sql_text, 400, 1)) NOT LIKE '%GG_HB%'
      AND UPPER(DBMS_LOB.SUBSTR(t.sql_text, 400, 1)) NOT LIKE '%GG_LAG%'
      AND UPPER(DBMS_LOB.SUBSTR(t.sql_text, 400, 1)) NOT LIKE '%GG_CHKPT%'
      AND UPPER(DBMS_LOB.SUBSTR(t.sql_text, 400, 1)) NOT LIKE '%CHKPT%'
      AND NVL(st.parsing_schema_name, 'X') NOT IN ('SYS', 'SYSTEM', 'DBSNMP', 'AUDSYS', 'GSMADMIN_INTERNAL')
    GROUP BY st.dbid, st.sql_id, t.command_type,
             REPLACE(REPLACE(REPLACE(SUBSTR(DBMS_LOB.SUBSTR(t.sql_text, 500, 1), 1, 360), CHR(10), ' '), CHR(13), ' '), '|', ' ')
    HAVING SUM(NVL(st.elapsed_time_delta, 0)) > 0
),
ranked_dml AS (
    SELECT
          ROW_NUMBER() OVER (ORDER BY d.elapsed_sec DESC) AS rn
         ,d.sql_id, d.op_type
         ,COALESCE(
              (SELECT MAX(p.object_owner || '.' || p.object_name) FROM dba_hist_sql_plan p
                WHERE p.dbid = d.dbid AND p.sql_id = d.sql_id AND p.operation IN ('UPDATE','DELETE') AND p.object_name IS NOT NULL
                  AND UPPER(p.object_name) NOT LIKE '%HEARTBEAT%' AND UPPER(p.object_name) NOT LIKE '%CHKPT%' AND UPPER(NVL(p.object_owner,'X')) NOT LIKE '%GGADMIN%'),
              (SELECT MAX(p.object_owner || '.' || p.object_name) FROM dba_hist_sql_plan p
                WHERE p.dbid = d.dbid AND p.sql_id = d.sql_id AND p.object_type LIKE 'TABLE%' AND p.object_name IS NOT NULL),
              UPPER(REPLACE(REGEXP_SUBSTR(REGEXP_REPLACE(d.sql_snippet, '/\*.*?\*/', ' '),
                  '(UPDATE|DELETE[[:space:]]+FROM|DELETE)[[:space:]]+("?[A-Za-z0-9_$#]+"?(\.("?[A-Za-z0-9_$#]+"?))?)', 1, 1, 'i', 2), '"', '')),
              'N/A'
          ) AS table_involved
         ,d.elapsed_sec, d.executions, d.avg_ms_exec, d.rows_proc, d.parsing_schema, d.sql_snippet
    FROM dml_agg d
)
SELECT 'WIN|AWR_FALLBACK|' || sql_id || '|' || op_type || '|' || table_involved || '|' ||
       elapsed_sec || '|' || executions || '|' || avg_ms_exec || '|' ||
       rows_proc || '|' || parsing_schema || '|' || sql_snippet || '|-'
FROM ranked_dml
WHERE rn <= 25
ORDER BY rn;
SPOOL OFF
EXIT
EOF_PIN_AWR
                        chmod 600 "${_PIN_AWR_SQL}"
                        "${SQLPLUS_BIN}" -s /nolog @"${_PIN_AWR_SQL}" > /dev/null 2>&1
                        rm -f "${_PIN_AWR_SQL}"
                        awk 'NF > 0 && /\|/ && !/^(ORA-|SP2-)/' "${_PIN_AWR_RAW}" > "${_PIN_AWR_RAW}.clean"
                        mv "${_PIN_AWR_RAW}.clean" "${_PIN_AWR_RAW}"
                    fi

                    if [ -x "/usr/bin/perl" ]; then
                        /usr/bin/perl "${WORKDIR}/attribute_dml_replicats.pl"                             "WINDOW" "${PROD_REP_PRM_FILE}" "${_PIN_REP}"                             "${_PIN_ASH_RAW}" "${_PIN_AWR_RAW}" "${_PIN_OUT_PSV}" "10"
                    fi
                    rm -f "${_PIN_ASH_RAW}" "${_PIN_AWR_RAW}"

                    {
                        echo "=========================================================================="
                        echo " TIME-WINDOW REPLICAT, SQL_ID & TABLE PINPOINT (DELETE & UPDATE ONLY)"
                        echo "   Window (US/Eastern) : ${_PIN_ST}  to  ${_PIN_EN}"
                        echo "   Replicat Filter     : ${_PIN_REP}  |  Mapping File: ${PROD_REP_PRM_FILE}"
                        echo "=========================================================================="
                        if [ -s "${_PIN_OUT_PSV}" ]; then
                            awk -F'|' 'BEGIN {
                                printf "  %-4s %-22s %-13s %-6s %-28s %-18s %9s %8s %10s %8s
", "RANK", "RESPONSIBLE REPLICAT(S)", "SQL_ID", "OP", "TABLE INVOLVED", "SOURCE", "ELAP(s)", "EXECS", "ROWS_PROC", "ROWS/s"
                                printf "  %-4s %-22s %-13s %-6s %-28s %-18s %9s %8s %10s %8s
", "----", "----------------------", "-------------", "------", "----------------------------", "------------------", "---------", "--------", "----------", "--------"
                            }
                            NF >= 13 {
                                rps = (($6+0) > 0) ? (($9+0) / ($6+0)) : 0
                                printf "  %-4s %-22s %-13s %-6s %-28s %-12s %9.2f %8.0f %10.0f %8.1f
", $2, substr($13,1,22), $3, $4, substr($5,1,28), substr($12,1,18), $6+0, $7+0, $9+0, rps
                                if ($11 != "") printf "       SQL: %s
", substr($11, 1, 180)
                            }' "${_PIN_OUT_PSV}"
                        else
                            echo "  (No DELETE/UPDATE SQL found in Target ASH or AWR for this time window.)"
                        fi
                        echo "=========================================================================="
                    } > "${_PIN_OUT_TXT}"
                    cat "${_PIN_OUT_TXT}"
                    echo "  Saved report: ${_PIN_OUT_TXT}"
                    ;;
            esac
            echo ""
            ;;
        13)
            # ==================================================================
            # INVESTIGATE REPLICAT ABEND LOGS (REPORTS + ADMIN SERVER + GGSERR)
            # ==================================================================
            echo "=========================================================================="
            echo " INVESTIGATE REPLICAT ABEND LOGS [Deployment: ${DEPLOYMENT}]"
            echo "=========================================================================="

            run_ogg_cmd "${WORKDIR}/ab_rep_list.log" "info all"
            echo ">>> Available Replicats in Deployment [${DEPLOYMENT}]:"
            grep -E "^REPLICAT " "${WORKDIR}/ab_rep_list.log" | sed "s/^/    /"
            echo ""

            printf "Enter Replicat Name to investigate [e.g. REP01, REP02, RP_STAGE]: "
            read RAW_ABREP < /dev/tty
            AB_REP=`echo "${RAW_ABREP}" | tr -d '\015 \t ' | tr '[:lower:]' '[:upper:]'`
            if [ -z "${AB_REP}" ]; then
                echo "ERROR: Replicat name is required. Returning to menu."
                echo ""
                continue
            fi

            # 13a. Dynamically read GoldenGate Var Home from Service Manager Deployment Detail
            echo ">>> Querying Service Manager Deployment Detail for [${DEPLOYMENT}] paths..."
            resolve_deployment_paths
            if [ -n "${DEP_VAR_HOME}" ]; then
                echo "    [OK] GoldenGate Var Home (${DEP_PATH_SRC}) : ${DEP_VAR_HOME}"
                echo "         Report Dir : ${DEP_RPT_DIR}"
                echo "         Log Dir    : ${DEP_LOG_DIR}"
            else
                echo "    [INFO] Deployment Detail Var Home not returned; checking local paths / prompting."
            fi

            AB_RUN_TS=`date +"%Y%m%d_%H%M%S"`
            AB_INFO_RAW="${WORKDIR}/_ab_info_${AB_REP}_${AB_RUN_TS}.raw"
            AB_RPT_RAW="${WORKDIR}/_ab_rpt_${AB_REP}_${AB_RUN_TS}.raw"
            AB_REST_DIR="${WORKDIR}/ab_rest_${AB_REP}_${AB_RUN_TS}"
            AB_REM_DIR="${WORKDIR}/ab_remote_${AB_REP}_${AB_RUN_TS}"
            AB_OUT_LOG="${LAG_REPORT_DIR}/abend_investigation_${DEPLOYMENT}_${AB_REP}_${AB_RUN_TS}.log"
            mkdir -p "${AB_REST_DIR}"

            # 13b. Check if discovered paths exist locally on THIS host first
            AUTO_RPT_DIR=""
            AUTO_LOG_DIR=""
            AUTO_GGSERR=""
            AB_SRC_DESC="AdminClient + OGG REST"
            for _BASE in "${DEP_VAR_HOME}" "${OGG_DEPLOY_HOME}" "${OGG_VAR_HOME}" \
                         "/u01/app/ogg/deployments/${DEPLOYMENT}" \
                         "/u01/app/goldengate/deployments/${DEPLOYMENT}" \
                         "/u01/app/goldengate/deploy/${DEPLOYMENT}" \
                         "/u01/app/goldengate/${DEPLOYMENT}" \
                         "/u01/app/oracle/ogg/deployments/${DEPLOYMENT}"; do
                [ -z "${_BASE}" ] && continue
                if [ -z "${AUTO_RPT_DIR}" ]; then
                    [ -d "${_BASE}/lib/report" ] && AUTO_RPT_DIR="${_BASE}/lib/report"
                    [ -d "${_BASE}/var/lib/report" ] && AUTO_RPT_DIR="${_BASE}/var/lib/report"
                    [ -d "${_BASE}/dirrpt" ] && AUTO_RPT_DIR="${_BASE}/dirrpt"
                fi
                if [ -z "${AUTO_LOG_DIR}" ]; then
                    [ -d "${_BASE}/log" ] && AUTO_LOG_DIR="${_BASE}/log"
                    [ -d "${_BASE}/var/log" ] && AUTO_LOG_DIR="${_BASE}/var/log"
                fi
                if [ -z "${AUTO_GGSERR}" ]; then
                    [ -f "${_BASE}/log/ggserr.log" ] && AUTO_GGSERR="${_BASE}/log/ggserr.log"
                    [ -f "${_BASE}/var/log/ggserr.log" ] && AUTO_GGSERR="${_BASE}/var/log/ggserr.log"
                    [ -f "${_BASE}/ggserr.log" ] && AUTO_GGSERR="${_BASE}/ggserr.log"
                fi
            done

            if [ -n "${AUTO_RPT_DIR}" ] || [ -n "${AUTO_LOG_DIR}" ]; then
                echo ""
                echo "Local Deployment Paths Found (Press Enter to keep or override):"
                printf "  Rolled Report Dir (var/lib/report) [Default: %s]: " "${AUTO_RPT_DIR:-NONE}"
                read RAW_RDIR < /dev/tty
                IN_RDIR=`echo "${RAW_RDIR}" | tr -d '\015 \t '`
                [ -n "${IN_RDIR}" ] && AUTO_RPT_DIR="${IN_RDIR}"

                printf "  Admin Server Log Dir (var/log)     [Default: %s]: " "${AUTO_LOG_DIR:-NONE}"
                read RAW_LDIR < /dev/tty
                IN_LDIR=`echo "${RAW_LDIR}" | tr -d '\015 \t '`
                [ -n "${IN_LDIR}" ] && AUTO_LOG_DIR="${IN_LDIR}"

                if [ -z "${AUTO_GGSERR}" ] && [ -n "${AUTO_LOG_DIR}" ] && [ -f "${AUTO_LOG_DIR}/ggserr.log" ]; then
                    AUTO_GGSERR="${AUTO_LOG_DIR}/ggserr.log"
                fi
                printf "  ggserr.log Full Path               [Default: %s]: " "${AUTO_GGSERR:-NONE}"
                read RAW_GERR < /dev/tty
                IN_GERR=`echo "${RAW_GERR}" | tr -d '\015 \t '`
                [ -n "${IN_GERR}" ] && AUTO_GGSERR="${IN_GERR}"
                AB_SRC_DESC="Local (${AUTO_RPT_DIR} & ${AUTO_LOG_DIR}) + AdminClient + REST"
            else
                # Logs are on remote OGG server (e.g. ogg-host.example.com as ogguser) -> fetch via SSH!
                fetch_remote_ogg_logs "${AB_REP}" "${AB_REM_DIR}" "ALWAYS"
                if [ "${REMOTE_FETCH_RC}" -eq 0 ]; then
                    AUTO_RPT_DIR="${REMOTE_RPT_STAGE}"
                    AUTO_LOG_DIR="${REMOTE_LOG_STAGE}"
                    [ -f "${REMOTE_LOG_STAGE}/ggserr.log" ] && AUTO_GGSERR="${REMOTE_LOG_STAGE}/ggserr.log"
                    AB_SRC_DESC="Remote SSH ${REMOTE_SOURCE_DESC} + AdminClient + REST"
                fi
            fi

            echo ""
            echo ">>> Pulling active status, report & OGG REST rolled reports/messages for ${AB_REP}..."
            run_ogg_cmd "${AB_INFO_RAW}" "info replicat ${AB_REP} detail"
            run_ogg_cmd "${AB_RPT_RAW}"  "view report ${AB_REP}"
            if [ -x "/usr/bin/perl" ]; then
                _AB_REST_OUT=`/usr/bin/perl "${WORKDIR}/ogg_fetch_logs.pl" \
                    "${OGG_URL}" "${DEPLOYMENT}" "${OGG_USER}" "${OGG_PASS}" "${AB_REP}" "${AB_REST_DIR}" 2>/dev/null`
                _AB_RRPTS=`echo "${_AB_REST_OUT}" | awk -F'|' '{print $2+0}'`
                _AB_RMSGS=`echo "${_AB_REST_OUT}" | awk -F'|' '{print $3+0}'`
                echo "    [OK] OGG REST API: Rolled Reports=${_AB_RRPTS} | Deployment /messages=${_AB_RMSGS}"
            fi

            echo ">>> Analyzing Replicat Report(s), Admin Server Logs & ggserr.log..."
            echo ""
            if [ -x "/usr/bin/perl" ]; then
                /usr/bin/perl "${WORKDIR}/investigate_abend_logs.pl" \
                    "${AB_REP}" \
                    "${DEPLOYMENT}" \
                    "${AB_INFO_RAW}" \
                    "${AB_RPT_RAW}" \
                    "${AUTO_RPT_DIR}" \
                    "${AUTO_LOG_DIR}" \
                    "${AUTO_GGSERR}" \
                    "${AB_OUT_LOG}" \
                    "${AB_REST_DIR}" \
                    "${AB_SRC_DESC}"
            else
                echo "WARNING: /usr/bin/perl not found. Showing grep matches from active report:"
                grep -E -i "ERROR|ABEND|ORA-|OGG-" "${AB_RPT_RAW}" | grep -v -i "HEARTBEAT" | tail -n 50 | tee "${AB_OUT_LOG}"
            fi

            echo ""
            printf "Do you want to export all important log extracts to a logfile? [y/n]: "
            read RAW_ABEXP < /dev/tty
            CONFIRM_ABEXP=`echo "${RAW_ABEXP}" | tr -d '\015 \t '`
            case "${CONFIRM_ABEXP}" in
                [yY])
                    printf "Enter output log file path [Press Enter for: %s]: " "${AB_OUT_LOG}"
                    read RAW_ABPATH < /dev/tty
                    OUT_AB_FILE=`echo "${RAW_ABPATH}" | tr -d '\015 \t '`
                    if [ -n "${OUT_AB_FILE}" ] && [ "${OUT_AB_FILE}" != "${AB_OUT_LOG}" ]; then
                        cp "${AB_OUT_LOG}" "${OUT_AB_FILE}"
                        _SAVED_AB="${OUT_AB_FILE}"
                    else
                        _SAVED_AB="${AB_OUT_LOG}"
                    fi
                    echo ">>> STATUS: SUCCESS"
                    echo "    Consolidated ABEND Investigation Logfile : ${_SAVED_AB}"
                    ;;
                *)
                    echo "Skipped custom export (session copy retained at: ${AB_OUT_LOG})."
                    ;;
            esac
            echo ""
            ;;
        14)
            # ==================================================================
            # GENERATE TABLE STATISTICS (DBMS_STATS - HEARTBEAT TABLES EXCLUDED)
            # ==================================================================
            echo "=========================================================================="
            echo " GENERATE TABLE STATISTICS (DBMS_STATS.GATHER_TABLE_STATS)"
            echo "=========================================================================="

            init_target_db_conn "Target PDB for DBMS_STATS.GATHER_TABLE_STATS"
            if [ $? -ne 0 ]; then
                echo ""
                continue
            fi

            # Show any recently discovered lag-causing or stale non-heartbeat tables from Options 11/12
            if [ -s "${WORKDIR}/recent_tables.txt" ]; then
                awk '!seen[$0]++ && !/HEARTBEAT|GG_CHKPT|CHKPT|GG_HB|GGADMIN/' "${WORKDIR}/recent_tables.txt" > "${WORKDIR}/recent_tables.clean"
                mv "${WORKDIR}/recent_tables.clean" "${WORKDIR}/recent_tables.txt"
            fi

            echo ""
            if [ -s "${WORKDIR}/recent_tables.txt" ]; then
                echo ">>> Recently Discovered Lag / Stale Tables in This Session (Heartbeat Tables Excluded):"
                _TIDX=1
                while read _RTBL; do
                    echo "    ${_TIDX}] ${_RTBL}"
                    _TIDX=`expr ${_TIDX} + 1`
                done < "${WORKDIR}/recent_tables.txt"
                echo ""
                printf "Enter table number(s) [e.g. 1 or 1,2], or type OWNER.TABLE_NAME(s) [e.g. APP_OWNER.APP_TXN_STG]: "
            else
                printf "Enter OWNER.TABLE_NAME(s) (comma-separated) [e.g. APP_OWNER.APP_TXN_STG]: "
            fi
            read RAW_STBLS < /dev/tty
            IN_STBLS=`echo "${RAW_STBLS}" | tr -d '\015 \t '`
            if [ -z "${IN_STBLS}" ]; then
                echo "No table specified. Returning to menu."
                echo ""
                continue
            fi

            # Resolve numbers or explicit table names into target list, blocking any heartbeat/checkpoint tables
            echo "${IN_STBLS}" | tr ',' '\n' > "${WORKDIR}/_stbl_in.tmp"
            cat /dev/null > "${WORKDIR}/_stbl_targets.tmp"
            while read _TOK; do
                [ -z "${_TOK}" ] && continue
                echo "${_TOK}" | grep -E '^[0-9]+$' > /dev/null
                if [ $? -eq 0 ] && [ -s "${WORKDIR}/recent_tables.txt" ]; then
                    _RES=`awk -v n="${_TOK}" 'NR==n {print $1}' "${WORKDIR}/recent_tables.txt"`
                else
                    _RES=`echo "${_TOK}" | tr '[:lower:]' '[:upper:]'`
                fi
                [ -z "${_RES}" ] && continue

                # Strictly exclude any heartbeat or checkpoint tables!
                echo "${_RES}" | grep -E 'HEARTBEAT|GG_CHKPT|CHKPT|GG_HB|GGADMIN' > /dev/null
                if [ $? -eq 0 ]; then
                    echo "  [SKIPPED] ${_RES} is a GoldenGate heartbeat/internal table and is excluded."
                    continue
                fi

                case "${_RES}" in
                    *.*)
                        echo "${_RES}" >> "${WORKDIR}/_stbl_targets.tmp"
                        ;;
                    *)
                        printf "  No schema prefix for [%s]. Enter Table Owner [Default: APP_OWNER]: " "${_RES}"
                        read RAW_OWN < /dev/tty
                        _OWN=`echo "${RAW_OWN}" | tr -d '\015 \t ' | tr '[:lower:]' '[:upper:]'`
                        [ -z "${_OWN}" ] && _OWN="APP_OWNER"
                        echo "${_OWN}.${_RES}" >> "${WORKDIR}/_stbl_targets.tmp"
                        ;;
                esac
            done < "${WORKDIR}/_stbl_in.tmp"

            awk '!seen[$0]++' "${WORKDIR}/_stbl_targets.tmp" > "${WORKDIR}/_stbl_targets.uniq"
            mv "${WORKDIR}/_stbl_targets.uniq" "${WORKDIR}/_stbl_targets.tmp"

            if [ ! -s "${WORKDIR}/_stbl_targets.tmp" ]; then
                echo "WARNING: No valid non-heartbeat tables selected. Returning to menu."
                echo ""
                continue
            fi

            echo ""
            printf "Enter Parallel DEGREE [Default: 4]: "
            read RAW_DEG < /dev/tty
            ST_DEG=`echo "${RAW_DEG}" | tr -d '\015 \t '`
            [ -z "${ST_DEG}" ] && ST_DEG="4"

            printf "Gather Index Stats (CASCADE)? [TRUE/FALSE, Default: TRUE]: "
            read RAW_CASC < /dev/tty
            ST_CASC=`echo "${RAW_CASC}" | tr -d '\015 \t ' | tr '[:lower:]' '[:upper:]'`
            [ -z "${ST_CASC}" ] && ST_CASC="TRUE"

            printf "Invalidate Dependent Cursors Immediately (NO_INVALIDATE=FALSE)? [y/n, Default: n (AUTO_INVALIDATE)]: "
            read RAW_INV < /dev/tty
            ST_INV_IN=`echo "${RAW_INV}" | tr -d '\015 \t '`
            case "${ST_INV_IN}" in
                [yY]) ST_NOINV="FALSE" ;;
                *)    ST_NOINV="DBMS_STATS.AUTO_INVALIDATE" ;;
            esac

            ST_RUN_TS=`date +"%Y%m%d_%H%M%S"`
            ST_CHK_SQL="${WORKDIR}/_stats_chk_${ST_RUN_TS}.sql"
            ST_RUN_SQL="${WORKDIR}/_stats_run_${ST_RUN_TS}.sql"
            ST_LOG="${LAG_REPORT_DIR}/gather_stats_${ST_RUN_TS}.log"

            # Show current stats BEFORE gathering
            cat << EOF_ST_HDR > "${ST_CHK_SQL}"
WHENEVER OSERROR EXIT FAILURE
WHENEVER SQLERROR EXIT SQL.SQLCODE
SET ECHO OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 4000
SET TRIMSPOOL ON TAB OFF TERMOUT ON COLSEP '|'
SET DEFINE OFF
CONNECT ${LAG_CONN_STR}
EOF_ST_HDR

            echo ""
            echo ">>> PREVIEW: Planned DBMS_STATS.GATHER_TABLE_STATS Execution:"
            while read _OT; do
                _O=`echo "${_OT}" | awk -F'.' '{print $1}'`
                _T=`echo "${_OT}" | awk -F'.' '{print $2}'`
                echo "    EXEC DBMS_STATS.GATHER_TABLE_STATS(ownname=>'${_O}', tabname=>'${_T}', estimate_percent=>DBMS_STATS.AUTO_SAMPLE_SIZE, method_opt=>'FOR ALL COLUMNS SIZE AUTO', degree=>${ST_DEG}, cascade=>${ST_CASC}, no_invalidate=>${ST_NOINV});"
                cat << EOF_ST_Q >> "${ST_CHK_SQL}"
SELECT t.owner || '.' || t.table_name || '|' || NVL(t.num_rows, 0) || '|' ||
       NVL(TO_CHAR(t.last_analyzed, 'DD-MON-YYYY HH24:MI:SS'), 'NEVER') || '|' ||
       NVL(s.stale_stats, 'UNKNOWN') || '|' || NVL(t.blocks, 0)
FROM dba_tables t
LEFT JOIN dba_tab_statistics s
  ON s.owner = t.owner AND s.table_name = t.table_name AND s.partition_name IS NULL
WHERE t.owner = '${_O}' AND t.table_name = '${_T}';
EOF_ST_Q
            done < "${WORKDIR}/_stbl_targets.tmp"
            echo "EXIT" >> "${ST_CHK_SQL}"
            chmod 600 "${ST_CHK_SQL}"

            echo ""
            echo ">>> CURRENT STATISTICS (BEFORE):"
            "${SQLPLUS_BIN}" -s /nolog @"${ST_CHK_SQL}" 2>&1 | awk -F'|' '
                BEGIN { printf "    %-34s %12s %-22s %-8s %10s\n", "OWNER.TABLE", "NUM_ROWS", "LAST_ANALYZED", "STALE", "BLOCKS"
                        printf "    %-34s %12s %-22s %-8s %10s\n", "----------------------------------", "------------", "----------------------", "--------", "----------" }
                NF >= 5 { printf "    %-34s %12s %-22s %-8s %10s\n", substr($1,1,34), $2, $3, $4, $5 }
                /ORA-|SP2-/ { print "    " $0 }'
            echo ""

            printf "Proceed to gather statistics on the table(s) above? [y/n]: "
            read RAW_GOK < /dev/tty
            CONFIRM_GOK=`echo "${RAW_GOK}" | tr -d '\015 \t '`
            case "${CONFIRM_GOK}" in
                [yY])
                    cat << EOF_RUN_HDR > "${ST_RUN_SQL}"
WHENEVER OSERROR EXIT FAILURE
WHENEVER SQLERROR EXIT SQL.SQLCODE
SET SERVEROUTPUT ON SIZE UNLIMITED
SET TIMING ON ECHO OFF FEEDBACK ON VERIFY OFF LINESIZE 200
SET DEFINE OFF
CONNECT ${LAG_CONN_STR}
SPOOL ${ST_LOG}
EOF_RUN_HDR
                    while read _OT; do
                        _O=`echo "${_OT}" | awk -F'.' '{print $1}'`
                        _T=`echo "${_OT}" | awk -F'.' '{print $2}'`
                        cat << EOF_RUN_BLK >> "${ST_RUN_SQL}"
PROMPT >>> Gathering stats on ${_O}.${_T} ...
BEGIN
    DBMS_STATS.GATHER_TABLE_STATS(
        ownname          => '${_O}',
        tabname          => '${_T}',
        estimate_percent => DBMS_STATS.AUTO_SAMPLE_SIZE,
        method_opt       => 'FOR ALL COLUMNS SIZE AUTO',
        degree           => ${ST_DEG},
        cascade          => ${ST_CASC},
        no_invalidate    => ${ST_NOINV}
    );
END;
/
EOF_RUN_BLK
                    done < "${WORKDIR}/_stbl_targets.tmp"
                    echo "SPOOL OFF" >> "${ST_RUN_SQL}"
                    echo "EXIT" >> "${ST_RUN_SQL}"
                    chmod 600 "${ST_RUN_SQL}"

                    echo ">>> Executing DBMS_STATS.GATHER_TABLE_STATS..."
                    "${SQLPLUS_BIN}" -s /nolog @"${ST_RUN_SQL}"
                    ST_RC=$?
                    rm -f "${ST_RUN_SQL}"

                    if [ ${ST_RC} -eq 0 ]; then
                        echo ""
                        echo ">>> UPDATED STATISTICS (AFTER):"
                        "${SQLPLUS_BIN}" -s /nolog @"${ST_CHK_SQL}" 2>&1 | awk -F'|' '
                            BEGIN { printf "    %-34s %12s %-22s %-8s %10s\n", "OWNER.TABLE", "NUM_ROWS", "LAST_ANALYZED", "STALE", "BLOCKS"
                                    printf "    %-34s %12s %-22s %-8s %10s\n", "----------------------------------", "------------", "----------------------", "--------", "----------" }
                            NF >= 5 { printf "    %-34s %12s %-22s %-8s %10s\n", substr($1,1,34), $2, $3, $4, $5 }'
                        echo "    Log File : ${ST_LOG}"
                    else
                        echo ">>> ERROR: DBMS_STATS failed (see ${ST_LOG})."
                    fi
                    ;;
                *)
                    echo "Aborted stats generation."
                    ;;
            esac
            rm -f "${ST_CHK_SQL}"
            echo ""
            ;;
        15)
            # ==================================================================
            # SWITCH DEPLOYMENT
            # ==================================================================
            if [ -s "${WORKDIR}/dep_list.txt" ]; then
                echo ">>> Available Deployments:"
                IDX=1
                while read DEP_NAME; do
                    echo "  ${IDX}] ${DEP_NAME}"
                    IDX=`expr $IDX + 1`
                done < "${WORKDIR}/dep_list.txt"
                echo ""
                MAX_SEL=`expr $IDX - 1`
                printf "Select Deployment [1-%s]: " "${MAX_SEL}"
                read DEP_SEL < /dev/tty
                DEP_SEL=`echo "${DEP_SEL}" | tr -d '\015 \t '`
                SELECTED_DEP=`awk -v sel="${DEP_SEL}" 'NR==sel {print $1}' "${WORKDIR}/dep_list.txt"`
                if [ -n "${SELECTED_DEP}" ]; then
                    DEPLOYMENT="${SELECTED_DEP}"
                    DEP_RESOLVED_NAME=""
                    DEP_VAR_HOME=""
                    echo "Switched active deployment to: ${DEPLOYMENT}"
                else
                    echo "Invalid selection. Keeping deployment: ${DEPLOYMENT}"
                fi
            else
                printf "Enter Deployment Name Manually: "
                read RAW_DEP < /dev/tty
                TMP_DEP=`echo "${RAW_DEP}" | tr -d '\015 \t '`
                if [ -n "${TMP_DEP}" ]; then DEPLOYMENT="${TMP_DEP}"; DEP_RESOLVED_NAME=""; DEP_VAR_HOME=""; fi
            fi
            echo ""
            ;;
        16)
            echo "Exiting OGG Pipeline Manager..."
            exit 0
            ;;
        *)
            echo "Invalid option. Please select a number between 1 and 16."
            ;;
    esac
done