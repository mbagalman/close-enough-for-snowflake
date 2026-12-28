# Close Enough for Snowflake ❄️

Native, in-warehouse **duplicate and near-duplicate detection** for Snowflake — pure SQL plus a
couple of small UDFs, no external services, no data leaving your account.

> Not affiliated with or endorsed by Snowflake Inc. "for Snowflake" describes the platform it
> runs on.

## What's inside

| Path | What it is |
|------|------------|
| [`fuzzy_duplicate_checker/`](fuzzy_duplicate_checker/) | **The main project.** Detects exact-key, exact-row, and **fuzzy/approximate** duplicates, with configurable blocking (HASH / SOUNDEX) and similarity scoring (Jaccard / Levenshtein). Logs every finding to queryable result tables. |
| [`extras/null_profiler/`](extras/null_profiler/) | **Bonus utility.** A standalone stored procedure that profiles NULL completeness across every column of a table in a single scan. |

## What it looks like

Given a messy `DEMO_CUSTOMERS` table with typos, a double-insert, and duplicate keys:

| ID | CUSTOMER_NAME | EMAIL | STATE |
|---:|---|---|---|
| 1 | `John Smith` | `john.smith@example.com` | `TX` |
| 2 | `Jon Smith` | `jsmith@example.com` | `TX` |
| 3 | `Alice Brown` | `alice.b@example.com` | `CA` |
| 4 | `Alicia Brown` | `alicia.b@example.com` | `CA` |
| 7 | `Maria Garcia` | `mgarcia@example.com` | `FL` |
| 8 | `Maria Garcia` | `mgarcia@example.com` | `FL` |

Run one procedure inside Snowflake:

```sql
CALL sp_run_batch_checks(
    'DEMO_CUSTOMERS',
    'ID',
    OBJECT_CONSTRUCT(
        'blocking_columns', ARRAY_CONSTRUCT(OBJECT_CONSTRUCT('column', 'STATE')),
        'compare_columns',  ARRAY_CONSTRUCT(OBJECT_CONSTRUCT('column', 'CUSTOMER_NAME')),
        'threshold',        0.80,
        'blocking_method',  'HASH',
        'sim_method',       'LEVENSHTEIN'
    )
);
```

Then query `dq_results`:

| check_name | severity | row_identifier | confidence_score | details |
|---|---|---:|---:|---|
| `Approximate Duplicates Check` | `WARNING` | `1` | `0.90` | `{"message": "sim=0.9", "pk2": 2}` |
| `Approximate Duplicates Check` | `WARNING` | `3` | `0.83` | `{"message": "sim=0.833...", "pk2": 4}` |
| `Duplicate Rows Check` | `WARNING` | `7`, `8` | `1.00` | `{"message": "Exact duplicate row"}` |
| `Duplicate Keys Check` | `CRITICAL` | `7`, `8` | `1.00` | `{"message": "Duplicate key(s) found"}` |

## Quick start

The headline tool lives in [`fuzzy_duplicate_checker/`](fuzzy_duplicate_checker/) — see its
[README](fuzzy_duplicate_checker/README.md) for the full 5-minute demo and manual Snowsight
steps.

**Option A — SnowSQL CLI (deploys objects + runs the built-in demo):**

```bash
git clone https://github.com/mbagalman/close-enough-for-snowflake.git
cd close-enough-for-snowflake/fuzzy_duplicate_checker
chmod +x run_all.sh
./run_all.sh
```

**Option B — Snowsight worksheet (no CLI required):**

Run the SQL files in `fuzzy_duplicate_checker/` in order (`tables/setup_tables.sql` →
`udfs/fuzzy_udfs.sql` → `procedures/*.sql`, starting with `sp_validate_fuzzy_config.sql`),
or mount this repo with Snowflake Git Integration (`CREATE GIT REPOSITORY`) and run each file
via `EXECUTE IMMEDIATE FROM`. See [Manual Deployment](fuzzy_duplicate_checker/README.md#manual-deployment-no-shell-script).

## When to use this (and when not to)

If you only need **completeness or exact-uniqueness** checks, you probably already have good
options — Snowflake **Data Metric Functions** (`NULL_COUNT`, `DUPLICATE_COUNT`, `UNIQUE_COUNT`),
**dbt** tests (`not_null`, `unique`), or Great Expectations / Soda. Use those.

This project exists for the case those don't cover natively: **fuzzy / approximate duplicate
detection inside Snowflake** — typos, transpositions, spacing and casing noise, and (on the
roadmap) semantic matches via Cortex embeddings — without shipping your data to an external
matching service.

## Requirements

- A Snowflake account (Snowsight worksheet, Snowflake Git Integration, or **SnowSQL** CLI).
- Privileges: `USAGE` on the target database/schema; `CREATE TABLE`, `CREATE FUNCTION`,
  `CREATE PROCEDURE` on the schema.

## License

[MIT](LICENSE) © 2025-2026 Michael Bagalman.
