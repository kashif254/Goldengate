#!/usr/bin/ksh
# =========================================================================
# Script:      ChkGGHeartbeat.sh
# Purpose:     Monitor Oracle GoldenGate heartbeat freshness and lag via SQL
# Portability: KornShell (ksh) - generalized for community use
# =========================================================================

PURPOSE="ChkGGHeartbeat"
THISFILE="${PURPOSE}.sh"

# Allow overriding base paths and profile via environment before invoking
SCRIPT_ROOT="${GG_MON_BASE:-${HOME}/dba_scripts}"
PROFILE_FILE="${GG_PROFILE:-${HOME}/.profile}"

if [[ -r "${PROFILE_FILE}" && "${GG_SKIP_PROFILE:-0}" != "1" ]]; then
    . "${PROFILE_FILE}"
fi

COMMONDIR="${GG_COMMON_DIR:-${SCRIPT_ROOT}/Common}"
SCRIPTDIR="${GG_SCRIPT_DIR:-${SCRIPT_ROOT}/Monitor}"
LOGDIR="${GG_LOG_DIR:-${SCRIPTDIR}/log}"
SQLDIR="${GG_SQL_DIR:-${SCRIPT_ROOT}/sql}"
EMAIL_LIST_DIR="${GG_EMAIL_DIR:-${COMMONDIR}/EmailList}"

GG_SCHEMA="${GG_HEARTBEAT_SCHEMA:-C##GGADMIN}"
HEARTBEAT_TABLE="${GG_HEARTBEAT_TABLE:-HEARTBEAT}"
LOOKBACK_DAYS="${GG_LOOKBACK_DAYS:-7}"
EXCLUDE_REPLICAT_PATTERNS="${GG_EXCLUDE_PATTERNS:-TEST}"
EXCLUDE_ROUTING_PATHS="${GG_EXCLUDE_PATHS:-}"

PROP_FILE="${GG_CONF_FILE:-${SCRIPTDIR}/GGHeartbeat.conf}"
DBAEMAIL="${GG_DBA_EMAIL_LIST:-email.list.DBA}"
SEND_OK_EMAIL="${GG_SEND_OK_EMAIL:-1}"
SUBJECT_PREFIX="${GG_SUBJECT_PREFIX:-GoldenGate Lag Report}"

USAGESTRING="
Help:
*********************************************************************************
 ${THISFILE}

 Checks Oracle GoldenGate heartbeat freshness and lag against
 ${GG_SCHEMA}.${HEARTBEAT_TABLE}.

 Usage:
 ${THISFILE} [DB] [AlertThreshold] [HistoryThreshold] [EmailList]

   [DB]               Target TNS alias / DB name (REQUIRED)
   [AlertThreshold]   Lag threshold in seconds (default: 600)
   [HistoryThreshold] Freshness lookback in seconds (default: 1800)
   [EmailList]        Filename under ${EMAIL_LIST_DIR}
                      (default: email.list.${PURPOSE})

 Optional Environment Overrides:
   GG_HEARTBEAT_SCHEMA   Default: C##GGADMIN (use GGADMIN for non-CDB)
   GG_HEARTBEAT_TABLE    Default: HEARTBEAT
   GG_CONF_FILE          Default: ${SCRIPTDIR}/GGHeartbeat.conf
   GG_EXCLUDE_PATTERNS   Comma-separated LIKE substrings (default: TEST)
   GG_EXCLUDE_PATHS      Comma-separated routing paths to exclude
   GG_SEND_OK_EMAIL      1 = send OK summary, 0 = alert only (default: 1)
   GG_SUBJECT_PREFIX     Email subject prefix
   GG_CONNECT_MODE       'wallet' (default if USERID unset) or 'creds'

 Examples:
 ${THISFILE} HELP
 ${THISFILE} PRODDB01
 ${THISFILE} PRODDB01 600 3600
 ${THISFILE} PRODDB01 120 3600 team_oncall.list
*********************************************************************************
"

typeset -u DB="${1}"
ALERTTHRESHOLD="${2:-600}"
HISTORYTHRESHOLD="${3:-1800}"
EMAILLISTFILE="${4:-email.list.${PURPOSE}}"

if [[ "${DB}" = "HELP" ]]; then
    print -u2 -- "${USAGESTRING}"
    exit 0
elif [[ -z "${DB}" ]]; then
    print -u2 -- "${USAGESTRING}"
    print -u2 -- "\nAbend ---> DB not specified.\n"
    exit 1
fi

mkdir -p "${LOGDIR}" "${SQLDIR}"

TIME=$(date "+%Y%m%d%H%M%S")
DATE=$(date "+%Y-%m-%d %H:%M")
PERSISTLOGFILE="${LOGDIR}/${THISFILE}.Persistent.log"

# =========================================================================
# Connection / Environment Setup
# =========================================================================
if [[ -x "${COMMONDIR}/TestConnectDB.sh" ]]; then
    "${COMMONDIR}/TestConnectDB.sh" "${DB}"
    if [[ $? -ne 0 ]]; then
        print -- "$(date) - ${THISFILE} - Connect ${DB} failed: exit 1" | tee -a "${PERSISTLOGFILE}"
        exit 1
    fi
fi

if [[ -r "${COMMONDIR}/.SetEnv" ]]; then
    . "${COMMONDIR}/.SetEnv" "${DB}"
fi

# Prefer wallet/external auth unless USERID and PARM are explicitly provided
if [[ -n "${USERID}" && -n "${PARM}" ]]; then
    SQLPLUS_CONN="${USERID}/${PARM}@${DB}"
else
    SQLPLUS_CONN="/@${DB}"
fi

SEND_MAIL_CMD="${GG_MAIL_CMD:-${COMMONDIR}/SendEmail.sh}"

send_mail() {
    local rcpt="$1" subj="$2" body="$3" attach="$4"
    if [[ -x "${SEND_MAIL_CMD}" ]]; then
        if [[ -n "${attach}" ]]; then
            "${SEND_MAIL_CMD}" "${rcpt}" "${subj}" "${body}" "${attach}"
        else
            "${SEND_MAIL_CMD}" "${rcpt}" "${subj}" "${body}"
        fi
    else
        print -u2 -- "WARN: Mail helper not executable (${SEND_MAIL_CMD}); subject='${subj}'"
    fi
}

# =========================================================================
# Working Files & SQL Boilerplate
# =========================================================================
ALERTSQLFILE="${SQLDIR}/${THISFILE}.${DB}.${TIME}.alert.sql"
ALERTSQLOUTFILE="${LOGDIR}/${THISFILE}.${DB}.${TIME}.alert.log"
HISTORYSQLFILE="${SQLDIR}/${THISFILE}.${DB}.${TIME}.history.sql"
HISTORYSQLOUTFILE="${LOGDIR}/${THISFILE}.${DB}.${TIME}.history.log"
EMAILBODYFILE="${LOGDIR}/${THISFILE}.${DB}.${TIME}.email.log"

cleanup() {
    rm -f "${ALERTSQLFILE}" "${ALERTSQLOUTFILE}" "${HISTORYSQLFILE}" "${HISTORYSQLOUTFILE}"
}
trap cleanup EXIT

SQLHEADER="
set echo off
set heading off
set lines 200
set long 32767
set longc 200
set pages 0
set verify off
set wrap on
set feedback off
whenever sqlerror exit failure rollback
"

SQLFOOTER="
exit;
"

ALERTTEXT="Attention DBAs,\n\nThe following anomalies were found in ${GG_SCHEMA}.${HEARTBEAT_TABLE} for ${DB}.\n"
EMAILSUBJ="${SUBJECT_PREFIX} - ${DB}"

# =========================================================================
# 1. History / Liveness Check
# =========================================================================
cat > "${HISTORYSQLFILE}" <<EOF
${SQLHEADER}
SELECT COUNT(*)
FROM   ${GG_SCHEMA}.${HEARTBEAT_TABLE}
WHERE  incoming_heartbeat_ts > SYS_EXTRACT_UTC(SYSTIMESTAMP) - INTERVAL '${HISTORYTHRESHOLD}' SECOND;
${SQLFOOTER}
EOF

sqlplus -s "${SQLPLUS_CONN}" @"${HISTORYSQLFILE}" > "${HISTORYSQLOUTFILE}" 2>&1
SQL_RC=$?

if [[ ${SQL_RC} -ne 0 ]] || grep -q "ORA-" "${HISTORYSQLOUTFILE}"; then
    ERR_SUBJ="${DB} - ${THISFILE}: History SQL error"
    {
        print -- "DBA, please investigate."
        print -- ""
        print -- "${THISFILE} returned SQL error (rc=${SQL_RC}):"
        cat "${HISTORYSQLFILE}"
        print -- ""
        cat "${HISTORYSQLOUTFILE}"
    } > "${EMAILBODYFILE}"
    print -- "$(date) - ${DB} - History SQL error: exit 1" >> "${PERSISTLOGFILE}"
    send_mail "${DBAEMAIL}" "${ERR_SUBJ}" "${EMAILBODYFILE}" "${EMAILBODYFILE}"
    exit 1
fi

ROW_COUNT=$(tr -d '[:space:]' < "${HISTORYSQLOUTFILE}")
print -- "${ALERTTEXT}" > "${EMAILBODYFILE}"

if [[ "${ROW_COUNT:-0}" -eq 0 ]]; then
    print -- "\nNo heartbeat rows found within the last ${HISTORYTHRESHOLD} seconds.\n" >> "${EMAILBODYFILE}"
    send_mail "${EMAILLISTFILE}" "${EMAILSUBJ}" "${EMAILBODYFILE}" "${EMAILBODYFILE}"
    send_mail "${DBAEMAIL}" "${EMAILSUBJ}" "${EMAILBODYFILE}" "${EMAILBODYFILE}"
    exit 0
fi

# =========================================================================
# 2. Build Exclusions (Config File + Env Patterns)
# =========================================================================
NOT_LIKE_CLAUSE=""

if [[ -r "${PROP_FILE}" ]]; then
    while IFS='=' read -r key value; do
        key="${key#"${key%%[![:space:]]*}"}"
        key="${key%"${key##*[![:space:]]}"}"
        [[ -z "${key}" || "${key}" = \#* ]] && continue
        # Escape single quotes for SQL literal safety
        safe_key=$(print -- "${key}" | sed "s/'/''/g")
        NOT_LIKE_CLAUSE="${NOT_LIKE_CLAUSE} AND UPPER(incoming_replicat) NOT LIKE UPPER('%${safe_key}%')"
    done < "${PROP_FILE}"
fi

IFS=',' read -r -A PAT_ARR <<< "${EXCLUDE_REPLICAT_PATTERNS}"
for pat in "${PAT_ARR[@]}"; do
    pat="${pat#"${pat%%[![:space:]]*}"}"
    pat="${pat%"${pat##*[![:space:]]}"}"
    [[ -z "${pat}" ]] && continue
    safe_pat=$(print -- "${pat}" | sed "s/'/''/g")
    NOT_LIKE_CLAUSE="${NOT_LIKE_CLAUSE} AND UPPER(incoming_replicat) NOT LIKE UPPER('%${safe_pat}%')"
done

PATH_CLAUSE=""
IFS=',' read -r -A PATH_ARR <<< "${EXCLUDE_ROUTING_PATHS}"
for rpath in "${PATH_ARR[@]}"; do
    rpath="${rpath#"${rpath%%[![:space:]]*}"}"
    rpath="${rpath%"${rpath##*[![:space:]]}"}"
    [[ -z "${rpath}" ]] && continue
    safe_path=$(print -- "${rpath}" | sed "s/'/''/g")
    PATH_CLAUSE="${PATH_CLAUSE} AND incoming_routing_path <> '${safe_path}'"
done

# =========================================================================
# 3. Lag Anomaly Query
# =========================================================================
cat > "${ALERTSQLFILE}" <<EOF
${SQLHEADER}
SELECT
   'Incoming Heartbeat Timestamp ............: ' || TO_CHAR(incoming_heartbeat_ts, 'YYYY-MM-DD HH24:MI:SSxFF') || CHR(10) ||
   'Incoming Extract ........................: ' || incoming_extract || CHR(10) ||
   'Incoming Routing Path ...................: ' || incoming_routing_path || CHR(10) ||
   'Incoming Replicat .......................: ' || incoming_replicat || CHR(10) ||
   'Extract Lag (sec) .......................: ' || (EXTRACT(DAY FROM (incoming_extract_ts - incoming_heartbeat_ts)) * 86400 + EXTRACT(HOUR FROM (incoming_extract_ts - incoming_heartbeat_ts)) * 3600 + EXTRACT(MINUTE FROM (incoming_extract_ts - incoming_heartbeat_ts)) * 60 + EXTRACT(SECOND FROM (incoming_extract_ts - incoming_heartbeat_ts))) || CHR(10) ||
   'Routing / Pump Lag (sec) ................: ' || (EXTRACT(DAY FROM (incoming_routing_ts - incoming_extract_ts)) * 86400 + EXTRACT(HOUR FROM (incoming_routing_ts - incoming_extract_ts)) * 3600 + EXTRACT(MINUTE FROM (incoming_routing_ts - incoming_extract_ts)) * 60 + EXTRACT(SECOND FROM (incoming_routing_ts - incoming_extract_ts))) || CHR(10) ||
   'Replicat Read Lag (sec) .................: ' || (EXTRACT(DAY FROM (incoming_replicat_ts - incoming_routing_ts)) * 86400 + EXTRACT(HOUR FROM (incoming_replicat_ts - incoming_routing_ts)) * 3600 + EXTRACT(MINUTE FROM (incoming_replicat_ts - incoming_routing_ts)) * 60 + EXTRACT(SECOND FROM (incoming_replicat_ts - incoming_routing_ts))) || CHR(10) ||
   'Replicat Apply Lag (sec) ................: ' || (EXTRACT(DAY FROM (heartbeat_received_ts - incoming_replicat_ts)) * 86400 + EXTRACT(HOUR FROM (heartbeat_received_ts - incoming_replicat_ts)) * 3600 + EXTRACT(MINUTE FROM (heartbeat_received_ts - incoming_replicat_ts)) * 60 + EXTRACT(SECOND FROM (heartbeat_received_ts - incoming_replicat_ts))) || CHR(10) ||
   'Total Lag (sec) .........................: ' || (EXTRACT(DAY FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 86400 + EXTRACT(HOUR FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 3600 + EXTRACT(MINUTE FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 60 + EXTRACT(SECOND FROM (heartbeat_received_ts - incoming_heartbeat_ts))) || CHR(10) ||
   'System Lag (sec) ........................: ' || (EXTRACT(DAY FROM (heartbeat_timestamp - incoming_heartbeat_ts)) * 86400 + EXTRACT(HOUR FROM (heartbeat_timestamp - incoming_heartbeat_ts)) * 3600 + EXTRACT(MINUTE FROM (heartbeat_timestamp - incoming_heartbeat_ts)) * 60 + EXTRACT(SECOND FROM (heartbeat_timestamp - incoming_heartbeat_ts))) || CHR(10) ||
   '==========================================================================================' || CHR(10) || CHR(10)
FROM   ${GG_SCHEMA}.${HEARTBEAT_TABLE}
WHERE  (
         (EXTRACT(DAY FROM (heartbeat_timestamp - incoming_heartbeat_ts)) * 86400 +
          EXTRACT(HOUR FROM (heartbeat_timestamp - incoming_heartbeat_ts)) * 3600 +
          EXTRACT(MINUTE FROM (heartbeat_timestamp - incoming_heartbeat_ts)) * 60 +
          EXTRACT(SECOND FROM (heartbeat_timestamp - incoming_heartbeat_ts))) > ${ALERTTHRESHOLD}
         OR
         (EXTRACT(DAY FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 86400 +
          EXTRACT(HOUR FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 3600 +
          EXTRACT(MINUTE FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 60 +
          EXTRACT(SECOND FROM (heartbeat_received_ts - incoming_heartbeat_ts))) > ${ALERTTHRESHOLD}
       )
  AND  incoming_heartbeat_ts > SYS_EXTRACT_UTC(SYSTIMESTAMP) - INTERVAL '${LOOKBACK_DAYS}' DAY
  ${NOT_LIKE_CLAUSE}
  ${PATH_CLAUSE};
${SQLFOOTER}
EOF

sqlplus -s "${SQLPLUS_CONN}" @"${ALERTSQLFILE}" > "${ALERTSQLOUTFILE}" 2>&1
SQL_RC=$?

if [[ ${SQL_RC} -ne 0 ]] || grep -q "ORA-" "${ALERTSQLOUTFILE}"; then
    ERR_SUBJ="${DB} - ${THISFILE}: Alert SQL error"
    {
        print -- "DBA, please investigate."
        print -- ""
        print -- "${THISFILE} returned SQL error (rc=${SQL_RC}):"
        cat "${ALERTSQLFILE}"
        print -- ""
        cat "${ALERTSQLOUTFILE}"
    } > "${EMAILBODYFILE}"
    print -- "$(date) - ${DB} - Alert SQL error: exit 1" >> "${PERSISTLOGFILE}"
    send_mail "${DBAEMAIL}" "${ERR_SUBJ}" "${EMAILBODYFILE}" "${EMAILBODYFILE}"
    exit 1
fi

if [[ -s "${ALERTSQLOUTFILE}" ]]; then
    cat "${ALERTSQLOUTFILE}" >> "${EMAILBODYFILE}"
    send_mail "${EMAILLISTFILE}" "${EMAILSUBJ}" "${EMAILBODYFILE}" "${EMAILBODYFILE}"
    send_mail "${DBAEMAIL}" "${EMAILSUBJ}" "${EMAILBODYFILE}" "${EMAILBODYFILE}"
elif [[ "${SEND_OK_EMAIL}" = "1" ]]; then
    OK_SUBJ="${DB} ${SUBJECT_PREFIX} - No Action Required"
    print -- "GoldenGate Healthcheck: ${DATE} - No issues requiring DBA attention." > "${EMAILBODYFILE}"
    send_mail "${EMAILLISTFILE}" "${OK_SUBJ}" "${EMAILBODYFILE}"
fi

exit 0