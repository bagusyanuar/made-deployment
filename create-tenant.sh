#!/usr/bin/env bash
#
# create-tenant.sh: buat 1 tenant baru (db + app) di VPS, lalu daftarkan ke shared-nginx.
# Dijalankan DI VPS, dari /root/made-deployment (atau set BASE_DIR).
#
#   ./create-tenant.sh madeprinting tenant-b     -> tenant-b.madeprinting.com
#   ./create-tenant.sh kasirprinting tenant-c    -> tenant-c.kasirprinting.com (tenant: tenant-c)
#   ./create-tenant.sh cashpro maxis             -> maxis.cashpro.com (tenant: cashpro-maxis)
#   ./create-tenant.sh cashpro maxis --files-only   # hanya generate file, tidak menyentuh docker/nginx
#   ./create-tenant.sh cashpro maxis --no-seed
#   ./create-tenant.sh kasirprinting tenant-c --no-nginx   # stack + migrate + seed, nginx belum didaftarkan
#
set -euo pipefail

BASE_DIR="${BASE_DIR:-/root/made-deployment}"
TENANTS_DIR="$BASE_DIR/tenants"
NGINX_DIR="$BASE_DIR/shared-nginx"
TEMPLATE_DIR="$TENANTS_DIR/_template"
NGINX_CONTAINER="${NGINX_CONTAINER:-shared-nginx}"
PROXY_NETWORK="${PROXY_NETWORK:-proxy-network}"
BACKEND_TAG="${BACKEND_TAG:-latest}"
DB_USER="postgres"

# Subdomain yang dipakai sistem / rawan disalahgunakan
RESERVED="pos api api-made www mail ftp admin app static cdn _template"

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo "==> $*"; }

usage() {
  cat <<'EOF'
Usage: create-tenant.sh <domain> <subdomain> [--files-only] [--no-seed] [--no-nginx]

  domain      madeprinting | kasirprinting | cashpro
  subdomain   huruf kecil, angka, strip (maks 30 karakter), contoh: maxis
  --files-only  hanya buat folder/.env/conf nginx; tidak menjalankan docker, migrate, seed, reload nginx
  --no-seed     lewati seeder
  --no-nginx    jalankan stack (db + app), migrate, seed, tapi BELUM daftarkan ke nginx:
                conf dibuat sebagai conf.d/<tenant>.conf.disabled (tidak dimuat nginx) dan cert tidak dicek.
                Untuk menyiapkan BE sebelum domain/cert siap. Aktifkan nanti:
                  mv conf.d/<tenant>.conf.disabled conf.d/<tenant>.conf
                  docker exec shared-nginx nginx -t && docker exec shared-nginx nginx -s reload
                Hanya untuk domain non-wildcard.
EOF
}

# ---- Argumen ---------------------------------------------------------------
DOMAIN_KEY="" SUB="" FILES_ONLY=0 NO_SEED=0 NO_NGINX=0
for arg in "$@"; do
  case "$arg" in
    -h|--help)    usage; exit 0 ;;
    --files-only) FILES_ONLY=1 ;;
    --no-seed)    NO_SEED=1 ;;
    --no-nginx)   NO_NGINX=1 ;;
    -*)           usage; die "opsi tidak dikenal: $arg" ;;
    *)            if [[ -z "$DOMAIN_KEY" ]]; then DOMAIN_KEY="$arg"
                  elif [[ -z "$SUB" ]]; then SUB="$arg"
                  else usage; die "argumen berlebih: $arg"; fi ;;
  esac
done
[[ -n "$DOMAIN_KEY" && -n "$SUB" ]] || { usage; exit 1; }

# ---- Peta domain -----------------------------------------------------------
# DOMAIN      : domain induk
# NAME_PREFIX : prefix nama tenant (HARUS cocok dengan pola di conf.d/<domain>.conf kalau wildcard)
# WILDCARD    : 1 = nginx pakai 1 conf wildcard (tidak perlu file conf per tenant)
case "$DOMAIN_KEY" in
  madeprinting)  DOMAIN="madeprinting.com";  NAME_PREFIX="";         WILDCARD=0 ;;
  # kasirprinting: conf per tenant, TANPA wildcard. Wildcard tanpa prefix akan membuat
  # <tenant-lain>.kasirprinting.com (mis. made) tembus ke backend tenant domain lain.
  # Apex kasirprinting.com + www dicadangkan untuk landing page, bukan tenant.
  kasirprinting) DOMAIN="kasirprinting.com"; NAME_PREFIX="";         WILDCARD=0 ;;
  cashpro)       DOMAIN="cashpro.com";       NAME_PREFIX="cashpro-"; WILDCARD=1 ;;
  *) die "domain '$DOMAIN_KEY' tidak dikenal (madeprinting | kasirprinting | cashpro)" ;;
esac

# ---- Validasi --------------------------------------------------------------
[[ "$SUB" =~ ^[a-z0-9]([a-z0-9-]{0,28}[a-z0-9])?$ ]] \
  || die "subdomain '$SUB' tidak valid (a-z, 0-9, strip; tidak boleh diawali/diakhiri strip; maks 30)"
for r in $RESERVED; do
  [[ "$SUB" != "$r" ]] || die "subdomain '$SUB' dicadangkan"
done

[[ $NO_NGINX -eq 0 || $WILDCARD -eq 0 ]] \
  || die "--no-nginx hanya untuk domain non-wildcard ($DOMAIN_KEY memakai conf wildcard)"

TENANT_NAME="${NAME_PREFIX}${SUB}"
FQDN="${SUB}.${DOMAIN}"
TENANT_DIR="$TENANTS_DIR/$TENANT_NAME"
CONF_FILE="$NGINX_DIR/conf.d/${TENANT_NAME}.conf"
# --no-nginx: conf ditulis dengan akhiran .disabled supaya tidak dimuat nginx. Conf yang menunjuk cert
# yang belum ada membuat nginx GAGAL START saat container restart (semua tenant mati).
CONF_OUT="$CONF_FILE"
[[ $NO_NGINX -eq 1 ]] && CONF_OUT="$CONF_FILE.disabled"
DB_NAME="db_${TENANT_NAME//-/_}"

[[ -d "$TEMPLATE_DIR" ]]   || die "template tidak ditemukan: $TEMPLATE_DIR"
[[ ! -e "$TENANT_DIR" ]]   || die "tenant sudah ada: $TENANT_DIR"
if [[ $WILDCARD -eq 0 ]]; then
  [[ -d "$NGINX_DIR/conf.d" ]] || die "folder tidak ditemukan: $NGINX_DIR/conf.d"
  [[ ! -e "$CONF_FILE" ]]          || die "conf nginx sudah ada: $CONF_FILE"
  [[ ! -e "$CONF_FILE.disabled" ]] || die "conf nginx (nonaktif) sudah ada: $CONF_FILE.disabled"
fi

if [[ $FILES_ONLY -eq 0 ]]; then
  command -v docker >/dev/null          || die "docker tidak ditemukan"
  docker network inspect "$PROXY_NETWORK" >/dev/null 2>&1 \
    || die "network '$PROXY_NETWORK' belum ada (jalankan dulu shared-nginx: docker compose up -d)"
  if [[ $NO_NGINX -eq 0 ]]; then
    docker ps --format '{{.Names}}' | grep -qx "$NGINX_CONTAINER" \
      || die "container '$NGINX_CONTAINER' tidak berjalan"
    [[ -f "$NGINX_DIR/cert/$DOMAIN_KEY/fullchain.pem" ]] \
      || die "cert belum ada: $NGINX_DIR/cert/$DOMAIN_KEY/fullchain.pem (pakai --no-nginx untuk menyiapkan stack dulu)"
  fi
fi

# ---- Cleanup kalau gagal ---------------------------------------------------
STAGE="init"; CREATED_DIR=0; CREATED_CONF=0
cleanup() {
  local rc=$?
  [[ $rc -eq 0 ]] && return 0
  echo >&2
  if [[ "$STAGE" == "files" ]]; then
    [[ $CREATED_CONF -eq 1 ]] && rm -f "$CONF_OUT"
    [[ $CREATED_DIR  -eq 1 ]] && rm -rf "$TENANT_DIR"
    echo "GAGAL saat membuat file. Folder/conf yang baru dibuat sudah dibersihkan." >&2
  else
    echo "GAGAL di tahap: $STAGE" >&2
    echo "Stack tidak dihapus otomatis (bisa sudah berisi data). Cek:" >&2
    echo "  cd $TENANT_DIR && docker compose logs --tail=50" >&2
    echo "Untuk membatalkan total: cd $TENANT_DIR && docker compose down -v && cd .. && rm -rf $TENANT_NAME" >&2
    if [[ $CREATED_CONF -eq 1 ]]; then
      if [[ $NO_NGINX -eq 1 ]]; then echo "  dan hapus $CONF_OUT" >&2
      else echo "  dan hapus $CONF_FILE lalu reload nginx" >&2; fi
    fi
  fi
  return $rc
}
trap cleanup EXIT

# ---- Generate secret -------------------------------------------------------
rand_hex() {   # $1 = jumlah byte
  if command -v openssl >/dev/null; then openssl rand -hex "$1"
  else head -c "$1" /dev/urandom | od -An -tx1 | tr -d ' \n'; fi
}
DB_PASSWORD="$(rand_hex 16)"
JWT_SECRET="$(rand_hex 32)"
JWT_SECRET_REFRESH="$(rand_hex 32)"

# ---- 1. Buat folder & file -------------------------------------------------
STAGE="files"
info "Membuat tenant '$TENANT_NAME' ($FQDN)"
cp -R "$TEMPLATE_DIR" "$TENANT_DIR"; CREATED_DIR=1
rm -f "$TENANT_DIR/.env.example"
# .logs sengaja tidak dibuat di sini: dibuat Docker saat container start (sama seperti stack lama)

# File berisi secret dibuat dengan mode 600 sejak awal (umask 077 hanya di subshell ini)
(
  umask 077
  cat > "$TENANT_DIR/.env" <<EOF
COMPOSE_PROJECT_NAME=$TENANT_NAME
TENANT_NAME=$TENANT_NAME

DB_USER=$DB_USER
DB_PASSWORD=$DB_PASSWORD
DB_NAME=$DB_NAME

BACKEND_TAG=$BACKEND_TAG
EOF
)

BACKEND_ENV="$TENANT_DIR/env/backend/.env"
mv "$TENANT_DIR/env/backend/.env.example" "$BACKEND_ENV"
( umask 077
  sed -e "s|__TENANT_NAME__|$TENANT_NAME|g" \
    -e "s|__FQDN__|$FQDN|g" \
    -e "s|__DB_USER__|$DB_USER|g" \
    -e "s|__DB_NAME__|$DB_NAME|g" \
    -e "s|__DB_PASSWORD__|$DB_PASSWORD|g" \
    -e "s|__JWT_SECRET__|$JWT_SECRET|g" \
    -e "s|__JWT_SECRET_REFRESH__|$JWT_SECRET_REFRESH|g" \
    "$BACKEND_ENV" > "$BACKEND_ENV.tmp" && mv "$BACKEND_ENV.tmp" "$BACKEND_ENV" )
grep -q '__[A-Z_]*__' "$BACKEND_ENV" && die "masih ada placeholder yang belum terisi di $BACKEND_ENV"
chmod 600 "$TENANT_DIR/.env" "$BACKEND_ENV"

# Conf nginx per tenant (hanya untuk domain non-wildcard)
if [[ $WILDCARD -eq 0 ]]; then
  cat > "$CONF_OUT" <<EOF
# Tenant $TENANT_NAME. Dibuat otomatis oleh create-tenant.sh pada $(date +%F)
server {
    listen 443 ssl;
    http2 on;
    server_name $FQDN;

    include /etc/nginx/snippets/ssl-${DOMAIN_KEY}.conf;

    set \$tenant_app ${TENANT_NAME}-app;
    include /etc/nginx/snippets/tenant-locations.conf;
}
EOF
  chmod 644 "$CONF_OUT"
  CREATED_CONF=1
fi

if [[ $FILES_ONLY -eq 1 ]]; then
  STAGE="done"
  info "Selesai (--files-only). File ada di $TENANT_DIR"
  [[ $WILDCARD -eq 0 ]] && echo "    Conf nginx: $CONF_OUT (reload nginx belum dilakukan)"
  exit 0
fi

# ---- 2. Jalankan stack -----------------------------------------------------
cd "$TENANT_DIR"

STAGE="docker compose up"
info "Menjalankan stack (db + app)"
docker compose up -d

STAGE="migrate"
info "Menjalankan migrasi database"
migrated=0
for i in $(seq 1 10); do
  if docker compose exec -T app ./migrate -path ./migrations \
       -database "postgres://${DB_USER}:${DB_PASSWORD}@db:5432/${DB_NAME}?sslmode=disable" up; then
    migrated=1; break
  fi
  echo "    migrate belum berhasil (percobaan $i/10), coba lagi 3 detik..."
  sleep 3
done
[[ $migrated -eq 1 ]] || die "migrasi gagal setelah 10 percobaan"

if [[ $NO_SEED -eq 0 ]]; then
  STAGE="seed"
  info "Menjalankan seeder"
  docker compose exec -T app ./seed
fi

# Akses DBeaver: port db di 127.0.0.1 + user read-only monitor_ro (lihat enable-db-access.sh).
# Tenant baru belum dipakai, jadi recreate container db di sini aman.
STAGE="akses db (enable-db-access.sh)"
info "Menyiapkan akses DBeaver (127.0.0.1 + user read-only)"
BASE_DIR="$BASE_DIR" "$BASE_DIR/enable-db-access.sh" "$TENANT_NAME" --yes

# ---- 3. Daftarkan ke nginx -------------------------------------------------
if [[ $NO_NGINX -eq 1 ]]; then
  info "Nginx dilewati (--no-nginx). Conf nonaktif: $CONF_OUT"
elif [[ $WILDCARD -eq 0 ]]; then
  STAGE="nginx reload"
  info "Validasi & reload nginx"
  docker exec "$NGINX_CONTAINER" nginx -t
  docker exec "$NGINX_CONTAINER" nginx -s reload
else
  info "Domain $DOMAIN memakai conf wildcard, tidak ada perubahan nginx"
fi

# ---- 4. Smoke test --------------------------------------------------------
STAGE="smoke test"
sleep 2
if [[ $NO_NGINX -eq 1 ]]; then
  # Tanpa nginx: cek backend langsung lewat proxy-network (wget bawaan image nginx:alpine).
  code_web="-"
  if docker ps --format '{{.Names}}' | grep -qx "$NGINX_CONTAINER"; then
    code_api=$(docker exec "$NGINX_CONTAINER" wget -q -S -O /dev/null -T 10 "http://${TENANT_NAME}-app:8000/api/v1/" 2>&1 \
      | awk '/^ *HTTP\//{code=$2; exit} END{print code ? code : "000"}' || true)
  else
    code_api="(dilewati: $NGINX_CONTAINER tidak berjalan)"
  fi
else
  # Lewat nginx lokal, tanpa DNS.
  code_web=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$FQDN:443:127.0.0.1" "https://$FQDN/" || true)
  code_api=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$FQDN:443:127.0.0.1" "https://$FQDN/api/v1/" || true)
fi
STAGE="done"

cat <<EOF

============================================================
 Tenant siap: $TENANT_NAME
============================================================
 URL        : https://$FQDN
 Folder     : $TENANT_DIR
 Smoke test : frontend=$code_web  api=$code_api   (502/504/000 = ada masalah; 401/404 di api = normal)

 DBeaver    : ./enable-db-access.sh $TENANT_NAME --show

 Yang masih perlu kamu cek:
  - DNS: pastikan record untuk $FQDN ada di Cloudflare (proxied), atau wildcard * untuk $DOMAIN.
  - Seeder membuat user admin default. SEGERA ganti password-nya setelah login pertama.
  - Secret (DB + JWT) hanya ada di $TENANT_DIR/.env dan env/backend/.env. Masukkan ke backup aman.
EOF
if [[ $NO_NGINX -eq 1 ]]; then
  cat <<EOF

 Nginx BELUM didaftarkan (--no-nginx). Setelah cert ada di $NGINX_DIR/cert/$DOMAIN_KEY/:
   mv $CONF_OUT $CONF_FILE
   docker exec $NGINX_CONTAINER nginx -t && docker exec $NGINX_CONTAINER nginx -s reload
EOF
fi
case "$code_web$code_api" in
  *502*|*504*|*000*) echo " ! PERINGATAN: smoke test mengindikasikan masalah. Cek: docker compose -f $TENANT_DIR/docker-compose.yaml logs --tail=50" ;;
esac
