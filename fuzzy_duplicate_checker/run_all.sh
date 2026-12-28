#!/usr/bin/env bash

# run_all.sh
# Bash wrapper to deploy & run example batch
# Uses the SnowSQL CLI to execute main.sql.

# Exit immediately if a command exits with a non-zero status, with stricter error handling
set -euo pipefail

# Optional connection profile support
# If -c is supplied, we pass the named SnowSQL connection profile through.
# Example: ./run_all.sh -c my_dev_conn
CONN=""
while getopts "c:h" opt; do
  case $opt in
    c) CONN="$OPTARG" ;;
    h) echo "Usage: $0 [-c connection_name]"
       echo "  -c: SnowSQL connection name (optional)"
       exit 0 ;;
    *) echo "Invalid option. Use -h for help." >&2; exit 1 ;;
  esac
done

# Get the directory where the script is located.
# This makes execution location-independent (can run script from any cwd).
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"

# Verify main.sql exists
if [[ ! -f "$SCRIPT_DIR/main.sql" ]]; then
    echo "❌ Error: main.sql not found in $SCRIPT_DIR"
    echo "Please keep run_all.sh inside the fuzzy_duplicate_checker directory (next to main.sql)."
    exit 1
fi

echo "Starting Close Enough for Snowflake deployment..."
echo "Script directory: $SCRIPT_DIR"
echo ""
echo "Required Snowflake privileges:"
echo "  - USAGE on database and schema"
echo "  - CREATE FUNCTION, CREATE PROCEDURE on schema"
echo "  - CREATE TABLE on schema (for dq_results and dq_errors)"
echo ""

# Check if SnowSQL is available
if ! command -v snowsql &> /dev/null; then
    echo "❌ Error: SnowSQL CLI is not installed or not in PATH."
    echo "Please install SnowSQL and ensure it's configured with valid connection parameters."
    exit 1
fi

# Run the main.sql orchestrator script using SnowSQL.
# -DWORKING_DIR is added to ensure SnowSQL can find the referenced files
# even if the script is run from a different directory.
# ${CONN:+...} only expands when CONN is non-empty, so -c is optional.
# 
# Alternative usage with explicit WORKING_DIR:
# snowsql -D WORKING_DIR=/path/to/fuzzy_duplicate_checker -f main.sql
echo "Executing main.sql..."
if snowsql ${CONN:+-c "$CONN"} -f "$SCRIPT_DIR/main.sql" -D WORKING_DIR="$SCRIPT_DIR"; then
    echo ""
    echo "✅ Close Enough for Snowflake deployed and example batch executed successfully."
    echo ""
    echo "Next steps:"
    echo "1. Check the dq_results table for duplicate detection results"
    echo "2. Check the dq_errors table if any issues occurred"
    echo "3. Modify the examples in main.sql to match your actual table names"
else
    echo ""
    echo "❌ SnowSQL reported an error. Check the output above for details."
    exit 1
fi
