#!/usr/bin/env bash
#
# ci-deploy-frontend.sh: dipanggil GitHub Actions (repo erp-digital-printing) lewat SSH.
# Key deploy di /root/.ssh/authorized_keys dibatasi `command="...ci-deploy-frontend.sh"`,
# jadi apa pun perintah yang dikirim workflow, hanya script ini yang jalan.
#
# Yang dilakukan: pull image frontend terbaru (tag dari FRONTEND_TAG di shared-nginx/.env,
# default latest) lalu recreate container frontend. nginx dan backend tenant tidak disentuh.
# Login GHCR memakai kredensial yang sudah tersimpan di /root/.docker/config.json.
#
set -euo pipefail

BASE_DIR="${BASE_DIR:-/root/made-deployment}"
cd "$BASE_DIR/shared-nginx"

echo "==> [$(date -u +%FT%TZ)] deploy frontend dimulai"
docker compose pull frontend
docker compose up -d frontend

for _ in $(seq 1 15); do
  state="$(docker compose ps --format '{{.State}}' frontend 2>/dev/null || true)"
  if [ "$state" = "running" ]; then
    cid="$(docker compose ps -q frontend)"
    version="$(docker inspect --format '{{index .Config.Labels "org.opencontainers.image.version"}}' "$cid" 2>/dev/null || true)"
    echo "==> frontend running, versi ${version:-?}"
    docker image prune -f >/dev/null
    echo "==> deploy frontend selesai"
    exit 0
  fi
  sleep 2
done

echo "ERROR: frontend tidak running setelah 30 detik" >&2
docker compose logs --tail 30 frontend >&2 || true
exit 1
