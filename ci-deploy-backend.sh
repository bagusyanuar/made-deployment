#!/usr/bin/env bash
#
# ci-deploy-backend.sh: dipanggil GitHub Actions (repo erp-digital-printing-be) lewat SSH.
# Key deploy di /root/.ssh/authorized_keys dibatasi `command="...ci-deploy-backend.sh"`,
# jadi apa pun perintah yang dikirim workflow, hanya script ini yang jalan.
#
# Update backend SEMUA tenant lewat update-tenants.sh: per tenant backup DB -> pull image
# app -> recreate app (db tidak disentuh) -> migrate -> cek sehat. Berhenti di tenant
# pertama yang gagal dan keluar dengan kode != 0 supaya job GitHub Actions ikut gagal.
# Tag image per tenant mengikuti BACKEND_TAG di tenants/<nama>/.env (default latest).
# Login GHCR memakai kredensial yang sudah tersimpan di /root/.docker/config.json.
#
set -euo pipefail

BASE_DIR="${BASE_DIR:-/root/made-deployment}"
cd "$BASE_DIR"

echo "==> [$(date -u +%FT%TZ)] deploy backend dimulai"
./update-tenants.sh --yes
echo "==> deploy backend selesai"
