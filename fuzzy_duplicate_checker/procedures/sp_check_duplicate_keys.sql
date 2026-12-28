-- =============================================================================
-- SCRIPT:       sp_check_duplicate_keys.sql
-- DESCRIPTION:  Detects exact‑key duplicates in a table. Hardened to quote every
--               user‑supplied column name with QUOTE_IDENT for maximum safety
--               (consistent with sp_check_approximate_duplicates).
--               For each duplicate group, this procedure emits one row per
--               source row so remediation teams can action individual records.
-- VERSION:      2.5.2  (2025‑08‑07) – column quoting hardened
-- LICENSE:      MIT
-- =============================================================================

CREATE OR REPLACE PROCEDURE sp_check_duplicate_keys(
    IN_TABLE_NAME         VARCHAR,
    IN_KEY_COLUMNS        ARRAY,   -- array of column names to define the key
    IN_PRIMARY_KEY_COLUMN VARCHAR, -- a unique row identifier (not in IN_KEY_COLUMNS)
    IN_DB_NAME            VARCHAR DEFAULT NULL,
    IN_SCHEMA_NAME        VARCHAR DEFAULT NULL,
    IN_DRY_RUN            BOOLEAN DEFAULT FALSE,
    IN_BATCH_RUN_ID       VARCHAR DEFAULT NULL
)
RETURNS VARIANT
LANGUAGE SQL
COMMENT = 'Detects rows with identical values in the specified key columns.'
AS
$$
DECLARE
    ---------------------------------------------------------------------------
    -- Book‑keeping
    ---------------------------------------------------------------------------
    run_id            VARCHAR       := UUID_STRING();
    start_time_utc    TIMESTAMP_TZ  := CURRENT_TIMESTAMP();
    framework_version VARCHAR       := '2.5.2';
    check_name        VARCHAR       := 'Duplicate Keys Check';
    severity          VARCHAR       := 'CRITICAL';

    ---------------------------------------------------------------------------
    -- Working vars
    ---------------------------------------------------------------------------
    full_table        VARCHAR;
    rec_scanned       INT;
    pk_test_count     INT;
    sql_stmt          VARCHAR;
    key_cols_array    VARCHAR;
BEGIN
    ---------------------------------------------------------------------------
    -- 1) Basic validation
    ---------------------------------------------------------------------------
    IF IN_KEY_COLUMNS IS NULL OR ARRAY_SIZE(IN_KEY_COLUMNS) = 0 THEN
        RETURN OBJECT_CONSTRUCT('status','ERROR','message','Key columns array cannot be empty.');
    END IF;


    ---------------------------------------------------------------------------
    -- 2) Build fully‑qualified table identifier
    ---------------------------------------------------------------------------
    full_table := QUOTE_IDENT(COALESCE(IN_DB_NAME, CURRENT_DATABASE())) || '.' ||
                  QUOTE_IDENT(COALESCE(IN_SCHEMA_NAME, CURRENT_SCHEMA())) || '.' ||
                  QUOTE_IDENT(IN_TABLE_NAME);

    ---------------------------------------------------------------------------
    -- 3) Validate & quote key columns
    ---------------------------------------------------------------------------
    BEGIN
        -- Build a comma-separated, safely quoted identifier list for dynamic SQL.
        -- Input IN_KEY_COLUMNS is expected to be an array of plain column names.
        SELECT LISTAGG(QUOTE_IDENT(c.value::string), ', ')
          INTO key_cols_array
          FROM TABLE(FLATTEN(INPUT => IN_KEY_COLUMNS)) c
          WHERE c.value::string IS NOT NULL
            AND REGEXP_LIKE(c.value::string,'^[A-Za-z_][A-Za-z0-9_]*$');

        IF key_cols_array IS NULL THEN
            RETURN OBJECT_CONSTRUCT('status','ERROR','message','Invalid or empty key columns after validation.');
        END IF;
    EXCEPTION WHEN OTHER THEN
        RETURN OBJECT_CONSTRUCT('status','ERROR','message','Invalid key columns format: '||SQLERRM);
    END;

    ---------------------------------------------------------------------------
    -- 4) Verify table/column access
    ---------------------------------------------------------------------------
    BEGIN
        EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM IDENTIFIER(?)'
          USING full_table
          INTO rec_scanned;

        EXECUTE IMMEDIATE 'SELECT COUNT(' || QUOTE_IDENT(IN_PRIMARY_KEY_COLUMN) || ') FROM IDENTIFIER(?) LIMIT 1'
          USING full_table
          INTO pk_test_count;
    EXCEPTION WHEN OTHER THEN
        RETURN OBJECT_CONSTRUCT('status','ERROR','message','Table or column access failed: '||SQLERRM);
    END;

    ---------------------------------------------------------------------------
    -- 5) Dry run short‑circuit
    ---------------------------------------------------------------------------
    IF IN_DRY_RUN THEN
        RETURN OBJECT_CONSTRUCT('status','DRY_RUN','run_id',run_id,'records_scanned',rec_scanned,'message','Dry run completed.');
    END IF;

    ---------------------------------------------------------------------------
    -- 6) Tag the query for observability
    ---------------------------------------------------------------------------
    ALTER SESSION SET QUERY_TAG = 'DQ_DUP_KEYS_' || run_id;

    ---------------------------------------------------------------------------
    -- 7) Build and run main INSERT
    ---------------------------------------------------------------------------
    -- duplicate_key_columns uses ARRAY_CONSTRUCT_KEEP_NULL + TO_JSON to preserve
    -- NULL positions and avoid collisions that string concatenation can cause.
    sql_stmt :=
      'INSERT INTO dq_results (
         check_run_id, check_timestamp_utc, framework_version, check_name, severity,
         target_table_name, target_column_names, duplicate_group_id, row_identifier,
         confidence_score, record_count_in_group, details, records_scanned, warehouse_size, status,
         batch_run_id
       )
       WITH duplicates AS (
         SELECT
           TO_JSON(ARRAY_CONSTRUCT_KEEP_NULL(' || key_cols_array || ')) AS duplicate_key_columns,
           ' || QUOTE_IDENT(IN_PRIMARY_KEY_COLUMN) || ' AS row_identifier,
           COUNT(*) OVER (PARTITION BY TO_JSON(ARRAY_CONSTRUCT_KEEP_NULL(' || key_cols_array || '))) AS record_count_in_group
         FROM IDENTIFIER(?)
         QUALIFY record_count_in_group > 1
       )
       SELECT ?, ?, ?, ?, ?, ?, ?,
              SHA2(duplicate_key_columns,256), row_identifier,
              1.0, record_count_in_group,
              OBJECT_CONSTRUCT(''message'',''Duplicate key(s) found''),
              ?::INT, CURRENT_WAREHOUSE(), ''SUCCESS'', ?
       FROM duplicates';

    BEGIN
        EXECUTE IMMEDIATE sql_stmt
          USING full_table,          -- IDENTIFIER(?) in CTE
                run_id, start_time_utc, framework_version, check_name, severity,
                full_table, ARRAY_TO_STRING(IN_KEY_COLUMNS, ', '), rec_scanned, IN_BATCH_RUN_ID;
    EXCEPTION WHEN OTHER THEN
        INSERT INTO dq_errors (
            error_timestamp_utc, check_run_id, procedure_name,
            sql_error_code,       sql_error_message, stack_trace)
        VALUES (
            CURRENT_TIMESTAMP(), run_id, 'sp_check_duplicate_keys',
            SQLCODE, SQLERRM, GET_STACK_TRACE());

        RETURN OBJECT_CONSTRUCT('status','ERROR','message','Execution failed: '||SQLERRM,'run_id',run_id);
    END;

    ---------------------------------------------------------------------------
    -- 8) Success return
    ---------------------------------------------------------------------------
    RETURN OBJECT_CONSTRUCT('status','SUCCESS','run_id',run_id,'records_scanned',rec_scanned);
END;
$$;
