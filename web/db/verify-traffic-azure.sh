#!/usr/bin/env bash
# Runs db/verify-traffic-data.sql against the production Azure PostgreSQL
# Flexible Server, without ever hardcoding or printing the admin password.
#
# How it works:
#   1. Reads the `database-url` secret straight off the running Container App
#      (the same connection string the app itself uses) via
#      `az containerapp secret list --show-values`.
#   2. Parses the username/password out of it with `node` (handles any
#      URL-encoded special characters safely).
#   3. Splits the SQL file into individual statements and runs each one via
#      `az postgres flexible-server execute --querytext`, which temporarily
#      whitelists the caller's IP on the server firewall for the duration of
#      the call and removes it afterwards — no psql client and no manual
#      firewall rule needed. (Statements are run one at a time, rather than
#      passed as a single --file-path, so every query's result set is shown —
#      passing them all at once only surfaces the last statement's output.)
#
# Requirements: az CLI logged in (`az login`) with read access to the
# repohistory-rg resource group, and the `rdbms-connect` extension
# (auto-installed below if missing). Node.js must be on PATH.
#
# Usage:
#   ./verify-traffic-azure.sh
#   RESOURCE_GROUP=... CONTAINER_APP=... POSTGRES_SERVER=... DATABASE=... ./verify-traffic-azure.sh

set -euo pipefail

RESOURCE_GROUP="${RESOURCE_GROUP:-repohistory-rg}"
CONTAINER_APP="${CONTAINER_APP:-repohistory}"
POSTGRES_SERVER="${POSTGRES_SERVER:-repohistory-pg}"
DATABASE="${DATABASE:-repohistory}"
SQL_FILE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/verify-traffic-data.sql"

if ! command -v az >/dev/null 2>&1; then
  echo "error: az CLI not found on PATH" >&2
  exit 1
fi

if ! command -v node >/dev/null 2>&1; then
  echo "error: node not found on PATH (needed to parse the connection string)" >&2
  exit 1
fi

if ! az account show >/dev/null 2>&1; then
  echo "error: not logged in to Azure — run 'az login' first" >&2
  exit 1
fi

if ! az extension show --name rdbms-connect >/dev/null 2>&1; then
  echo "Installing az CLI extension 'rdbms-connect'..." >&2
  az extension add --name rdbms-connect -y >/dev/null
fi

echo "Fetching DB connection secret from Container App '${CONTAINER_APP}'..." >&2
DATABASE_URL="$(az containerapp secret list \
  --name "$CONTAINER_APP" \
  --resource-group "$RESOURCE_GROUP" \
  --show-values \
  --query "[?name=='database-url'].value | [0]" \
  -o tsv)"

if [[ -z "$DATABASE_URL" || "$DATABASE_URL" == "None" ]]; then
  echo "error: could not read 'database-url' secret from Container App '${CONTAINER_APP}' in resource group '${RESOURCE_GROUP}'" >&2
  exit 1
fi

DB_USER="$(node -e "console.log(decodeURIComponent(new URL(process.argv[1]).username))" "$DATABASE_URL")"
DB_PASS="$(node -e "console.log(decodeURIComponent(new URL(process.argv[1]).password))" "$DATABASE_URL")"

if [[ -z "$DB_USER" || -z "$DB_PASS" ]]; then
  echo "error: failed to parse username/password out of the database-url secret" >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"; unset DB_PASS DATABASE_URL' EXIT

node -e '
const fs = require("fs");
const path = require("path");
const [, sqlFile, outDir] = process.argv;
const content = fs.readFileSync(sqlFile, "utf8");
const withoutComments = content
  .split("\n")
  .filter(line => !line.trim().startsWith("--"))
  .join("\n");
const statements = withoutComments.split(";").map(s => s.trim()).filter(Boolean);
statements.forEach((stmt, i) => {
  fs.writeFileSync(path.join(outDir, `stmt_${String(i).padStart(2, "0")}.sql`), stmt);
});
console.error(`Split ${path.basename(sqlFile)} into ${statements.length} statements`);
' "$SQL_FILE" "$TMP_DIR"

echo "Running diagnostics against ${POSTGRES_SERVER}/${DATABASE}..." >&2
i=1
for f in "$TMP_DIR"/stmt_*.sql; do
  echo ""
  echo "── Query $i: $(head -1 "$f" | cut -c1-90) ──"
  az postgres flexible-server execute \
    --name "$POSTGRES_SERVER" \
    --admin-user "$DB_USER" \
    --admin-password "$DB_PASS" \
    --database-name "$DATABASE" \
    --querytext "$(cat "$f")"
  i=$((i + 1))
done
