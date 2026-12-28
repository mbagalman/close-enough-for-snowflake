-- =================================================================================================
-- SCRIPT:         CHECK_TABLE_NULLS (v1.0 - Release)
-- DESCRIPTION:    Profiles NULLs by column for a given table, efficiently.
--
-- WHAT THIS DOES (in plain English):
--   1) Figures out which table you mean (db/schema/table), safely.
--   2) Figures out an approximate row count (or uses your override).
--   3) Optionally SYSTEM-samples the table if it’s huge (block sampling).
--   4) In ONE pass over the table, counts non-NULL values per column.
--   5) Converts those non-NULL counts into NULL counts + % NULL.
--   6) Assigns severity levels based on thresholds you provide.
--   7) Returns a result table + a summary row.
--
-- WHY THIS IS “FAST” (Snowflake-specific):
--   - We do a single scan with COUNT(*) and COUNT(col) for every column.
--   - Then UNPIVOT turns the wide “counts” row into tidy “one row per column.”
--   - Optional SYSTEM sampling is block-level (micro-partition-ish) and cheap-ish.
--
-- NOTE ON “DATA SCIENCE”:
--   - This is a *data quality profiling* check (completeness).
--   - No model will save you if half your “critical” feature is NULL. Sorry.
-- =================================================================================================

CREATE OR REPLACE PROCEDURE CHECK_TABLE_NULLS(
    -- Required: the table name (without schema/db unless you pass those separately)
    TABLE_NAME VARCHAR,

    -- Optional: schema + database (defaults to CURRENT_SCHEMA/CURRENT_DATABASE)
    TABLE_SCHEMA VARCHAR DEFAULT NULL,
    TABLE_DATABASE VARCHAR DEFAULT NULL,

    -- Optional: if you *already* know row count, you can provide it to avoid metadata lookup
    ROW_COUNT_OVERRIDE NUMBER DEFAULT NULL,

    -- If table row count exceeds this and USE_SAMPLING = FALSE, we auto-sample
    AUTO_SAMPLE_ROW_LIMIT NUMBER DEFAULT 10000000000,

    -- If FALSE, we hide PASS rows (i.e., columns with 0 NULLs) to reduce noise
    SHOW_PASSING_COLUMNS BOOLEAN DEFAULT FALSE,

    -- Regex pattern to exclude columns by name (e.g., '^(CREATED_|UPDATED_)')
    EXCLUDE_COLUMN_PATTERN VARCHAR DEFAULT NULL,

    -- If TRUE, we force sampling regardless of table size
    USE_SAMPLING BOOLEAN DEFAULT FALSE,

    -- Target sample size in rows (converted to a SYSTEM sampling %)
    SAMPLE_ROWS INTEGER DEFAULT 100000,

    -- Thresholds for severity classification (based on % NULL)
    NULL_WARNING_THRESHOLD FLOAT DEFAULT 5.0,
    NULL_ERROR_THRESHOLD FLOAT DEFAULT 20.0,
    NULL_CRITICAL_THRESHOLD FLOAT DEFAULT 50.0
)
RETURNS TABLE (
    TABLE_FQN VARCHAR,          -- Fully qualified table name as a string
    CHECK_TYPE VARCHAR,         -- e.g., completeness_null_check
    COLUMN_NAME VARCHAR,        -- column or '-- SUMMARY --'
    ISSUE_COUNT NUMBER,         -- number of NULLs
    ISSUE_PERCENTAGE FLOAT,     -- % NULLs in scanned rows
    SEVERITY_LEVEL VARCHAR,     -- PASS/WARNING/ERROR/CRITICAL/INFO
    DETAILS VARIANT             -- extra context (rows scanned, ordinal position, etc.)
)
LANGUAGE SQL
EXECUTE AS CALLER
AS
$$
DECLARE
    -- ---------------------------------------------------------------------------------------------
    -- Identifier governance: decide what DB/Schema to use.
    -- We default to CURRENT_* to reduce user friction and avoid “it works on my laptop” moments.
    -- ---------------------------------------------------------------------------------------------
    TABLE_SCHEMA_CLEAN   VARCHAR := COALESCE(TABLE_SCHEMA, CURRENT_SCHEMA());
    TABLE_DATABASE_CLEAN VARCHAR := COALESCE(TABLE_DATABASE, CURRENT_DATABASE());

    -- Human-readable FQN and safely-quoted FQN for dynamic SQL
    TABLE_FQN_STRING VARCHAR;
    TABLE_FQN_SAFE   VARCHAR;

    -- Dynamic SQL bits we’ll assemble
    QUERY            VARCHAR;
    COL_SELECT_LIST  VARCHAR := '';   -- e.g., COUNT("COL1") AS "COL1", COUNT("COL2") AS "COL2", ...
    COL_UNPIVOT_LIST VARCHAR := '';   -- e.g., "COL1", "COL2", ...

    -- Execution controls / metadata
    START_TIME        TIMESTAMP_NTZ;
    SAMPLING_CLAUSE   VARCHAR := '';  -- e.g., ' SAMPLE SYSTEM (0.5)'
    PERFORMANCE_NOTE  VARCHAR := 'Full Scan';
    CHECK_TYPE        VARCHAR := 'completeness_null_check';
    ACTUAL_ROW_COUNT  NUMBER;
    SAMPLE_PCT        FLOAT;

    -- Session hygiene: we set a query_tag and put it back like responsible adults.
    OLD_TAG VARCHAR DEFAULT '';
BEGIN
    START_TIME := CURRENT_TIMESTAMP();

    -- ---------------------------------------------------------------------------------------------
    -- 0) Input sanitation
    -- Treat empty/whitespace-only patterns as NULL so we don’t have to special-case later.
    -- (Because apparently humans love entering “   ” and calling it a parameter.)
    -- ---------------------------------------------------------------------------------------------
    EXCLUDE_COLUMN_PATTERN := NULLIF(TRIM(EXCLUDE_COLUMN_PATTERN), '');

    -- ---------------------------------------------------------------------------------------------
    -- 1) Session hygiene: capture existing tag so we can restore it later
    -- Query tags help with observability: “What ran? Who ran it? Why are credits crying?”
    -- ---------------------------------------------------------------------------------------------
    SHOW PARAMETERS LIKE 'QUERY_TAG' IN SESSION;
    SELECT "value" INTO :OLD_TAG FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())) LIMIT 1;

    ALTER SESSION SET QUERY_TAG = 'CHECK_TABLE_NULLS_PROFILE';

    -- ---------------------------------------------------------------------------------------------
    -- 2) Identifier setup
    -- We build:
    --   TABLE_FQN_STRING: nice readable "DB.SCHEMA.TABLE"
    --   TABLE_FQN_SAFE:   safely quoted identifier for FROM clause (handles weird names)
    -- ---------------------------------------------------------------------------------------------
    TABLE_FQN_STRING := TABLE_DATABASE_CLEAN || '.' || TABLE_SCHEMA_CLEAN || '.' || TABLE_NAME;

    -- Safe quoting for the FROM clause.
    -- We escape embedded double quotes by doubling them, per SQL identifier rules.
    TABLE_FQN_SAFE :=
        '"' || REPLACE(TABLE_DATABASE_CLEAN, '"', '""') || '"."' ||
               REPLACE(TABLE_SCHEMA_CLEAN,   '"', '""') || '"."' ||
               REPLACE(TABLE_NAME,           '"', '""') || '"';

    -- ---------------------------------------------------------------------------------------------
    -- 3) Row count retrieval
    -- We prefer the override if provided; otherwise use INFORMATION_SCHEMA.TABLES row_count.
    -- NOTE: This row_count can be approximate/stale in some cases. For profiling, that’s fine.
    -- If you want perfection, you can pay for it with COUNT(*). Your credits, your call.
    -- ---------------------------------------------------------------------------------------------
    IF (ROW_COUNT_OVERRIDE IS NOT NULL) THEN
        ACTUAL_ROW_COUNT := ROW_COUNT_OVERRIDE;
    ELSE
        SELECT ROW_COUNT INTO :ACTUAL_ROW_COUNT
        FROM INFORMATION_SCHEMA.TABLES
        WHERE TABLE_CATALOG = :TABLE_DATABASE_CLEAN
          AND TABLE_SCHEMA  = :TABLE_SCHEMA_CLEAN
          AND TABLE_NAME    = :TABLE_NAME;

        ACTUAL_ROW_COUNT := COALESCE(ACTUAL_ROW_COUNT, 0);
    END IF;

    -- If it’s empty, call it what it is.
    IF (ACTUAL_ROW_COUNT = 0) THEN
        PERFORMANCE_NOTE := 'Empty Table';
    END IF;

    -- ---------------------------------------------------------------------------------------------
    -- 4) Sampling strategy
    -- Snowflake “SAMPLE SYSTEM (pct)” samples blocks, not rows.
    -- That’s great for speed, but if pct is too tiny, you can miss all blocks on small tables.
    -- We clamp to a floor of 0.01% to reduce “sampled nothing” sadness.
    --
    -- Auto-sampling triggers when table is very large (AUTO_SAMPLE_ROW_LIMIT) unless USE_SAMPLING
    -- explicitly says otherwise.
    -- ---------------------------------------------------------------------------------------------
    IF ((NOT USE_SAMPLING AND ACTUAL_ROW_COUNT > AUTO_SAMPLE_ROW_LIMIT) OR USE_SAMPLING) THEN
        IF (ACTUAL_ROW_COUNT > 0) THEN
            SAMPLE_PCT := LEAST(100.0, GREATEST(0.01, (SAMPLE_ROWS * 100.0 / ACTUAL_ROW_COUNT)));
            SAMPLING_CLAUSE := ' SAMPLE SYSTEM (' || ROUND(SAMPLE_PCT, 4) || ')';
            PERFORMANCE_NOTE := 'System Sampling (' || ROUND(SAMPLE_PCT, 4) || '%)';
        END IF;
    END IF;

    -- ---------------------------------------------------------------------------------------------
    -- 5) Dynamic column loop
    -- Goal: build two comma-separated lists:
    --   A) COL_SELECT_LIST:  COUNT("col") AS "col"  for every column
    --   B) COL_UNPIVOT_LIST: "col" for UNPIVOT
    --
    -- Why alias the COUNT() as the column name?
    --   Because UNPIVOT becomes much simpler: it can directly output column_name + value.
    --
    -- IMPORTANT: The filter logic here MUST match the filter logic in meta_data CTE later.
    -- If they drift, you’ll end up trying to join mismatched column sets and you’ll have a bad day.
    -- ---------------------------------------------------------------------------------------------
    FOR rec IN (
        SELECT column_name, ordinal_position
        FROM INFORMATION_SCHEMA.COLUMNS
        WHERE table_catalog = :TABLE_DATABASE_CLEAN
          AND table_schema  = :TABLE_SCHEMA_CLEAN
          AND table_name    = :TABLE_NAME
          AND (:EXCLUDE_COLUMN_PATTERN IS NULL OR NOT REGEXP_LIKE(column_name, :EXCLUDE_COLUMN_PATTERN))
        ORDER BY ordinal_position
    ) DO
        -- Safely quote column identifiers (handles spaces, reserved words, and… questionable choices)
        LET col_safe := '"' || REPLACE(rec.column_name, '"', '""') || '"';

        -- Build SELECT list: COUNT("col") AS "col"
        IF (COL_SELECT_LIST != '') THEN COL_SELECT_LIST := COL_SELECT_LIST || ', '; END IF;
        COL_SELECT_LIST := COL_SELECT_LIST || 'COUNT(' || col_safe || ') AS ' || col_safe;

        -- Build UNPIVOT list: "col"
        IF (COL_UNPIVOT_LIST != '') THEN COL_UNPIVOT_LIST := COL_UNPIVOT_LIST || ', '; END IF;
        COL_UNPIVOT_LIST := COL_UNPIVOT_LIST || col_safe;
    END FOR;

    -- If everything got excluded (or table is bizarre), bail gracefully.
    IF (COL_SELECT_LIST = '') THEN
        ALTER SESSION SET QUERY_TAG = :OLD_TAG;
        RETURN TABLE(
            SELECT
                'ERROR',
                'NO_COLUMNS',
                'No columns found',
                0,
                0.0,
                'CRITICAL',
                OBJECT_CONSTRUCT('error', 'Table has no columns or all were excluded')
        );
    END IF;

    -- ---------------------------------------------------------------------------------------------
    -- 6) Construct optimized query (dynamic SQL)
    --
    -- Big picture:
    --   meta_data   : list of columns (and their ordinal position / nullability)
    --   raw_counts  : ONE row with total_rows_scanned + COUNT(col) for each column
    --   unpivoted   : turn the wide row into (column_name, non_null_count, total_rows_scanned)
    --   calc_stats  : compute NULL count + NULL %
    --   final_results: assign severity + pack details
    --   summary_stats: total nulls across all columns, etc.
    --
    -- Security note:
    --   User inputs for metadata filters are bound variables (?) to avoid injection.
    --   The FROM clause uses TABLE_FQN_SAFE which is safely-quoted identifier construction.
    --
    -- Snark note:
    --   Yes, this is a lot of machinery to answer “how many NULLs?”
    --   But it’s cheaper than discovering the problem in production dashboards at 9:01am.
    -- ---------------------------------------------------------------------------------------------
    QUERY := '
    WITH meta_data AS (
        -- Mirrors the cursor loop filters above to keep column sets identical.
        SELECT
            COLUMN_NAME AS col_name,
            IS_NULLABLE,
            ORDINAL_POSITION AS ord
        FROM INFORMATION_SCHEMA.COLUMNS
        WHERE TABLE_CATALOG = ?
          AND TABLE_SCHEMA  = ?
          AND TABLE_NAME    = ?
          AND (? IS NULL OR NOT REGEXP_LIKE(COLUMN_NAME, ?))
    ),
    raw_counts AS (
        -- One scan, one row. COUNT(col) ignores NULLs, which is exactly what we want.
        SELECT
            COUNT(*) AS total_rows_scanned,
            ' || COL_SELECT_LIST || '
        FROM ' || TABLE_FQN_SAFE || SAMPLING_CLAUSE || '
    ),
    unpivoted AS (
        -- Convert wide counts into tidy long format: one row per column.
        SELECT
            column_name,
            non_null_count,
            total_rows_scanned
        FROM raw_counts
        UNPIVOT (non_null_count FOR column_name IN (' || COL_UNPIVOT_LIST || '))
    ),
    calc_stats AS (
        -- NULLs = total_rows - non_null_count. Elementary, dear Watson.
        SELECT
            ''' || CHECK_TYPE || ''' AS check_type,
            u.column_name,
            (u.total_rows_scanned - u.non_null_count) AS issue_count,
            m.ord AS ordinal_position,
            u.total_rows_scanned,
            CASE
                WHEN u.total_rows_scanned = 0 THEN 0
                ELSE ROUND(((u.total_rows_scanned - u.non_null_count) * 100.0 / u.total_rows_scanned), 4)
            END AS issue_percentage,
            m.is_nullable
        FROM unpivoted u
        JOIN meta_data m ON u.column_name = m.col_name
    ),
    final_results AS (
        SELECT
            check_type,
            column_name,
            issue_count,
            issue_percentage,
            CASE
                WHEN issue_count = 0 THEN ''PASS''
                WHEN issue_percentage >= ? THEN ''CRITICAL''
                WHEN issue_percentage >= ? THEN ''ERROR''
                WHEN issue_percentage >= ? THEN ''WARNING''
                ELSE ''PASS''
            END AS severity_level,
            OBJECT_CONSTRUCT(
                ''null_count'', issue_count,
                ''total_rows_scanned'', total_rows_scanned,
                ''ordinal_position'', ordinal_position
            ) AS details,
            ordinal_position
        FROM calc_stats
    ),
    summary_stats AS (
        -- Summarize across columns (useful for a quick "how bad is it" gut check)
        SELECT
            SUM(issue_count) as total_nulls,
            COUNT(*) as cols_analyzed,
            MAX(details:total_rows_scanned::NUMBER) as scan_count
        FROM final_results
    )

    -- Output per-column rows
    SELECT
        ?::VARCHAR AS table_fqn,
        check_type::VARCHAR,
        column_name::VARCHAR,
        issue_count::NUMBER,
        issue_percentage::FLOAT,
        severity_level::VARCHAR,
        details::VARIANT
    FROM final_results
    WHERE ' || IFF(SHOW_PASSING_COLUMNS, 'TRUE', 'severity_level NOT IN (''PASS'')') || '

    UNION ALL

    -- Output one summary row at the end
    SELECT
        ?::VARCHAR AS table_fqn,
        ''' || CHECK_TYPE || '''::VARCHAR,
        ''-- SUMMARY --''::VARCHAR,
        total_nulls::NUMBER,
        CASE
            WHEN (scan_count * cols_analyzed) = 0 THEN 0::FLOAT
            ELSE ((total_nulls * 100.0) / (scan_count * cols_analyzed))::FLOAT
        END,
        ''INFO''::VARCHAR,
        OBJECT_CONSTRUCT(
            ''columns_analyzed'', cols_analyzed,
            ''total_nulls'', total_nulls,
            ''scanned_rows'', scan_count,
            ''check_timestamp'', ?::TIMESTAMP_NTZ,
            ''performance_note'', ?::VARCHAR
        )::VARIANT
    FROM summary_stats';

    -- ---------------------------------------------------------------------------------------------
    -- 7) Execute dynamic SQL with bind variables
    -- The question marks (?) in QUERY map to these values, in order.
    -- Bind variables = safer + more consistent execution (and less “oops I injected a quote”).
    -- ---------------------------------------------------------------------------------------------
    LET res RESULTSET := (EXECUTE IMMEDIATE :QUERY USING (
        TABLE_DATABASE_CLEAN,     -- 1) meta_data: TABLE_CATALOG
        TABLE_SCHEMA_CLEAN,       -- 2) meta_data: TABLE_SCHEMA
        TABLE_NAME,               -- 3) meta_data: TABLE_NAME
        EXCLUDE_COLUMN_PATTERN,   -- 4) meta_data: pattern null-check
        EXCLUDE_COLUMN_PATTERN,   -- 5) meta_data: regex itself
        NULL_CRITICAL_THRESHOLD,  -- 6) severity: CRITICAL cutoff
        NULL_ERROR_THRESHOLD,     -- 7) severity: ERROR cutoff
        NULL_WARNING_THRESHOLD,   -- 8) severity: WARNING cutoff
        TABLE_FQN_STRING,         -- 9) output: per-column table_fqn
        TABLE_FQN_STRING,         -- 10) output: summary table_fqn
        START_TIME,               -- 11) output: summary timestamp
        PERFORMANCE_NOTE          -- 12) output: summary performance note (Full Scan vs Sampling)
    ));

    -- Restore session state (be a good citizen)
    ALTER SESSION SET QUERY_TAG = :OLD_TAG;

    RETURN TABLE(res);

EXCEPTION
    WHEN OTHER THEN
        -- Even on failure, restore query tag so we don’t leave session junk behind.
        ALTER SESSION SET QUERY_TAG = :OLD_TAG;

        -- Return a row matching the procedure’s RETURNS TABLE signature
        -- (Because callers like consistent schemas. Unlike your upstream “events” table.)
        RETURN TABLE(
            SELECT
                'ERROR'::VARCHAR AS TABLE_FQN,
                'FATAL'::VARCHAR AS CHECK_TYPE,
                SQLERRM::VARCHAR AS COLUMN_NAME,
                0::NUMBER AS ISSUE_COUNT,
                0::FLOAT AS ISSUE_PERCENTAGE,
                'CRITICAL'::VARCHAR AS SEVERITY_LEVEL,
                OBJECT_CONSTRUCT('sqlstate', SQLSTATE, 'query_tag_restored', :OLD_TAG)::VARIANT AS DETAILS
        );
END;
$$;

-----------------------------------------------------------------------------------------------
-- OPTIONAL ALTERNATIVE (commented out)
-- If you just want *metadata-maintained* null counts (fast/cheap), you can do something like:
-- Caveat: depends on what Snowflake has tracked/updated; may not match a real scan.
-----------------------------------------------------------------------------------------------
/*
SELECT
    t1.table_name,
    t1.column_name,
    t1.null_count, -- Metadata-maintained count
    t2.row_count,  -- Metadata-maintained count
    (t1.null_count / NULLIF(t2.row_count, 0)) * 100 AS null_percentage
FROM INFORMATION_SCHEMA.COLUMNS t1
JOIN INFORMATION_SCHEMA.TABLES t2
  ON t1.table_catalog = t2.table_catalog
 AND t1.table_schema  = t2.table_schema
 AND t1.table_name    = t2.table_name
WHERE t1.table_name = 'YOUR_TABLE';
*/