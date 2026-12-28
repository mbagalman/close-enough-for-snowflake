-- =============================================================================
-- SCRIPT:       sp_run_batch_checks.sql
-- DESCRIPTION:  Orchestrates the duplicate-detection suite (approximate, exact
--               row, and exact key) for a single target table and aggregates
--               the individual results into one batch-level object.
--               This is the primary entry point for most users.
---------------------------------------------------------------------

--               *** v1.4.4 - Batch behavior fix ***
--               * Treat DRY_RUN as non-error status.
--               * Use business-key columns for duplicate-key check by default:
--                 compare_columns first, then blocking_columns.
---------------------------------------------

-- CHANGELOG:
--   v1.4.4  (2026-02-28)  Dry-run status handling + key-column defaults.
--   v1.4.3  (2025-08-07)  Parameter alignment for rows & keys checks.
--   v1.4.2  (2025-08-07)  Integration-clean: fuzzy, rows, keys only.
--   v1.4.0  (2025-08-07)  *BREAKING*: fuzzy-dup signature simplification.
---------------------------------------------------------------------------

-- LICENSE: MIT
-- =============================================================================

CREATE OR REPLACE PROCEDURE sp_run_batch_checks(
IN_TABLE_NAME          VARCHAR,
IN_PRIMARY_KEY_COLUMN  VARCHAR,
IN_FUZZY_CONFIG        OBJECT,
IN_DB_NAME             VARCHAR DEFAULT NULL,
IN_SCHEMA_NAME         VARCHAR DEFAULT NULL,
IN_DRY_RUN             BOOLEAN DEFAULT FALSE
)
RETURNS VARIANT
LANGUAGE SQL
COMMENT = 'Runs approximate-duplicate, duplicate-row, and duplicate-key checks and returns a consolidated result.'
AS

$$
DECLARE
  ---------------------------------------------------------------------------
  -- Batch-level bookkeeping
  ---------------------------------------------------------------------------
  batch_run_id      VARCHAR      := UUID_STRING();
  batch_start_utc   TIMESTAMP_TZ := CURRENT_TIMESTAMP();
  framework_ver     VARCHAR      := 'DQ-FRAME 3.2.7';
  has_errors        BOOLEAN      := FALSE;
  results_arr       ARRAY        := ARRAY_CONSTRUCT();
  one_result        VARIANT;

  ---------------------------------------------------------------------------
  -- Working variables
  ---------------------------------------------------------------------------
  cfg_with_defaults OBJECT;
  key_columns_array ARRAY;
  working_tag       VARCHAR;
BEGIN
  ---------------------------------------------------------------------------
  -- 1) Merge configuration defaults so sub-procedures always get a full object
  ---------------------------------------------------------------------------
  -- OBJECT_CONSTRUCT_KEEP_NULL keeps keys present even if value is NULL, which
  -- helps downstream logic reason about "provided vs omitted" consistently.
  cfg_with_defaults := OBJECT_CONSTRUCT_KEEP_NULL(
      'blocking_columns',  COALESCE(IN_FUZZY_CONFIG:blocking_columns, ARRAY_CONSTRUCT()),
      'compare_columns',   COALESCE(IN_FUZZY_CONFIG:compare_columns,  ARRAY_CONSTRUCT()),
      'threshold',         COALESCE(IN_FUZZY_CONFIG:threshold,        0.8),
      'sample_percent',    COALESCE(IN_FUZZY_CONFIG:sample_percent,   100),
      'blocking_method',   COALESCE(IN_FUZZY_CONFIG:blocking_method,  'HASH'),
      'sim_method',        COALESCE(IN_FUZZY_CONFIG:sim_method,       'JACCARD')
  );

  ---------------------------------------------------------------------------
  -- 1b) Choose key columns for exact-key check (business keys by default)
  --      Priority: compare_columns, then blocking_columns.
  ---------------------------------------------------------------------------
  -- Excludes IN_PRIMARY_KEY_COLUMN so exact-key checks focus on business keys.
  SELECT ARRAY_AGG(c.value:column::STRING)
    INTO key_columns_array
    FROM TABLE(FLATTEN(INPUT => cfg_with_defaults:compare_columns)) c
   WHERE REGEXP_LIKE(c.value:column::STRING, '^[A-Za-z_][A-Za-z0-9_]*$')
     AND UPPER(c.value:column::STRING) <> UPPER(IN_PRIMARY_KEY_COLUMN);

  IF key_columns_array IS NULL OR ARRAY_SIZE(key_columns_array) = 0 THEN
    SELECT ARRAY_AGG(c.value:column::STRING)
      INTO key_columns_array
      FROM TABLE(FLATTEN(INPUT => cfg_with_defaults:blocking_columns)) c
     WHERE REGEXP_LIKE(c.value:column::STRING, '^[A-Za-z_][A-Za-z0-9_]*$')
       AND UPPER(c.value:column::STRING) <> UPPER(IN_PRIMARY_KEY_COLUMN);
  END IF;

  ---------------------------------------------------------------------------
  -- 2) Approximate duplicates (fuzzy)
  ---------------------------------------------------------------------------
  -- Each sub-call result is appended to results_arr, then status is interpreted.
  working_tag := 'DQ_BATCH_FUZZY_' || batch_run_id;
  EXECUTE IMMEDIATE 'ALTER SESSION SET QUERY_TAG = '||QUOTE_LITERAL(working_tag);

  one_result := CALL sp_check_approximate_duplicates(
                    IN_TABLE_NAME,
                    IN_PRIMARY_KEY_COLUMN,
                    cfg_with_defaults,
                    IN_DB_NAME,
                    IN_SCHEMA_NAME,
                    IN_DRY_RUN,
                    batch_run_id);
  results_arr := ARRAY_APPEND(results_arr, one_result);
  IF one_result:status::STRING NOT IN ('SUCCESS', 'DRY_RUN') THEN
    has_errors := TRUE;
  END IF;

  ---------------------------------------------------------------------------
  -- 3) Duplicate-row (exact row) check
  ---------------------------------------------------------------------------
  working_tag := 'DQ_BATCH_ROWS_' || batch_run_id;
  EXECUTE IMMEDIATE 'ALTER SESSION SET QUERY_TAG = '||QUOTE_LITERAL(working_tag);

  one_result := CALL sp_check_duplicate_rows(
                    IN_TABLE_NAME,
                    IN_PRIMARY_KEY_COLUMN,   -- added missing param
                    IN_DB_NAME,
                    IN_SCHEMA_NAME,
                    IN_DRY_RUN,
                    batch_run_id);
  results_arr := ARRAY_APPEND(results_arr, one_result);
  IF one_result:status::STRING NOT IN ('SUCCESS', 'DRY_RUN') THEN
    has_errors := TRUE;
  END IF;

  ---------------------------------------------------------------------------
  -- 4) Candidate-key (exact duplicate) check
  ---------------------------------------------------------------------------
  working_tag := 'DQ_BATCH_KEYS_' || batch_run_id;
  EXECUTE IMMEDIATE 'ALTER SESSION SET QUERY_TAG = '||QUOTE_LITERAL(working_tag);

  one_result := CALL sp_check_duplicate_keys(
                    IN_TABLE_NAME,
                    key_columns_array,
                    IN_PRIMARY_KEY_COLUMN,
                    IN_DB_NAME,
                    IN_SCHEMA_NAME,
                    IN_DRY_RUN,
                    batch_run_id);
  results_arr := ARRAY_APPEND(results_arr, one_result);
  IF one_result:status::STRING NOT IN ('SUCCESS', 'DRY_RUN') THEN
    has_errors := TRUE;
  END IF;

  ---------------------------------------------------------------------------
  -- 5) Consolidated batch return object
  ---------------------------------------------------------------------------
  -- Batch status is SUCCESS if every check is SUCCESS/DRY_RUN; otherwise
  -- COMPLETED_WITH_ERRORS. Individual check payloads remain in check_results.
  RETURN OBJECT_CONSTRUCT(
    'batch_run_id',     batch_run_id,
    'batch_start_utc',  batch_start_utc,
    'framework_version',framework_ver,
    'status',           IFF(has_errors, 'COMPLETED_WITH_ERRORS', 'SUCCESS'),
    'check_results',    results_arr
  );
END;
$$;
