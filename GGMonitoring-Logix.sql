1. Heartbeat Freshness / Liveness Check
Checks whether any heartbeat rows arrived within the last HISTORYTHRESHOLD seconds (default 1800).

SQL
SELECT COUNT(*) AS recent_heartbeat_rows
FROM   C##GGADMIN.HEARTBEAT
WHERE  incoming_heartbeat_ts > SYS_EXTRACT_UTC(SYSTIMESTAMP) - INTERVAL '1800' SECOND;




2. Lag Breakdown & Anomaly Query
Returns formatted per-hop lags (in seconds) for rows in the last 7 days where either System Lag or Total Lag exceeds ALERTTHRESHOLD seconds (default 600).

SQL
SELECT
    'Incoming Heartbeat Timestamp ............: ' || TO_CHAR(incoming_heartbeat_ts, 'YYYY-MM-DD HH24:MI:SSxFF') || CHR(10) ||
    'Incoming Extract ........................: ' || incoming_extract || CHR(10) ||
    'Incoming Routing Path ...................: ' || incoming_routing_path || CHR(10) ||
    'Incoming Replicat .......................: ' || incoming_replicat || CHR(10) ||
    'Extract Lag .............................: ' || (
        EXTRACT(DAY    FROM (incoming_extract_ts - incoming_heartbeat_ts)) * 86400 +
        EXTRACT(HOUR   FROM (incoming_extract_ts - incoming_heartbeat_ts)) * 3600 +
        EXTRACT(MINUTE FROM (incoming_extract_ts - incoming_heartbeat_ts)) * 60 +
        EXTRACT(SECOND FROM (incoming_extract_ts - incoming_heartbeat_ts))
    ) || CHR(10) ||
    'Data Pump Read Lag ......................: ' || (
        EXTRACT(DAY    FROM (incoming_routing_ts - incoming_extract_ts)) * 86400 +
        EXTRACT(HOUR   FROM (incoming_routing_ts - incoming_extract_ts)) * 3600 +
        EXTRACT(MINUTE FROM (incoming_routing_ts - incoming_extract_ts)) * 60 +
        EXTRACT(SECOND FROM (incoming_routing_ts - incoming_extract_ts))
    ) || CHR(10) ||
    'Replicat Read Lag .......................: ' || (
        EXTRACT(DAY    FROM (incoming_replicat_ts - incoming_routing_ts)) * 86400 +
        EXTRACT(HOUR   FROM (incoming_replicat_ts - incoming_routing_ts)) * 3600 +
        EXTRACT(MINUTE FROM (incoming_replicat_ts - incoming_routing_ts)) * 60 +
        EXTRACT(SECOND FROM (incoming_replicat_ts - incoming_routing_ts))
    ) || CHR(10) ||
    'Replicat Apply Lag ......................: ' || (
        EXTRACT(DAY    FROM (heartbeat_received_ts - incoming_replicat_ts)) * 86400 +
        EXTRACT(HOUR   FROM (heartbeat_received_ts - incoming_replicat_ts)) * 60 +
        EXTRACT(MINUTE FROM (heartbeat_received_ts - incoming_replicat_ts)) * 60 +
        EXTRACT(SECOND FROM (heartbeat_received_ts - incoming_replicat_ts))
    ) || CHR(10) ||
    'Total Lag ...............................: ' || (
        EXTRACT(DAY    FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 86400 +
        EXTRACT(HOUR   FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 3600 +
        EXTRACT(MINUTE FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 60 +
        EXTRACT(SECOND FROM (heartbeat_received_ts - incoming_heartbeat_ts))
    ) || CHR(10) ||
    'System Lag ..............................: ' || (
        EXTRACT(DAY    FROM (heartbeat_timestamp - incoming_heartbeat_ts)) * 86400 +
        EXTRACT(HOUR   FROM (heartbeat_timestamp - incoming_heartbeat_ts)) * 3600 +
        EXTRACT(MINUTE FROM (heartbeat_timestamp - incoming_heartbeat_ts)) * 60 +
        EXTRACT(SECOND FROM (heartbeat_timestamp - incoming_heartbeat_ts))
    ) || CHR(10) ||
    '==========================================================================================' || CHR(10) ||
    '==========================================================================================' || CHR(10) || CHR(10) AS alert_report
FROM   C##GGADMIN.HEARTBEAT
WHERE  (
           (
               EXTRACT(DAY    FROM (heartbeat_timestamp - incoming_heartbeat_ts)) * 86400 +
               EXTRACT(HOUR   FROM (heartbeat_timestamp - incoming_heartbeat_ts)) * 3600 +
               EXTRACT(MINUTE FROM (heartbeat_timestamp - incoming_heartbeat_ts)) * 60 +
               EXTRACT(SECOND FROM (heartbeat_timestamp - incoming_heartbeat_ts))
           ) > 600
           OR
           (
               EXTRACT(DAY    FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 86400 +
               EXTRACT(HOUR   FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 3600 +
               EXTRACT(MINUTE FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 60 +
               EXTRACT(SECOND FROM (heartbeat_received_ts - incoming_heartbeat_ts))
           ) > 600
       )
  AND  incoming_heartbeat_ts > SYS_EXTRACT_UTC(SYSTIMESTAMP) - INTERVAL '7' DAY
  AND  UPPER(incoming_replicat) NOT LIKE '%TEST%';




3. Raw Column / Bind-Variable Equivalent (Easier to Adapt)
If you want columns instead of preformatted strings, or SQL*Plus & substitution variables:

SQL
SELECT
    incoming_heartbeat_ts,
    incoming_extract,
    incoming_routing_path,
    incoming_replicat,
    EXTRACT(DAY FROM (incoming_extract_ts - incoming_heartbeat_ts)) * 86400
      + EXTRACT(HOUR FROM (incoming_extract_ts - incoming_heartbeat_ts)) * 3600
      + EXTRACT(MINUTE FROM (incoming_extract_ts - incoming_heartbeat_ts)) * 60
      + EXTRACT(SECOND FROM (incoming_extract_ts - incoming_heartbeat_ts)) AS extract_lag_sec,
    EXTRACT(DAY FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 86400
      + EXTRACT(HOUR FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 3600
      + EXTRACT(MINUTE FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 60
      + EXTRACT(SECOND FROM (heartbeat_received_ts - incoming_heartbeat_ts)) AS total_lag_sec,
    EXTRACT(DAY FROM (heartbeat_timestamp - incoming_heartbeat_ts)) * 86400
      + EXTRACT(HOUR FROM (heartbeat_timestamp - incoming_heartbeat_ts)) * 3600
      + EXTRACT(MINUTE FROM (heartbeat_timestamp - incoming_heartbeat_ts)) * 60
      + EXTRACT(SECOND FROM (heartbeat_timestamp - incoming_heartbeat_ts)) AS system_lag_sec
FROM   C##GGADMIN.HEARTBEAT
WHERE  incoming_heartbeat_ts > SYS_EXTRACT_UTC(SYSTIMESTAMP) - INTERVAL '7' DAY
  AND  UPPER(incoming_replicat) NOT LIKE '%TEST%'
  AND  (
           EXTRACT(DAY FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 86400
             + EXTRACT(HOUR FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 3600
             + EXTRACT(MINUTE FROM (heartbeat_received_ts - incoming_heartbeat_ts)) * 60
             + EXTRACT(SECOND FROM (heartbeat_received_ts - incoming_heartbeat_ts)) > &alert_threshold_sec
           OR
           EXTRACT(DAY FROM (heartbeat_timestamp - incoming_heartbeat_ts)) * 86400
             + EXTRACT(HOUR FROM (heartbeat_timestamp - incoming_heartbeat_ts)) * 3600
             + EXTRACT(MINUTE FROM (heartbeat_timestamp - incoming_heartbeat_ts)) * 60
             + EXTRACT(SECOND FROM (heartbeat_timestamp - incoming_heartbeat_ts)) > &alert_threshold_sec
       )
ORDER  BY total_lag_sec DESC, incoming_heartbeat_ts DESC;

(Note: In the original query, EXTRACT(SECOND FROM interval) can be fractional, and intervals spanning more than ~99 days would need NUMTODSINTERVAL or CAST(... AS INTERVAL DAY(9) TO SECOND) if you ever hit larger DAY precision.)