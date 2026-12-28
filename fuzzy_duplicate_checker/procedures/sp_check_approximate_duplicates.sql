-- ============================================================================
-- SCRIPT:       sp_check_approximate_duplicates.sql
-- DESCRIPTION:  Detects approximate (fuzzy) duplicates using configurable blocking and similarity methods
--               High-level flow:
--               1) Validate config and normalize inputs
--               2) Build block keys to reduce pairwise comparison volume
--               3) Compare pairs within blocks using selected similarity method
--               4) Persist qualifying matches to dq_results
-- USAGE:
--   CALL sp_check_approximate_duplicates(
--     'MY_TABLE',                   -- IN_TABLE_NAME
--     'id',                         -- IN_PRIMARY_KEY_COLUMN
--     OBJECT_CONSTRUCT(
--       'blocking_columns', ARRAY_CONSTRUCT(OBJECT_CONSTRUCT('column','LAST_NAME')),
--       'compare_columns',  ARRAY_CONSTRUCT(OBJECT_CONSTRUCT('column','FULL_NAME')),
--       'threshold',        0.8,
--       'sample_percent',   100,      -- Optional; defaults to 100 (no sampling)
--       'blocking_method',  'HASH',   -- or 'SOUNDEX'
--       'sim_method',       'JACCARD' -- or 'LEVENSHTEIN'
--     ),
--     NULL,                        -- IN_DB_NAME (optional)
--     NULL,                        -- IN_SCHEMA_NAME (optional)
--     FALSE                        -- IN_DRY_RUN (optional)
--   );
-- REQUIRES:
--   - UDFs: jaccard_similarity, levenshtein_similarity
--   - TABLES: dq_results, dq_errors
--   - PRIVILEGES: USAGE and INSERT on dq_results & dq_errors
-- VERSION:      2.6.0  (sig simplified; sample_percent now inside IN_FUZZY_CONFIG)
-- LICENSE:      MIT
-- ============================================================================
CREATE OR REPLACE PROCEDURE sp_check_approximate_duplicates(
    IN_TABLE_NAME           VARCHAR,
    IN_PRIMARY_KEY_COLUMN   VARCHAR,
    IN_FUZZY_CONFIG         OBJECT,
    IN_DB_NAME              VARCHAR DEFAULT NULL,
    IN_SCHEMA_NAME          VARCHAR DEFAULT NULL,
    IN_DRY_RUN              BOOLEAN DEFAULT FALSE,
    IN_BATCH_RUN_ID         VARCHAR DEFAULT NULL
)
RETURNS VARIANT
LANGUAGE SQL
COMMENT = 'Detects approximate duplicates using configurable blocking and similarity methods'
AS
$$
DECLARE
  -- Constants
  HASH_METHOD        VARCHAR := 'HASH';
  SOUNDEX_METHOD     VARCHAR := 'SOUNDEX';
  JACCARD_METHOD     VARCHAR := 'JACCARD';
  LEVENSHTEIN_METHOD VARCHAR := 'LEVENSHTEIN';

  run_id            VARCHAR      := UUID_STRING();
  start_time_utc    TIMESTAMP_TZ := CURRENT_TIMESTAMP();
  framework_version VARCHAR      := '2.6.0';
  check_name        VARCHAR      := 'Approximate Duplicates Check';
  severity          VARCHAR      := 'WARNING';

  table_ident         VARCHAR;
  rec_scanned         INT;
  blocking_method     VARCHAR;
  sim_method          VARCHAR;
  threshold_val       FLOAT;
  sample_percent_val  FLOAT;

  blocking_cols_list    VARCHAR;
  compare_cols_list     VARCHAR;
  compare_cols_log_list VARCHAR;
  soundex_cols_list     VARCHAR;
  block_key_expr        VARCHAR;
  sim_expr              VARCHAR;
  sql_stmt              VARCHAR;
  validation_result     VARCHAR;
BEGIN
  -- 0) Validate fuzzy configuration object
  -- Keep validation centralized so config behavior stays consistent across callers.
  validation_result := CALL sp_validate_fuzzy_config(IN_FUZZY_CONFIG);
  IF validation_result <> 'VALID' THEN
    RETURN OBJECT_CONSTRUCT('status', 'ERROR', 'message', validation_result);
  END IF;

  -- 1) Parse inputs
  blocking_method    := UPPER(COALESCE(IN_FUZZY_CONFIG:blocking_method::VARCHAR, HASH_METHOD));
  sim_method         := UPPER(COALESCE(IN_FUZZY_CONFIG:sim_method::VARCHAR,    JACCARD_METHOD));
  threshold_val      := IN_FUZZY_CONFIG:threshold::FLOAT;
  sample_percent_val := COALESCE(IN_FUZZY_CONFIG:sample_percent::FLOAT, 100.0);

  -- 2) Parameter validation
  IF threshold_val IS NULL OR threshold_val <= 0 OR threshold_val > 1 THEN
    RETURN OBJECT_CONSTRUCT('status','ERROR','message','Threshold must be between 0 and 1.');
  END IF;
  IF sample_percent_val <= 0 OR sample_percent_val > 100 THEN
    RETURN OBJECT_CONSTRUCT('status','ERROR','message','Sample percentage must be between 0 and 100.');
  END IF;
  IF blocking_method NOT IN (HASH_METHOD,SOUNDEX_METHOD) THEN
    RETURN OBJECT_CONSTRUCT('status','ERROR','message','blocking_method must be HASH or SOUNDEX.');
  END IF;
  IF sim_method NOT IN (JACCARD_METHOD,LEVENSHTEIN_METHOD) THEN
    RETURN OBJECT_CONSTRUCT('status','ERROR','message','sim_method must be JACCARD or LEVENSHTEIN.');
  END IF;

  -- 3) Build table identifier
  table_ident := QUOTE_IDENT(COALESCE(IN_DB_NAME,CURRENT_DATABASE())) || '.' ||
                 QUOTE_IDENT(COALESCE(IN_SCHEMA_NAME,CURRENT_SCHEMA())) || '.' ||
                 QUOTE_IDENT(IN_TABLE_NAME);

  -- 4) Parse and validate column arrays
  BEGIN
    -- Build two lists:
    --   blocking_cols_list: quoted column identifiers used to create block keys
    --   compare_cols_list: expression that concatenates compare text with NULL-safe COALESCE
    SELECT
      LISTAGG(QUOTE_IDENT(c.value:column::string), ', '),
      LISTAGG('SOUNDEX(' || QUOTE_IDENT(c.value:column::string) || ')', ', ')
    INTO blocking_cols_list, soundex_cols_list
    FROM TABLE(FLATTEN(INPUT => IN_FUZZY_CONFIG:blocking_columns)) c
    WHERE REGEXP_LIKE(c.value:column::string,'^[A-Za-z_][A-Za-z0-9_]*$');

    SELECT
      LISTAGG('COALESCE(' || QUOTE_IDENT(c.value:column::string) || ', '''')', '||'' ''||'),
      LISTAGG(QUOTE_IDENT(c.value:column::string), ', ')
    INTO compare_cols_list, compare_cols_log_list
    FROM TABLE(FLATTEN(INPUT => IN_FUZZY_CONFIG:compare_columns)) c
    WHERE REGEXP_LIKE(c.value:column::string,'^[A-Za-z_][A-Za-z0-9_]*$');

    IF blocking_cols_list IS NULL OR compare_cols_list IS NULL THEN
      RETURN OBJECT_CONSTRUCT('status','ERROR','message','Invalid or empty column configuration.');
    END IF;
  EXCEPTION WHEN OTHER THEN
    RETURN OBJECT_CONSTRUCT('status','ERROR','message','Invalid configuration format: '||SQLERRM);
  END;

  -- 5) Validate table and count rows
  BEGIN
    EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || table_ident INTO rec_scanned;
    EXECUTE IMMEDIATE 'SELECT COUNT(' || QUOTE_IDENT(IN_PRIMARY_KEY_COLUMN) || ') FROM ' || table_ident;
  EXCEPTION WHEN OTHER THEN
    BEGIN
      INSERT INTO dq_errors (
        error_timestamp_utc, check_run_id, procedure_name,
        sql_error_code, sql_error_message, stack_trace
      ) VALUES (
        CURRENT_TIMESTAMP(), run_id, 'sp_check_approximate_duplicates',
        SQLCODE, SQLERRM, GET_STACK_TRACE()
      );
    EXCEPTION WHEN OTHER THEN
      NULL;
    END;
    RETURN OBJECT_CONSTRUCT('status','ERROR','message','Table or column access failed: '||SQLERRM,'run_id',run_id);
  END;

  -- 6) Dry‑run shortcut
  IF IN_DRY_RUN THEN
    RETURN OBJECT_CONSTRUCT('status','DRY_RUN','run_id',run_id,'records_scanned',rec_scanned,'message','Dry run completed.');
  END IF;

  -- 7) Build expressions
  -- Blocking strategy:
  --   HASH    => fast exact block key on raw blocking column values
  --   SOUNDEX => phonetic bucketing (useful for noisy name data)
  block_key_expr := CASE
    WHEN blocking_method = SOUNDEX_METHOD THEN 'CONCAT_WS(''|'',' || soundex_cols_list || ')'
    ELSE 'TO_HEX(MD5(CONCAT_WS(''|'',' || blocking_cols_list || ')))'
  END;
  sim_expr := CASE
    WHEN sim_method = LEVENSHTEIN_METHOD THEN 'levenshtein_similarity(s1.compare_text,s2.compare_text)'
    ELSE 'jaccard_similarity(s1.compare_text,s2.compare_text)'
  END;

  -- 8) Tag query for observability
  EXECUTE IMMEDIATE 'ALTER SESSION SET QUERY_TAG = ''DQ_APPROX_FUZZY_' || run_id || '''';

  -- 9) Build main INSERT statement
  -- CTE `source` materializes one record per input row with:
  --   block_key    - grouping bucket
  --   compare_text - text to compare for similarity
  --   pk           - row identifier
  -- CTE `pairwise` self-joins within block_key and filters on threshold.
  sql_stmt :=
    'INSERT INTO dq_results (
       check_run_id, check_timestamp_utc, framework_version, check_name, severity,
       target_table_name, target_column_names, duplicate_group_id, row_identifier,
       confidence_score, record_count_in_group, details, records_scanned, warehouse_size, status,
       batch_run_id
     )
     WITH source AS (
       SELECT ' || block_key_expr || ' AS block_key,
              ' || compare_cols_list || ' AS compare_text,
              ' || QUOTE_IDENT(IN_PRIMARY_KEY_COLUMN) || ' AS pk
       FROM ' || table_ident ||
       CASE WHEN sample_percent_val < 100 THEN ' SAMPLE(' || sample_percent_val || ')' ELSE '' END || '
     ),
     pairwise AS (
       SELECT s1.pk AS pk1, s2.pk AS pk2, ' || sim_expr || ' AS sim
       FROM source s1
       JOIN source s2 ON s1.block_key = s2.block_key AND s1.pk < s2.pk
       QUALIFY sim >= ?
     )
     SELECT ?, ?, ?, ?, ?, ?, ?,
            SHA2(CONCAT_WS(''|'',CAST(pk1 AS STRING),CAST(pk2 AS STRING)),256),
            pk1, sim, 2,
            OBJECT_CONSTRUCT(''message'',''sim=''||TO_VARCHAR(sim),''pk2'',pk2),
            ?, CURRENT_WAREHOUSE(), ''SUCCESS'', ?
     FROM pairwise';

  -- 10) Execute main insert
  BEGIN
    EXECUTE IMMEDIATE sql_stmt
      USING threshold_val,
            run_id, start_time_utc, framework_version, check_name, severity,
            IN_TABLE_NAME, compare_cols_log_list, rec_scanned, IN_BATCH_RUN_ID;
  EXCEPTION WHEN OTHER THEN
    BEGIN
      INSERT INTO dq_errors (
        error_timestamp_utc, check_run_id, procedure_name,
        sql_error_code, sql_error_message, stack_trace
      ) VALUES (
        CURRENT_TIMESTAMP(), run_id, 'sp_check_approximate_duplicates',
        SQLCODE, SQLERRM, GET_STACK_TRACE()
      );
    EXCEPTION WHEN OTHER THEN
      NULL;
    END;
    RETURN OBJECT_CONSTRUCT('status','ERROR','message','Execution failed: '||SQLERRM,'run_id',run_id);
  END;

  -- 11) Success
  RETURN OBJECT_CONSTRUCT('status','SUCCESS','run_id',run_id,'records_scanned',rec_scanned);
END;
$$;
