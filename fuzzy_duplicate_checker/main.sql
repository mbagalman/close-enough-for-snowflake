-- =============================================================================
-- FILE:         main.sql
-- DESCRIPTION:  One-stop orchestration script for Close Enough for Snowflake
--               *AND* a fully-working 5-Minute Demo as promised in README.md.
--               Run via SnowSQL CLI so that the !source directives are honored:
--                   snowsql -f main.sql -D WORKING_DIR="path/to/fuzzy_duplicate_checker"
--
-- CHANGELOG:
--   2025-08-07  • Added demo table creation + population (DEMO_CUSTOMERS)
--               • Updated CALL block to point at the demo table and use the
--                 simplified 6-argument signature of sp_run_batch_checks v1.4.4
--   2026-02-28  • Aligned comments with current batch-runner version
--   2026-12-28  • Replaced synthetic demo rows with realistic near-duplicates so
--                 all three checks (fuzzy, exact-row, exact-key) produce findings
-- LICENSE:      MIT
-- =============================================================================

-- 0) Replace this with your repo’s root folder when invoking from CLI
!set variable_substitution=true
-- NOTE:
--   Do not define WORKING_DIR here; run_all.sh passes it with -D WORKING_DIR=...
--   so the script works even when invoked from outside the repo directory.

-- 1) Create/refresh DQ result and error tables
-- These tables are the framework's persistent output sink:
--   - dq_results: one row per duplicate finding
--   - dq_errors:  one row per caught procedure error
!source ${WORKING_DIR}/tables/setup_tables.sql

-- 2) Deploy fuzzy‑matching UDFs
-- The UDFs are called by sp_check_approximate_duplicates when sim_method is set.
!source ${WORKING_DIR}/udfs/fuzzy_udfs.sql

-- 3) Deploy validation helper
-- This procedure validates the fuzzy config object before heavy compute starts.
!source ${WORKING_DIR}/procedures/sp_validate_fuzzy_config.sql

-- 4) Deploy exact‑key duplicate check
!source ${WORKING_DIR}/procedures/sp_check_duplicate_keys.sql

-- 5) Deploy exact‑row duplicate check
!source ${WORKING_DIR}/procedures/sp_check_duplicate_rows.sql

-- 6) Deploy approximate (fuzzy) duplicate check
!source ${WORKING_DIR}/procedures/sp_check_approximate_duplicates.sql

-- 7) Deploy the batch runner (v1.4.4, 6‑arg signature)
-- Batch runner orchestrates all checks and returns a consolidated status payload.
!source ${WORKING_DIR}/procedures/sp_run_batch_checks.sql

-- -----------------------------------------------------------------------------
-- 8) *** DEMO SECTION ***  Create & populate a sample table (DEMO_CUSTOMERS)
-- -----------------------------------------------------------------------------
-- Feel free to comment out this entire block if you want to point the checks at
-- an existing production table instead.
-- Note: TEMP table lifetime is the current Snowflake session only.

CREATE OR REPLACE TEMP TABLE DEMO_CUSTOMERS (
    ID              NUMBER,
    CUSTOMER_NAME   STRING,
    EMAIL           STRING,
    STATE           STRING,
    PHONE           STRING
);

-- Populate with 15 realistic customer rows containing deliberate duplicates:
--   - Fuzzy near-duplicates (typos/spelling variants within the same STATE):
--       IDs 1 & 2 ("John Smith" / "Jon Smith"),
--       IDs 3 & 4 ("Alice Brown" / "Alicia Brown"),
--       IDs 5 & 6 ("Robert Miller" / "Robart Miller")
--   - Exact duplicate row (accidental double-insert):
--       IDs 7 & 8 ("Maria Garcia", identical across all non-PK columns)
--   - Exact duplicate key (same CUSTOMER_NAME, different email/phone):
--       IDs 9 & 10 ("David Lee")
--   - Clean distinct rows (should produce no false positives):
--       IDs 11–15
INSERT INTO DEMO_CUSTOMERS (ID, CUSTOMER_NAME, EMAIL, STATE, PHONE) VALUES
    (1,  'John Smith',    'john.smith@example.com', 'TX', '555-0101'),
    (2,  'Jon Smith',     'jsmith@example.com',     'TX', '555-0102'),
    (3,  'Alice Brown',   'alice.b@example.com',    'CA', '555-0201'),
    (4,  'Alicia Brown',  'alicia.b@example.com',   'CA', '555-0202'),
    (5,  'Robert Miller', 'rmiller@example.com',    'NY', '555-0301'),
    (6,  'Robart Miller', 'rob.miller@example.com', 'NY', '555-0302'),
    (7,  'Maria Garcia',  'mgarcia@example.com',    'FL', '555-0401'),
    (8,  'Maria Garcia',  'mgarcia@example.com',    'FL', '555-0401'),
    (9,  'David Lee',     'david.lee@example.com',  'WA', '555-0501'),
    (10, 'David Lee',     'dlee.work@example.com',  'WA', '555-0502'),
    (11, 'Priya Patel',   'priya@example.com',      'TX', '555-0601'),
    (12, 'Kevin OConnor', 'kevin@example.com',      'CA', '555-0602'),
    (13, 'Hannah Brooks', 'hannah@example.com',     'NY', '555-0603'),
    (14, 'Samuel Wright', 'sam@example.com',        'FL', '555-0604'),
    (15, 'Chloe Kim',     'chloe@example.com',      'WA', '555-0605');

-- -----------------------------------------------------------------------------
-- 9) Run all checks against the demo table
-- -----------------------------------------------------------------------------
-- sp_run_batch_checks parameters:
--   1) target table name                'DEMO_CUSTOMERS'
--   2) primary-key column               'ID'
--   3) fuzzy config (OBJECT)            see below
--   4) database name (NULL = current)
--   5) schema name   (NULL = current)
--   6) dry-run flag  (FALSE = actually write dq_results)
--
-- The fuzzy config shape expected by this framework is:
--   'blocking_columns': ARRAY_CONSTRUCT(OBJECT_CONSTRUCT('column','COL_A'), ...)
--   'compare_columns':  ARRAY_CONSTRUCT(OBJECT_CONSTRUCT('column','COL_B'), ...)

CALL sp_run_batch_checks(
    'DEMO_CUSTOMERS',      -- IN_TABLE_NAME
    'ID',                  -- IN_PRIMARY_KEY_COLUMN
    OBJECT_CONSTRUCT(
        'blocking_columns', ARRAY_CONSTRUCT(OBJECT_CONSTRUCT('column','STATE')),
        'compare_columns',  ARRAY_CONSTRUCT(OBJECT_CONSTRUCT('column','CUSTOMER_NAME')),
        'threshold',        0.80,
        'blocking_method',  'HASH',
        'sim_method',       'LEVENSHTEIN',
        'sample_percent',   100
    ),
    NULL,                  -- current database
    NULL,                  -- current schema
    FALSE                  -- not a dry-run
);

-- -----------------------------------------------------------------------------
-- End of demo.  Inspect DQ_RESULTS and DQ_ERRORS tables to see what happened.
-- =============================================================================
