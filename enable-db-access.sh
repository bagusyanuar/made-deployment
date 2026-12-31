#!/usr/bin/env bash
#
# enable-db-access.sh: siapkan akses DBeaver ke DB 1 tenant, lewat SSH tunnel.
# Dijalankan DI VPS, dari /root/made-deployment (atau set BASE_DIR).
#
#   ./enable-db-access.sh made              # tanya dulu sebelum recreate container db
#   ./enable-db-access.sh made --yes        # tanpa tanya (dipakai create-tenant.sh)
#   ./enable-db-access.sh made --no-recreate   # tulis file + buat user, recreate nanti
#   ./enable-db-access.sh made --show       # tampilkan info koneksi (tanpa password)
#
# Yang dilakukan (idempotent, aman diulang):
#   1. tenants/<t>/docker-compose.override.yaml: port db di-bind ke 127.0.0.1:<port> (port unik, mulai 5433).
#      HANYA 127.0.0.1: tidak bisa diakses dari internet, hanya dari dalam VPS (lewat SSH tunnel).
#   2. Recreate container db supaya port aktif (jeda koneksi app beberapa detik; lakukan saat toko tutup).
#   3. User read-only `monitor_ro` (pg_read_all_data + pg_monitor): bisa SELECT semua tabel dan melihat
#      statistik/sesi, TIDAK bisa mengubah data. Password acak disimpan di tenants/<t>/.env (DB_MONITOR_PASSWORD).
#
# Container app tidak disentuh. update-tenants.sh hanya me-recreate app, jadi binding ini tetap ada setelah deploy.
#
set -euo pipefail

BASE_DIR="${BASE_DIR:-/root/made-deployment}"
TENANTS_DIR="$BASE_DIR/tenants"
PORT_START=5433
MONITOR_USER="monitor_ro"

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo "==> $*"; }

usage() {
  sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
}

TENANT="" YES=0 NO_RECREATE=0 SHOW=0
for arg in "$@"; do
  case "$arg" in
    -h|--help)     usage; exit 0 ;;
    --yes)         YES=1 ;;
    --no-recreate) NO_RECREATE=1 ;;
    --show)        SHOW=1 ;;
    -*)            die "opsi tidak dikenal: $arg" ;;
    *)             [[ -z "$TENANT" ]] || die "argumen berlebih: $arg"; TENANT="$arg" ;;
  esac
done
[[ -n "$TENANT" ]] || { usage; exit 1; }
[[ "$TENANT" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "nama tenant tidak valid: $TENANT"

DIR="$TENANTS_DIR/$TENANT"
ENV_FILE="$DIR/.env"
OVERRIDE="$DIR/docker-compose.override.yaml"
[[ -f "$DIR/docker-compose.yaml" && -f "$ENV_FILE" ]] || die "tenant tidak ditemukan: $DIR"

get_env() { grep -E "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2- || true; }
DB_USER="$(get_env "$ENV_FILE" DB_USER)"
DB_NAME="$(get_env "$ENV_FILE" DB_NAME)"
[[ -n "$DB_USER" && -n "$DB_NAME" ]] || die "DB_USER / DB_NAME tidak ada di $ENV_FILE"

# Port yang tercatat di override tenant (kosong kalau belum ada)
port_of() {
  [[ -f "$1" ]] || return 0
  grep -oE '127\.0\.0\.1:[0-9]+:5432' "$1" | head -1 | cut -d: -f2 || true
}

show_info() {
  local port="$1"
  cat <<EOF

------------------------------------------------------------
 DBeaver: tenant $TENANT
------------------------------------------------------------
 Tab SSH  : Use SSH tunnel = ON
            Host = IP VPS, Port = 22, User = root, Auth = Public Key
            (private key yang sama dengan alias ssh vps-hostinger)
 Tab Main : Host = 127.0.0.1   Port = $port   Database = $DB_NAME
            User = $MONITOR_USER   Password = DB_MONITOR_PASSWORD di $ENV_FILE
 Tes CLI  : ssh -N -L $port:127.0.0.1:$port vps-hostinger   (lalu konek ke localhost:$port)
------------------------------------------------------------
EOF
}

# ---- --show ----------------------------------------------------------------
if [[ $SHOW -eq 1 ]]; then
  PORT="$(port_of "$OVERRIDE")"
  [[ -n "$PORT" ]] || die "akses DB belum diaktifkan untuk $TENANT"
  show_info "$PORT"
  exit 0
fi

cd "$DIR"

# ---- 1. Override port (127.0.0.1 saja) ------------------------------------
PORT="$(port_of "$OVERRIDE")"
if [[ -n "$PORT" ]]; then
  info "Override sudah ada: 127.0.0.1:$PORT -> db:5432"
elif [[ -f "$OVERRIDE" ]]; then
  die "$OVERRIDE sudah ada tapi bukan buatan script ini. Gabungkan manual: services.db.ports: [\"127.0.0.1:<port>:5432\"]"
else
  used=" "
  for f in "$TENANTS_DIR"/*/docker-compose.override.yaml; do
    [[ -f "$f" ]] || continue
    p="$(port_of "$f")"; [[ -n "$p" ]] && used+="$p "
  done
  PORT=$PORT_START
  while [[ "$used" == *" $PORT "* ]] || ss -ltnH "sport = :$PORT" 2>/dev/null | grep -q .; do
    PORT=$((PORT + 1))
  done
  cat > "$OVERRIDE" <<EOF
# Dibuat enable-db-access.sh pada $(date +%F). Akses DBeaver lewat SSH tunnel.
# WAJIB 127.0.0.1: tanpa itu Docker membuka port ke internet dan melewati firewall.
services:
  db:
    ports:
      - "127.0.0.1:$PORT:5432"
EOF
  chmod 644 "$OVERRIDE"
  info "Override dibuat: 127.0.0.1:$PORT -> db:5432"
fi

docker compose config -q || die "docker compose config gagal setelah override; cek $OVERRIDE"

# ---- 2. Recreate db kalau port belum aktif ---------------------------------
db_cid() { docker compose ps -q db 2>/dev/null | head -1 || true; }
bound_ok() {
  local cid; cid="$(db_cid)"; [[ -n "$cid" ]] || return 1
  docker port "$cid" 5432/tcp 2>/dev/null | grep -qx "127.0.0.1:$PORT"
}

if bound_ok; then
  info "Port sudah aktif di container db"
elif [[ $NO_RECREATE -eq 1 ]]; then
  info "Port belum aktif (--no-recreate). Terapkan nanti: cd $DIR && docker compose up -d db"
else
  if [[ $YES -eq 0 ]]; then
    echo "Container db tenant $TENANT akan di-recreate (koneksi app terputus beberapa detik)."
    read -r -p "Lanjut? (y/N): " ans
    [[ "$ans" =~ ^[yY]$ ]] || die "dibatalkan"
  fi
  info "Recreate container db"
  docker compose up -d db
  for i in $(seq 1 30); do
    [[ "$(docker inspect -f '{{.State.Health.Status}}' "$(db_cid)" 2>/dev/null || true)" == "healthy" ]] && break
    sleep 2
  done
  bound_ok || die "port 127.0.0.1:$PORT belum aktif setelah recreate; cek: docker compose ps db"
  info "Container db sehat, port aktif"
fi

# Pengaman: port TIDAK boleh terbuka di luar 127.0.0.1
if ss -ltnH "sport = :$PORT" 2>/dev/null | awk '{print $4}' | grep -vqE '^127\.0\.0\.1:'; then
  die "BAHAYA: port $PORT terbuka di alamat selain 127.0.0.1. Cek $OVERRIDE dan docker compose ps db"
fi

# ---- 3. User read-only ------------------------------------------------------
psql_db() { docker compose exec -T db psql -v ON_ERROR_STOP=1 -U "$DB_USER" -d "$DB_NAME" "$@"; }
# Query tanpa input: stdin ditutup supaya `exec -T` tidak menelan stdin pemanggil (mis. script yang di-pipe).
psql_q()  { psql_db "$@" </dev/null; }

if [[ -z "$(db_cid)" ]]; then
  info "Container db tidak berjalan; user $MONITOR_USER dibuat nanti (jalankan ulang script ini)"
elif [[ "$(psql_q -tAc "SELECT 1 FROM pg_roles WHERE rolname = '$MONITOR_USER'")" == "1" ]]; then
  info "User $MONITOR_USER sudah ada"
  [[ -n "$(get_env "$ENV_FILE" DB_MONITOR_PASSWORD)" ]] \
    || echo "    PERINGATAN: DB_MONITOR_PASSWORD tidak ada di $ENV_FILE (password tidak bisa ditampilkan ulang)."
else
  if command -v openssl >/dev/null; then PW="$(openssl rand -hex 16)"
  else PW="$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"; fi

  # Password hanya lewat variabel psql (stdin), tidak muncul di daftar proses.
  psql_db -v pw="$PW" -v db="$DB_NAME" <<'SQL' >/dev/null
CREATE ROLE monitor_ro LOGIN PASSWORD :'pw' NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION;
GRANT CONNECT ON DATABASE :"db" TO monitor_ro;
GRANT pg_read_all_data TO monitor_ro;   -- SELECT semua tabel, termasuk tabel baru dari migrasi
GRANT pg_monitor TO monitor_ro;         -- statistik, sesi aktif, lock (dashboard DBeaver)
ALTER ROLE monitor_ro SET default_transaction_read_only = on;
SQL

  sed -i.bak '/^DB_MONITOR_PASSWORD=/d' "$ENV_FILE" && rm -f "$ENV_FILE.bak"
  printf 'DB_MONITOR_PASSWORD=%s\n' "$PW" >> "$ENV_FILE"
  chmod 600 "$ENV_FILE"
  info "User $MONITOR_USER dibuat (read-only). Password disimpan di $ENV_FILE (DB_MONITOR_PASSWORD)"
fi

show_info "$PORT"
