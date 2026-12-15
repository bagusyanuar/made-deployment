#!/usr/bin/env bash
#
# deploy.sh: kirim layer SHARED ke VPS (nginx, conf, snippets, template, script, cert) lalu terapkan.
# Dijalankan dari LAPTOP, dari root folder ini.
#
#   ./deploy.sh              # sync + pull frontend + reload nginx
#   ./deploy.sh --dry-run    # hanya tampilkan apa yang akan dikirim (rsync -n), tanpa SSH ke server
#   ./deploy.sh --no-restart # sync file saja, jangan sentuh docker di server
#   FRONTEND_TAG=v1.4.0 ./deploy.sh   # pin versi frontend shared
#
# PENTING: script ini TIDAK PERNAH menyentuh tenants/<nama>/ di server (data, .env, secret tiap tenant).
# Satu-satunya isi tenants/ yang dikirim adalah tenants/_template. Tenant dibuat dengan create-tenant.sh
# dan diupdate dengan update-tenants.sh (di server).
#
set -euo pipefail

SSH_ALIAS="${SSH_ALIAS:-vps-hostinger}"
SERVER_PATH="${SERVER_PATH:-/root/made-deployment}"
FRONTEND_TAG="${FRONTEND_TAG:-latest}"
CERT_DOMAINS="madeprinting cashpro"

cd "$(dirname "$0")"

DRY_RUN=0 NO_RESTART=0
for arg in "$@"; do
  case "$arg" in
    --dry-run)    DRY_RUN=1 ;;
    --no-restart) NO_RESTART=1 ;;
    -h|--help)    sed -n '2,13p' "$0"; exit 0 ;;
    *) echo "ERROR: opsi tidak dikenal: $arg" >&2; exit 1 ;;
  esac
done

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo "==> $*"; }

[[ -n "$SERVER_PATH" && "$SERVER_PATH" != "/" ]] || die "SERVER_PATH tidak aman: '$SERVER_PATH'"

# ---- 0. Cek file lokal -----------------------------------------------------
for f in shared-nginx/docker-compose.yaml shared-nginx/conf.d/00-common.conf \
         shared-nginx/snippets/tenant-locations.conf tenants/_template/docker-compose.yaml \
         create-tenant.sh update-tenants.sh migrate-main-tenant.sh backup-gdrive.sh; do
  [[ -f "$f" ]] || die "file tidak ditemukan: $f"
done

RSYNC=(rsync -avz --exclude='.DS_Store')
[[ $DRY_RUN -eq 1 ]] && RSYNC+=(-n)
REMOTE="$SSH_ALIAS:$SERVER_PATH"

if [[ $DRY_RUN -eq 0 ]]; then
  info "Cek koneksi SSH ke $SSH_ALIAS"
  ssh -o BatchMode=yes -o ConnectTimeout=10 "$SSH_ALIAS" true || die "tidak bisa SSH ke $SSH_ALIAS"
  ssh "$SSH_ALIAS" "mkdir -p '$SERVER_PATH/shared-nginx/conf.d' '$SERVER_PATH/shared-nginx/snippets' \
    '$SERVER_PATH/shared-nginx/cert' '$SERVER_PATH/tenants/_template' '$SERVER_PATH/backups'"
else
  info "DRY-RUN: tidak ada koneksi SSH, tidak ada perubahan"
fi

# ---- 1. Sync layer shared --------------------------------------------------
info "shared-nginx/docker-compose.yaml"
"${RSYNC[@]}" shared-nginx/docker-compose.yaml "$REMOTE/shared-nginx/"

# snippets: dikelola penuh dari repo, aman pakai --delete
info "shared-nginx/snippets/ (--delete)"
"${RSYNC[@]}" --delete shared-nginx/snippets/ "$REMOTE/shared-nginx/snippets/"

# conf.d: TANPA --delete. File per-tenant (mis. tenant-b.conf) dibuat create-tenant.sh di server
# dan tidak ada di repo; --delete akan menghapusnya dan memutus tenant tersebut.
# Conf domain yang certnya belum ada di laptop TIDAK dikirim: nginx menolak start kalau ada conf
# yang menunjuk file cert yang tidak ada (itu akan menjatuhkan semua tenant).
CONF_EXCLUDES=(--exclude='*.example')
for d in $CERT_DOMAINS; do
  if [[ ! -f "shared-nginx/cert/$d/fullchain.pem" || ! -f "shared-nginx/cert/$d/privkey.pem" ]]; then
    echo "    (cert $d belum ada -> conf '$d*.conf' tidak dikirim)"
    CONF_EXCLUDES+=(--exclude="$d*.conf")
  fi
done
info "shared-nginx/conf.d/ (tanpa --delete)"
"${RSYNC[@]}" "${CONF_EXCLUDES[@]}" shared-nginx/conf.d/ "$REMOTE/shared-nginx/conf.d/"

# template tenant baru: aman pakai --delete (folder ini milik repo)
info "tenants/_template/ (--delete)"
"${RSYNC[@]}" --delete tenants/_template/ "$REMOTE/tenants/_template/"

info "create-tenant.sh, update-tenants.sh, migrate-main-tenant.sh, backup-gdrive.sh"
"${RSYNC[@]}" create-tenant.sh update-tenants.sh migrate-main-tenant.sh backup-gdrive.sh "$REMOTE/"

# ---- 2. Sertifikat (tidak masuk git) --------------------------------------
for d in $CERT_DOMAINS; do
  if [[ -f "shared-nginx/cert/$d/fullchain.pem" && -f "shared-nginx/cert/$d/privkey.pem" ]]; then
    info "cert $d"
    "${RSYNC[@]}" --chmod=D755,F600 "shared-nginx/cert/$d/" "$REMOTE/shared-nginx/cert/$d/"
  else
    echo "    (cert $d tidak ada di shared-nginx/cert/$d/, dilewati)"
  fi
done

if [[ $DRY_RUN -eq 1 ]]; then info "DRY-RUN selesai"; exit 0; fi

ssh "$SSH_ALIAS" "chmod +x '$SERVER_PATH/create-tenant.sh' '$SERVER_PATH/update-tenants.sh' '$SERVER_PATH/migrate-main-tenant.sh' '$SERVER_PATH/backup-gdrive.sh'"

if [[ $NO_RESTART -eq 1 ]]; then
  info "Selesai (--no-restart). Terapkan manual: cd $SERVER_PATH/shared-nginx && docker compose up -d"
  exit 0
fi

# ---- 3. Terapkan di server -------------------------------------------------
info "Terapkan di server: pull frontend, up -d, validasi + reload nginx"
ssh "$SSH_ALIAS" bash -s -- "$SERVER_PATH" "$FRONTEND_TAG" <<'REMOTE'
set -euo pipefail
cd "$1/shared-nginx"
# Stack lama (made-nginx) masih memegang port 80/443? Jangan paksa start: pakai migrate-main-tenant.sh.
if ! docker ps --format '{{.Names}}' | grep -qx shared-nginx \
   && docker ps --format '{{.Names}} {{.Ports}}' | grep -E ':(80|443)->' >/dev/null; then
  echo "    PERINGATAN: port 80/443 dipakai container lain (stack lama?) dan shared-nginx belum jalan."
  echo "    File sudah terkirim, tapi tidak dinyalakan. Lanjutkan dengan: ./migrate-main-tenant.sh prepare"
  exit 0
fi
# simpan tag di .env supaya `docker compose up -d` berikutnya (tanpa env) tidak kembali ke latest
printf 'FRONTEND_TAG=%s\n' "$2" > .env
docker compose pull frontend
docker compose up -d
# conf/snippet baru dibaca lewat reload (container nginx tidak otomatis restart)
if docker ps --format '{{.Names}}' | grep -qx shared-nginx; then
  docker exec shared-nginx nginx -t
  docker exec shared-nginx nginx -s reload
fi
docker image prune -f >/dev/null
REMOTE

info "Selesai. Shared layer ter-update (frontend tag: $FRONTEND_TAG)."
echo "    Update backend semua tenant: ssh $SSH_ALIAS 'cd $SERVER_PATH && ./update-tenants.sh --dry-run'"
