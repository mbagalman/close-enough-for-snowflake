# Check Table Nulls (v1.0)

**Fast, configurable NULL profiling for Snowflake tables**
*Because “we didn’t realize the key feature was 73% NULL” is not a post-mortem you want to write.*

---

## Overview

`CHECK_TABLE_NULLS` is a Snowflake stored procedure that profiles NULL values across all columns in a table in a **single scan**, returning:

* NULL count per column
* NULL percentage
* Severity classification (PASS / WARNING / ERROR / CRITICAL)
* Summary statistics
* Performance metadata (sampling vs full scan)

This is a **data quality completeness check** designed for analytics engineers, data scientists, and data platform teams who want fast, repeatable profiling without writing one-off queries.

---

## Why This Exists

NULLs are not inherently bad — but **unknown data silently breaks models, dashboards, joins, and business trust**.

Typical failure pattern:

1. Model trains fine.
2. Production data shifts.
3. Key feature becomes sparse.
4. Accuracy tanks.
5. Everyone blames the model.

This procedure helps you catch step 3.

---

## Features

### 🚀 Performance-First Design

* Single table scan using `COUNT(*)` and `COUNT(column)`
* Optional **SYSTEM sampling** for large tables
* Dynamic SQL with safe identifier handling

### 🔍 Flexible Profiling

* Exclude columns via regex
* Show or hide passing columns
* Custom severity thresholds
* Row count override for performance control

### 📊 Actionable Output

* Column-level NULL metrics
* Severity classification
* Summary row with overall completeness
* Metadata for observability

---

## Installation

Run the SQL file in Snowflake:

```sql
-- In Snowflake worksheet or CI deployment
SOURCE check_table_nulls.sql;
```

Or copy/paste the procedure definition.

---

## Usage

### Basic Example

```sql
CALL CHECK_TABLE_NULLS('CUSTOMERS');
```

### With Schema & Database

```sql
CALL CHECK_TABLE_NULLS(
  TABLE_NAME => 'CUSTOMERS',
  TABLE_SCHEMA => 'PROD',
  TABLE_DATABASE => 'ANALYTICS'
);
```

### Exclude Columns (e.g., audit fields)

```sql
CALL CHECK_TABLE_NULLS(
  TABLE_NAME => 'ORDERS',
  EXCLUDE_COLUMN_PATTERN => '^(CREATED_|UPDATED_)'
);
```

### Force Sampling for Large Tables

```sql
CALL CHECK_TABLE_NULLS(
  TABLE_NAME => 'EVENTS',
  USE_SAMPLING => TRUE,
  SAMPLE_ROWS => 500000
);
```

### Show Passing Columns

```sql
CALL CHECK_TABLE_NULLS(
  TABLE_NAME => 'CUSTOMERS',
  SHOW_PASSING_COLUMNS => TRUE
);
```

---

## Output Schema

| Column             | Description                                          |
| ------------------ | ---------------------------------------------------- |
| `TABLE_FQN`        | Fully qualified table name                           |
| `CHECK_TYPE`       | `completeness_null_check`                            |
| `COLUMN_NAME`      | Column name or `-- SUMMARY --`                       |
| `ISSUE_COUNT`      | Number of NULL values                                |
| `ISSUE_PERCENTAGE` | % NULL values                                        |
| `SEVERITY_LEVEL`   | PASS / WARNING / ERROR / CRITICAL / INFO             |
| `DETAILS`          | JSON metadata (rows scanned, ordinal position, etc.) |

---

## Severity Levels

| Level    | Condition            |
| -------- | -------------------- |
| PASS     | 0% NULL              |
| WARNING  | ≥ warning threshold  |
| ERROR    | ≥ error threshold    |
| CRITICAL | ≥ critical threshold |
| INFO     | Summary row          |

Default thresholds:

```text
WARNING  ≥ 5%
ERROR    ≥ 20%
CRITICAL ≥ 50%
```

Override via parameters.

---

## Performance & Sampling

### Full Scan (Default)

Best accuracy. Suitable for most tables.

### Automatic Sampling

Triggers when table exceeds `AUTO_SAMPLE_ROW_LIMIT`.

### Forced Sampling

Use when scanning huge fact tables:

```sql
USE_SAMPLING => TRUE,
SAMPLE_ROWS => 100000
```

**Note:** Snowflake `SYSTEM` sampling is block-based, not row-based.

---

## Example Output

| COLUMN_NAME   | ISSUE_COUNT | ISSUE_PERCENTAGE | SEVERITY |
| ------------- | ----------- | ---------------- | -------- |
| EMAIL         | 120         | 12.0             | WARNING  |
| PHONE         | 580         | 58.0             | CRITICAL |
| -- SUMMARY -- | 700         | 35.0             | INFO     |

---

## When to Use This

### Good Use Cases

* Feature completeness checks before model training
* Data contract validation
* Pipeline monitoring
* BI dashboard reliability checks
* New dataset onboarding

### Not a Silver Bullet

This checks **completeness**, not:

* Validity
* Accuracy
* Conformity
* Referential integrity
* Business logic

You still need those. Sorry.

---

## Design Notes

### Why COUNT(column)?

Because:

```sql
COUNT(column) ignores NULLs
```

So:

```text
NULLs = COUNT(*) - COUNT(column)
```

Fast. Simple. Scales.

### Why UNPIVOT?

Transforms wide counts into tidy column-level rows without multiple scans.

### Why Dynamic SQL?

To handle arbitrary tables and column sets safely.

---

## Limitations

* Sampling may miss rare NULL patterns
* INFORMATION_SCHEMA row counts may be approximate
* Does not detect semantic nulls (e.g., empty strings)

---

## Roadmap Ideas

Potential future enhancements:

* Validity checks (regex, ranges)
* Data contract integration
* Historical trend tracking
* dbt test wrapper
* Snowflake Task automation
* Feature store integration

---

## Contributing

PRs welcome. Especially if they:

* Improve performance
* Add data quality dimensions
* Enhance observability
* Reduce ways analysts can accidentally hurt themselves

---

## License

MIT License

```
MIT License

Copyright (c) 2026 Michael Bagalman

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction...
```

(Include full MIT license text in `LICENSE` file.)

---

## Author

**Michael Bagalman**
Data Science Rabbit Hole
VP, Business Intelligence & Data Science

---

## Final Thought

Data quality isn’t glamorous.
Neither is explaining to executives why yesterday’s numbers were wrong.

This helps with both.
