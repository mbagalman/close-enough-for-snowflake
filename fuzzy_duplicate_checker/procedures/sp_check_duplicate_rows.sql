-- =============================================================================
-- SCRIPT:       sp_check_duplicate_rows.sql
-- DESCRIPTION:  Detects exact duplicate rows (all columns identical) in a table
--               and logs the findings to dq_results.  Hardened so that every
--               user-supplied identifier is safely quoted, eliminating failures
--               with reserved words or mixed-case names.
--               Duplicate logic intentionally excludes the declared primary key
--               so two rows with different IDs but identical business data are
--               still flagged as duplicates.
--
-- VERSION:      1.2.0  (2025-08-07)
--               • Build fully-qualified table name with QUOTE_IDENT()
--               • Removed IDENTIFIER(?) indirection; concatenate quoted name
--               • Wrapped IN_PRIMARY_KEY_COLUMN with QUOTE_IDENT() everywhere
--               • Style aligned with sp_check_duplicate_keys/approximate
-- LICENSE:      MIT
-- =============================================================================

CREATE OR REPLACE PROCEDURE sp_check_duplicate_rows(
    IN_TABLE_NAME         VARCHAR,
    IN_PRIMARY_KEY_COLUMN VARCHAR,
    IN_DB_NAME            VARCHAR DEFAULT NULL,
    IN_SCHEMA_NAME        VARCHAR DEFAULT NULL,
    IN_DRY_RUN            BOOLEAN DEFAULT FALSE,
    IN_BATCH_RUN_ID       VARCHAR DEFAULT NULL
)
RETURNS VARIANT
LANGUAGE SQL
COMMENT = 'Detects rows that are 100% identical across every column.'
AS
$$
DECLARE
    ---------------------------------------------------------------------------
    -- Book-keeping
    ---------------------------------------------------------------------------
    run_id            VARCHAR       := UUID_STRING();
    start_time_utc    TIMESTAMP_TZ  := CURRENT_TIMESTAMP();
    framework_version VARCHAR       := '1.2.0';
    check_name        VARCHAR       := 'Duplicate Rows Check';
    severity          VARCHAR       := 'WARNING';

    ---------------------------------------------------------------------------
    -- Working vars
    ---------------------------------------------------------------------------
    full_table        VARCHAR;
    rec_scanned       INT;
    pk_test_count     INT;
    non_pk_cols_list  VARCHAR;
    sql_stmt          VARCHAR;
BEGIN
    ---------------------------------------------------------------------------
    -- 1) Basic validation (Delegated to execution time to support quoted identifiers)
    ---------------------------------------------------------------------------

    ---------------------------------------------------------------------------
    -- 2) Build fully-qualified table identifier (quoted)
    ---------------------------------------------------------------------------
    full_table := QUOTE_IDENT(COALESCE(IN_DB_NAME, CURRENT_DATABASE())) || '.' ||
                  QUOTE_IDENT(COALESCE(IN_SCHEMA_NAME, CURRENT_SCHEMA())) || '.' ||
                  QUOTE_IDENT(IN_TABLE_NAME);

    ---------------------------------------------------------------------------
    -- 3) Quick probes to ensure table & PK column exist
    ---------------------------------------------------------------------------
    BEGIN
        EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || full_table INTO rec_scanned;

        EXECUTE IMMEDIATE 'SELECT COUNT(' || QUOTE_IDENT(IN_PRIMARY_KEY_COLUMN) || ')
                            FROM ' || full_table || ' LIMIT 1'
          INTO pk_test_count;
    EXCEPTION WHEN OTHER THEN
        RETURN OBJECT_CONSTRUCT('status','ERROR','message','Table or column access failed: '||SQLERRM);
    END;

    ---------------------------------------------------------------------------
    -- 3b) Build non-PK column list for row-hash comparison
    ---------------------------------------------------------------------------
    BEGIN
        -- Query INFORMATION_SCHEMA to discover all columns except the PK.
        -- The ordered list ensures deterministic HASH(...) generation.
        EXECUTE IMMEDIATE
            'SELECT LISTAGG(QUOTE_IDENT(column_name), '', '') WITHIN GROUP (ORDER BY ordinal_position) ' ||
            'FROM ' || QUOTE_IDENT(COALESCE(IN_DB_NAME, CURRENT_DATABASE())) || '.INFORMATION_SCHEMA.COLUMNS ' ||
            'WHERE UPPER(table_catalog) = UPPER(?) ' ||
            '  AND UPPER(table_schema)  = UPPER(?) ' ||
            '  AND UPPER(table_name)    = UPPER(?) ' ||
            '  AND UPPER(column_name)  <> UPPER(?)'
          USING COALESCE(IN_DB_NAME, CURRENT_DATABASE()),
                COALESCE(IN_SCHEMA_NAME, CURRENT_SCHEMA()),
                IN_TABLE_NAME,
                IN_PRIMARY_KEY_COLUMN
          INTO non_pk_cols_list;
    EXCEPTION WHEN OTHER THEN
        RETURN OBJECT_CONSTRUCT('status','ERROR','message','Metadata lookup failed while building non-primary-key column list: '||SQLERRM,'run_id',run_id);
    END;

    IF non_pk_cols_list IS NULL THEN
        RETURN OBJECT_CONSTRUCT('status','ERROR','message','No non-primary-key columns found for duplicate-row comparison.');
    END IF;

    ---------------------------------------------------------------------------
    -- 4) Dry-run short-circuit
    ---------------------------------------------------------------------------
    IF IN_DRY_RUN THEN
        RETURN OBJECT_CONSTRUCT('status','DRY_RUN','run_id',run_id,'records_scanned',rec_scanned,'message','Dry run completed.');
    END IF;

    ---------------------------------------------------------------------------
    -- 5) Tag query for observability
    ---------------------------------------------------------------------------
    ALTER SESSION SET QUERY_TAG = 'DQ_DUP_ROWS_' || run_id;

    ---------------------------------------------------------------------------
    -- 6) Build & execute main INSERT
    ---------------------------------------------------------------------------
    -- We JSON-encode all non-PK columns to avoid hash collisions.
    sql_stmt :=
      'INSERT INTO dq_results (
         check_run_id, check_timestamp_utc, framework_version, check_name, severity,
         target_table_name, target_column_names, duplicate_group_id, row_identifier,
         confidence_score, record_count_in_group, details, records_scanned, warehouse_size, status,
         batch_run_id
       )
       WITH all_rows AS (
         SELECT *, TO_JSON(ARRAY_CONSTRUCT_KEEP_NULL(' || non_pk_cols_list || ')) AS _row_hash
         FROM ' || full_table || '
       ),
       dupe_rows AS (
         SELECT *,
           COUNT(*) OVER (PARTITION BY _row_hash) AS dup_count
         FROM all_rows
         QUALIFY dup_count > 1
       )
       SELECT ?, ?, ?, ?, ?, ?, NULL,
              SHA2(_row_hash, 256),
              ' || QUOTE_IDENT(IN_PRIMARY_KEY_COLUMN) || ',
              1.0, dup_count,
              OBJECT_CONSTRUCT(''message'',''Exact duplicate row''),
              ?::INT, CURRENT_WAREHOUSE(), ''SUCCESS'', ?
       FROM dupe_rows';

    BEGIN
        EXECUTE IMMEDIATE sql_stmt USING run_id, start_time_utc, framework_version,
                                    check_name, severity, IN_TABLE_NAME, rec_scanned, IN_BATCH_RUN_ID;
    EXCEPTION WHEN OTHER THEN
        INSERT INTO dq_errors (
            error_timestamp_utc, check_run_id, procedure_name,
            sql_error_code,       sql_error_message, stack_trace)
        VALUES (
            CURRENT_TIMESTAMP(), run_id, 'sp_check_duplicate_rows',
            SQLCODE, SQLERRM, GET_STACK_TRACE());

        RETURN OBJECT_CONSTRUCT('status','ERROR','message','Execution failed: '||SQLERRM,'run_id',run_id);
    END;

    ---------------------------------------------------------------------------
    -- 7) Success
    ---------------------------------------------------------------------------
    RETURN OBJECT_CONSTRUCT('status','SUCCESS','run_id',run_id,'records_scanned',rec_scanned);
END;
$$;
