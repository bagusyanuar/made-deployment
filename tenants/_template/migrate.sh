#!/usr/bin/env bash
# Jalankan migrasi database tenant ini. Dijalankan dari folder tenant: ./migrate.sh
set -euo pipefail
cd "$(dirname "$0")"

get_env() { { grep -E "^$1=" .env 2>/dev/null || true; } | head -1 | cut -d= -f2- | sed -e 's/^"//' -e 's/"$//'; }
DB_USER="$(get_env DB_USER)"; DB_PASSWORD="$(get_env DB_PASSWORD)"; DB_NAME="$(get_env DB_NAME)"
[[ -n "$DB_USER" && -n "$DB_PASSWORD" && -n "$DB_NAME" ]] || { echo "Error: DB_USER/DB_PASSWORD/DB_NAME tidak lengkap di .env" >&2; exit 1; }

echo "Menjalankan migrasi ($(basename "$PWD"))..."
docker compose exec -T app ./migrate -path ./migrations \
  -database "postgres://${DB_USER}:${DB_PASSWORD}@db:5432/${DB_NAME}?sslmode=disable" up
