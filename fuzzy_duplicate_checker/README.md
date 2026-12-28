# Close Enough for Snowflake ❄️

Find and flag duplicate records in your Snowflake tables. The framework ships three stored procedures that detect different *kinds* of duplicates — **exact key matches**, **exact row matches**, and **approximate (fuzzy) matches** — then log every finding to a pair of easy-to-query tables.

---

## Table of Contents

1. [Prerequisites](#prerequisites)
2. [Quick Start — 5-Minute Demo](#quick-start--5-minute-demo)
3. [Repository Layout](#repository-layout)
4. [Manual Deployment (no shell script)](#manual-deployment-no-shell-script)
5. [Running Checks on Your Own Table](#running-checks-on-your-own-table)
6. [The Fuzzy Config Object](#the-fuzzy-config-object)
7. [Understanding the Three Check Types](#understanding-the-three-check-types)
8. [Output Tables Reference](#output-tables-reference)
9. [Reading the Batch Return Object](#reading-the-batch-return-object)
10. [Calling Individual Procedures](#calling-individual-procedures)
11. [Identifier Naming Rules](#identifier-naming-rules)
12. [Troubleshooting](#troubleshooting)
13. [License](#license)

---

## Prerequisites

| Requirement | Notes |
|---|---|
| **SnowSQL CLI** *(optional)* | Used by `run_all.sh` and `main.sql` for one-command deployment. Not required if deploying via Snowsight worksheets or Snowflake Git Integration. [Install guide](https://docs.snowflake.com/en/user-guide/snowsql-install-config). |
| **Snowflake privileges** | `USAGE` on the target database & schema; `CREATE TABLE`, `CREATE FUNCTION`, `CREATE PROCEDURE` on the schema. |
| **Table & column naming** | Standard Snowflake identifiers only (`A-Z`, `a-z`, `0-9`, `_`; must start with a letter or `_`). See [Identifier Naming Rules](#identifier-naming-rules). |

---

## Quick Start — 5-Minute Demo

```bash
# 1. Clone the repo and enter the deduper package
git clone https://github.com/mbagalman/close-enough-for-snowflake.git
cd close-enough-for-snowflake/fuzzy_duplicate_checker

# 2. Make the wrapper executable
chmod +x run_all.sh

# 3. Deploy everything and run the built-in demo
./run_all.sh                  # uses your default SnowSQL connection
./run_all.sh -c my_conn       # or specify a named connection profile
```

> `run_all.sh` is location-independent — it resolves its own directory — so you can also run it
> by path from the repo root without `cd`-ing: `./fuzzy_duplicate_checker/run_all.sh`.

The script deploys all tables, UDFs, and procedures to whatever database and schema your SnowSQL session is configured for, then creates a `DEMO_CUSTOMERS` table with intentional duplicates and immediately runs all three checks against it.

After it finishes, inspect the results in Snowflake:

```sql
-- One row per duplicate finding
SELECT * FROM dq_results ORDER BY check_timestamp_utc DESC;

-- Any errors caught during the run
SELECT * FROM dq_errors ORDER BY error_timestamp_utc DESC;
```

---

## Repository Layout

```
fuzzy_duplicate_checker/
├── run_all.sh                              # Bash wrapper: deploy + demo
├── main.sql                                # SnowSQL orchestration script
├── tables/
│   └── setup_tables.sql                    # Creates dq_results and dq_errors
├── udfs/
│   └── fuzzy_udfs.sql                      # jaccard_similarity, levenshtein_similarity
└── procedures/
    ├── sp_validate_fuzzy_config.sql         # Internal config validator
    ├── sp_check_duplicate_keys.sql          # Exact-key duplicate check
    ├── sp_check_duplicate_rows.sql          # Exact-row duplicate check
    ├── sp_check_approximate_duplicates.sql  # Fuzzy duplicate check
    └── sp_run_batch_checks.sql             # Batch runner (main entry point)
```

---

## Manual Deployment (no shell script)

If you prefer to deploy without the shell script, run `main.sql` directly through SnowSQL from the
`fuzzy_duplicate_checker/` directory:

```bash
snowsql -f main.sql -D WORKING_DIR="$(pwd)"
```

Or execute each file in order inside any Snowflake SQL client (such as a Snowsight worksheet):

```sql
-- 1. Tables
-- (run tables/setup_tables.sql)

-- 2. UDFs
-- (run udfs/fuzzy_udfs.sql)

-- 3. Procedures — order matters: validator before the others
-- (run procedures/sp_validate_fuzzy_config.sql)
-- (run procedures/sp_check_duplicate_keys.sql)
-- (run procedures/sp_check_duplicate_rows.sql)
-- (run procedures/sp_check_approximate_duplicates.sql)
-- (run procedures/sp_run_batch_checks.sql)
```

### Deploy via Snowflake Git Integration (no CLI, no local clone)

If your Snowflake account has a Git API integration configured, you can mount the public repo
directly inside Snowflake and execute the files in order:

```sql
CREATE OR REPLACE GIT REPOSITORY close_enough_repo
  API_INTEGRATION = <your_git_api_integration>
  ORIGIN = 'https://github.com/mbagalman/close-enough-for-snowflake.git';

EXECUTE IMMEDIATE FROM @close_enough_repo/branches/main/fuzzy_duplicate_checker/tables/setup_tables.sql;
EXECUTE IMMEDIATE FROM @close_enough_repo/branches/main/fuzzy_duplicate_checker/udfs/fuzzy_udfs.sql;
EXECUTE IMMEDIATE FROM @close_enough_repo/branches/main/fuzzy_duplicate_checker/procedures/sp_validate_fuzzy_config.sql;
EXECUTE IMMEDIATE FROM @close_enough_repo/branches/main/fuzzy_duplicate_checker/procedures/sp_check_duplicate_keys.sql;
EXECUTE IMMEDIATE FROM @close_enough_repo/branches/main/fuzzy_duplicate_checker/procedures/sp_check_duplicate_rows.sql;
EXECUTE IMMEDIATE FROM @close_enough_repo/branches/main/fuzzy_duplicate_checker/procedures/sp_check_approximate_duplicates.sql;
EXECUTE IMMEDIATE FROM @close_enough_repo/branches/main/fuzzy_duplicate_checker/procedures/sp_run_batch_checks.sql;
```

All objects are created with `CREATE OR REPLACE`, so re-running is safe.

---

## Running Checks on Your Own Table

`sp_run_batch_checks` is the primary entry point. It runs all three checks in sequence and returns a consolidated result.

### Signature

```sql
CALL sp_run_batch_checks(
    IN_TABLE_NAME          VARCHAR,           -- Table to check (required)
    IN_PRIMARY_KEY_COLUMN  VARCHAR,           -- Unique row identifier column (required)
    IN_FUZZY_CONFIG        OBJECT,            -- Fuzzy check configuration (required)
    IN_DB_NAME             VARCHAR DEFAULT NULL,   -- Database (NULL = current session DB)
    IN_SCHEMA_NAME         VARCHAR DEFAULT NULL,   -- Schema   (NULL = current session schema)
    IN_DRY_RUN             BOOLEAN DEFAULT FALSE   -- TRUE = run checks but do NOT write to dq_results
);
```

### Example

```sql
CALL sp_run_batch_checks(
    'CUSTOMERS',
    'CUSTOMER_ID',
    OBJECT_CONSTRUCT(
        'blocking_columns', ARRAY_CONSTRUCT(OBJECT_CONSTRUCT('column', 'LAST_NAME')),
        'compare_columns',  ARRAY_CONSTRUCT(OBJECT_CONSTRUCT('column', 'FULL_NAME')),
        'threshold',        0.85,
        'blocking_method',  'HASH',       -- group candidates with identical HASH(LAST_NAME)
        'sim_method',       'JACCARD',    -- score pairs by Jaccard token similarity
        'sample_percent',   100           -- 100 = scan the whole table; lower = faster
    ),
    NULL,    -- current database
    NULL,    -- current schema
    FALSE    -- write findings to dq_results
);
```

### How batch mode selects key columns

The **Exact Key** check needs a list of business-key columns to search for duplicates within. The batch runner derives this list automatically from the fuzzy config:

1. It takes column names from `compare_columns`, excluding `IN_PRIMARY_KEY_COLUMN`.
2. If that list is empty, it falls back to `blocking_columns`, again excluding `IN_PRIMARY_KEY_COLUMN`.

If you need the Exact Key check to use a completely different set of columns, call `sp_check_duplicate_keys` directly (see [Calling Individual Procedures](#calling-individual-procedures)).

---

## The Fuzzy Config Object

The `IN_FUZZY_CONFIG` parameter is a Snowflake `OBJECT` (JSON). The table below lists every supported key.

| Key | Type | Required | Default | Description |
|---|---|---|---|---|
| `blocking_columns` | `ARRAY` of `OBJECT` | ✅ | — | Columns used to group rows into candidate blocks before pairwise comparison. Each element must be `OBJECT_CONSTRUCT('column', 'COL_NAME')`. |
| `compare_columns` | `ARRAY` of `OBJECT` | ✅ | — | Columns whose text content is compared for similarity within each block. Same element format as `blocking_columns`. |
| `threshold` | `FLOAT` | ✅ | — | Minimum similarity score (0 < threshold ≤ 1) for a pair to be reported as a duplicate. |
| `blocking_method` | `VARCHAR` | ❌ | `'HASH'` | How blocks are formed. `'HASH'` = exact match on block key; `'SOUNDEX'` = phonetic grouping. |
| `sim_method` | `VARCHAR` | ❌ | `'JACCARD'` | Pairwise similarity function. `'JACCARD'` = token overlap; `'LEVENSHTEIN'` = character edit distance. |
| `sample_percent` | `FLOAT` | ❌ | `100` | Percentage of rows to sample before matching (1–100). Lower values speed up large tables at the cost of coverage. |

> **Column name format:** Each `blocking_columns` and `compare_columns` element must be
> `OBJECT_CONSTRUCT('column', 'MY_COLUMN_NAME')` — not a plain string.

---

## Understanding the Three Check Types

| Check | Finds | Severity logged |
|---|---|---|
| **Exact Key** | Rows sharing identical values in one or more business-key columns (e.g., duplicate email addresses, duplicate SSNs). | `CRITICAL` |
| **Exact Row** | Rows that are 100% identical across every non-primary-key column (e.g., an accidental double-insert). | `WARNING` |
| **Fuzzy** | Row *pairs* whose text similarity meets or exceeds the configured threshold (e.g., misspelled names, transposed words). | `WARNING` |

### How fuzzy matching works

1. **Blocking** — Rows are grouped by a *block key* so only plausible candidates are compared, avoiding an O(n²) full cross-join.
   - `HASH` blocking: rows are grouped if their block-column values hash identically.
   - `SOUNDEX` blocking: rows are grouped if their block-column values sound alike.
2. **Pairwise scoring** — Every pair of rows within a block is scored:
   - `JACCARD`: proportion of shared tokens (words) between the two concatenated compare-column strings.
   - `LEVENSHTEIN`: normalized edit distance (1 − distance/max_length).
3. **Filtering** — Only pairs with a score ≥ `threshold` are written to `dq_results`.

> **Output shape — fuzzy results are pairwise.** Each fuzzy finding is one matching **pair** of
> rows, not a resolved cluster. `record_count_in_group` is always `2`; `duplicate_group_id`
> identifies the pair (a hash of both PKs); `row_identifier` holds one PK and `details:pk2` the
> other. A true 3-or-more-member duplicate set therefore shows up as several overlapping pairs
> (A–B, A–C, B–C). To reconstruct full clusters today, treat the pairs as graph edges and
> compute connected components yourself. First-class cluster grouping is on the roadmap.
>
> (The **Exact Key** and **Exact Row** checks already emit true groups: one row per member, a
> stable per-group `duplicate_group_id`, and a real `record_count_in_group`.)

**Tip:** Fuzzy checks on large tables can be slow. Tune performance by:
- Adding a high-cardinality column to `blocking_columns` to create smaller blocks.
- Lowering `sample_percent` to scan a random subset of rows.

---

## Output Tables Reference

### `dq_results` — Duplicate findings

| Column | Type | Description |
|---|---|---|
| `check_run_id` | `VARCHAR` | UUID generated per individual procedure call. |
| `check_timestamp_utc` | `TIMESTAMP_TZ` | When the finding was recorded. |
| `framework_version` | `VARCHAR` | Version string reported by the procedure at runtime. |
| `check_name` | `VARCHAR` | `'Duplicate Keys Check'`, `'Duplicate Rows Check'`, or `'Approximate Duplicates Check'`. |
| `severity` | `VARCHAR` | `CRITICAL` (key check) or `WARNING` (row / fuzzy checks). |
| `target_table_name` | `VARCHAR` | Fully qualified name of the scanned table. |
| `target_column_names` | `VARCHAR` | Columns used by the check (key columns, or compare columns). |
| `duplicate_group_id` | `VARCHAR` | **Exact checks:** a stable hash identifying one duplicate group — group rows by it to see every member of a set. **Fuzzy check:** a per-*pair* hash of the two matched primary keys, **not** a whole-cluster id (see the note under "How fuzzy matching works"). |
| `row_identifier` | `VARCHAR` | Primary-key value for this row, so you can join back to your source table. **Fuzzy check:** this is one side of the matched pair; the partner's PK is in `details:pk2`. |
| `confidence_score` | `FLOAT` | `1.0` for exact checks; similarity score (0–1) for fuzzy checks. |
| `record_count_in_group` | `INT` | **Exact checks:** the true number of rows in the duplicate group. **Fuzzy check:** always `2` — each fuzzy finding is a single pair. |
| `details` | `VARIANT` | Extra JSON context — e.g. `{"message": "Exact duplicate row"}` for exact checks, or `{"message": "sim=…", "pk2": <partner PK>}` for fuzzy matches. |
| `records_scanned` | `INT` | Approximate number of rows the check scanned. |
| `warehouse_size` | `VARCHAR` | Snowflake warehouse size at run time. |
| `status` | `VARCHAR` | `SUCCESS`. |
| `batch_run_id` | `VARCHAR` | Links this finding to a specific `sp_run_batch_checks` call. `NULL` if the procedure was called directly. |

### `dq_errors` — Caught errors

| Column | Type | Description |
|---|---|---|
| `error_timestamp_utc` | `TIMESTAMP_TZ` | When the error was caught. |
| `check_run_id` | `VARCHAR` | Links back to the procedure invocation. |
| `procedure_name` | `VARCHAR` | Name of the procedure that caught the error. |
| `sql_error_code` | `VARCHAR` | Snowflake SQL error code. |
| `sql_error_message` | `VARCHAR` | Human-readable error message. |
| `stack_trace` | `VARIANT` | Stack trace captured at the point of failure. |

---

## Reading the Batch Return Object

`sp_run_batch_checks` returns a `VARIANT` with the following shape:

```json
{
  "batch_run_id":     "a1b2c3d4-...",
  "batch_start_utc":  "2026-02-28T10:00:00.000Z",
  "framework_version": "DQ-FRAME 3.2.7",
  "status":           "SUCCESS",
  "check_results": [
    { "status": "SUCCESS", "duplicates_found": 12, "records_scanned": 5000 },
    { "status": "SUCCESS", "duplicates_found": 0,  "records_scanned": 5000 },
    { "status": "SUCCESS", "duplicates_found": 3,  "records_scanned": 5000 }
  ]
}
```

| Field | Values | Description |
|---|---|---|
| `status` | `SUCCESS` / `COMPLETED_WITH_ERRORS` | `COMPLETED_WITH_ERRORS` means at least one check returned a non-success status. Check `check_results` and `dq_errors` for details. |
| `check_results` | Array of objects | One entry per check, in the order: fuzzy → rows → keys. |

When `IN_DRY_RUN = TRUE`, each check returns `"status": "DRY_RUN"` and nothing is written to `dq_results`. The batch-level `status` is still `SUCCESS` as long as no errors occurred.

---

## Calling Individual Procedures

You can call each check procedure directly, bypassing the batch runner. This is useful when you want to run only one check type or supply different parameters than the batch runner would derive.

### `sp_check_duplicate_keys`

```sql
CALL sp_check_duplicate_keys(
    'MY_TABLE',                        -- IN_TABLE_NAME
    ARRAY_CONSTRUCT('EMAIL','PHONE'),  -- IN_KEY_COLUMNS: one or more business-key columns
    'ID',                              -- IN_PRIMARY_KEY_COLUMN: unique row identifier
    NULL,                              -- IN_DB_NAME   (NULL = current)
    NULL,                              -- IN_SCHEMA_NAME (NULL = current)
    FALSE,                             -- IN_DRY_RUN
    NULL                               -- IN_BATCH_RUN_ID (NULL = standalone call)
);
```

### `sp_check_duplicate_rows`

```sql
CALL sp_check_duplicate_rows(
    'MY_TABLE',   -- IN_TABLE_NAME
    'ID',         -- IN_PRIMARY_KEY_COLUMN (excluded from the row hash)
    NULL,         -- IN_DB_NAME
    NULL,         -- IN_SCHEMA_NAME
    FALSE,        -- IN_DRY_RUN
    NULL          -- IN_BATCH_RUN_ID
);
```

### `sp_check_approximate_duplicates`

```sql
CALL sp_check_approximate_duplicates(
    'MY_TABLE',
    'ID',
    OBJECT_CONSTRUCT(
        'blocking_columns', ARRAY_CONSTRUCT(OBJECT_CONSTRUCT('column', 'LAST_NAME')),
        'compare_columns',  ARRAY_CONSTRUCT(OBJECT_CONSTRUCT('column', 'FULL_NAME')),
        'threshold',        0.8,
        'blocking_method',  'SOUNDEX',
        'sim_method',       'LEVENSHTEIN',
        'sample_percent',   50
    ),
    NULL,   -- IN_DB_NAME
    NULL,   -- IN_SCHEMA_NAME
    FALSE,  -- IN_DRY_RUN
    NULL    -- IN_BATCH_RUN_ID
);
```

---

## Identifier Naming Rules

Table names and column names must be **standard Snowflake identifiers**: letters, digits, and underscores only, starting with a letter or underscore (`^[A-Za-z_][A-Za-z0-9_]*$`). Names with spaces, hyphens, or other special characters are not supported. This applies to:
- `IN_TABLE_NAME`
- `IN_PRIMARY_KEY_COLUMN`
- Column names inside `blocking_columns` and `compare_columns`

---

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `status: COMPLETED_WITH_ERRORS` | At least one check failed. | Query `dq_errors` and inspect the `sql_error_message` column for the affected `check_run_id`. |
| `"Invalid table name format"` | Table name contains unsupported characters. | See [Identifier Naming Rules](#identifier-naming-rules). |
| `"Config validation failed: blocking_columns must contain objects like {\"column\":\"VALID_NAME\"}"` | Wrong config element format. | Use `OBJECT_CONSTRUCT('column', 'MY_COL')` for each array element, not a plain string. |
| `"Config validation failed: blocking_columns array cannot be empty"` | `blocking_columns` array was passed but is empty. | Supply at least one column object. |
| `"threshold must be between 0 and 1"` | Threshold out of range. | Use a value in (0, 1]. |
| Fuzzy check is slow | Block sizes are too large. | Add a more selective column to `blocking_columns`, or lower `sample_percent`. |
| `"No non-primary-key columns found"` | The target table has only the primary key column. | The Exact Row check requires at least one non-PK column. |
| SnowSQL error on `!source` directive | `WORKING_DIR` variable not set. | Run via `run_all.sh` or pass `-D WORKING_DIR="$(pwd)"` to SnowSQL directly. |

---

## License

MIT — use freely; attribution appreciated.
