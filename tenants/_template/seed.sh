#!/usr/bin/env bash
# Jalankan seeder tenant ini. Dijalankan dari folder tenant: ./seed.sh
set -euo pipefail
cd "$(dirname "$0")"
echo "Menjalankan seeder ($(basename "$PWD"))..."
docker compose exec -T app ./seed
