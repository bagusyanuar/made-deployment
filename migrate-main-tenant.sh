#!/usr/bin/env bash
#
# migrate-main-tenant.sh: pindahkan tenant utama dari stack lama (1 compose: db, app, frontend, nginx)
# ke struktur multi-tenant (shared-nginx + tenants/made). Dijalankan DI VPS, SETELAH `./deploy.sh --no-restart`.
#
#   ./migrate-main-tenant.sh prepare            # AMAN: stack lama tetap jalan. Buat tenants/made dari credential yang sedang dipakai.
#   ./migrate-main-tenant.sh cutover [--yes]    # DOWNTIME beberapa menit: backup, matikan stack lama, nyalakan stack baru
#   ./migrate-main-tenant.sh rollback           # kembali ke stack lama (volume data sama)
#
# Detail dan penjelasan: docs/migration-main-tenant.md
set -euo pipefail

BASE_DIR="${BASE_DIR:-/root/made-deployment}"
TENANTS_DIR="$BASE_DIR/tenants"
NGINX_DIR="$BASE_DIR/shared-nginx"
TENANT_NAME="made"
T_DIR="$TENANTS_DIR/$TENANT_NAME"
STATE_FILE="$BASE_DIR/.main-tenant-migration.env"
OLD_APP="${OLD_APP:-made-app}"
OLD_DB="${OLD_DB:-made-db}"
PUBLIC_HOST="${PUBLIC_HOST:-pos.madeprinting.com}"
API_HOST="${API_HOST:-api.madeprinting.com}"

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo "==> $*"; }

usage() { sed -n '2,10p' "$0"; }

# ---- Helper ----------------------------------------------------------------
cenv() {   # cenv CONTAINER KEY -> nilai env dari container (yang SEDANG dipakai)
  docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$1" 2>/dev/null \
    | { grep -E "^$2=" || true; } | head -1 | cut -d= -f2-
}
clabel() { docker inspect -f "{{index .Config.Labels \"$2\"}}" "$1" 2>/dev/null || true; }

set_kv() {   # set_kv FILE KEY VALUE (aman untuk karakter khusus; menambah baris kalau belum ada)
  local tmp; tmp="$(mktemp)"
  K="$2" V="$3" awk 'BEGIN{FS=OFS="="; d=0} $1==ENVIRON["K"] && !d {print ENVIRON["K"] "=" ENVIRON["V"]; d=1; next} {print} END{if(!d) print ENVIRON["K"] "=" ENVIRON["V"]}' "$1" > "$tmp"
  cat "$tmp" > "$1"; rm -f "$tmp"
}
get_env() { { grep -E "^$2=" "$1" 2>/dev/null || true; } | head -1 | cut -d= -f2- | sed -e 's/^"//' -e 's/"$//'; }

code_of() {   # code_of HOST PATH -> HTTP code lewat nginx lokal (tanpa DNS)
  curl -sk -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$1:443:127.0.0.1" "https://$1$2" || true
}

load_state() {
  [[ -f "$STATE_FILE" ]] || die "belum ada state ($STATE_FILE). Jalankan dulu: ./migrate-main-tenant.sh prepare"
  # shellcheck disable=SC1090
  . "$STATE_FILE"
  [[ -n "${OLD_DIR:-}" && -f "$OLD_DIR/docker-compose.yaml" ]] || die "folder stack lama tidak valid: ${OLD_DIR:-?}"
}

run_migrate() {
  local user pass db i
  user="$(get_env "$T_DIR/.env" DB_USER)"; pass="$(get_env "$T_DIR/.env" DB_PASSWORD)"; db="$(get_env "$T_DIR/.env" DB_NAME)"
  for i in 1 2 3 4 5; do
    if ( cd "$T_DIR" && docker compose exec -T app ./migrate -path ./migrations \
           -database "postgres://${user}:${pass}@db:5432/${db}?sslmode=disable" up ); then return 0; fi
    echo "    migrate belum berhasil ($i/5), coba lagi 3 detik..."; sleep 3
  done
  return 1
}

# ============================================================================
# prepare
# ============================================================================
cmd_prepare() {
  command -v docker >/dev/null || die "docker tidak ditemukan"
  [[ -d "$TENANTS_DIR/_template" ]] || die "template tidak ada: $TENANTS_DIR/_template (jalankan ./deploy.sh --no-restart dari laptop)"
  [[ -d "$NGINX_DIR" ]] || die "shared-nginx tidak ada: $NGINX_DIR (jalankan ./deploy.sh --no-restart dari laptop)"
  [[ ! -e "$T_DIR" ]] || die "$T_DIR sudah ada. Hapus manual kalau mau diulang (cek isinya dulu)."
  docker inspect "$OLD_APP" >/dev/null 2>&1 || die "container '$OLD_APP' tidak ditemukan; stack lama harus berjalan agar credential bisa dibaca"
  docker inspect "$OLD_DB"  >/dev/null 2>&1 || die "container '$OLD_DB' tidak ditemukan"

  info "Membaca konfigurasi dari container lama yang sedang berjalan"
  local project old_dir vol
  project="$(clabel "$OLD_DB" com.docker.compose.project)"
  old_dir="$(clabel "$OLD_DB" com.docker.compose.project.working_dir)"
  [[ -n "$project" && -n "$old_dir" ]] || die "label compose tidak terbaca dari $OLD_DB"
  [[ -f "$old_dir/env/backend/.env" ]] || die "env lama tidak ada: $old_dir/env/backend/.env"

  vol="$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/var/lib/postgresql/data"}}{{.Name}}{{end}}{{end}}' "$OLD_DB")"
  [[ "$vol" == "${project}_postgres_data" ]] \
    || die "volume DB lama '$vol' != '${project}_postgres_data'; data tidak akan terpakai ulang oleh compose baru. Hentikan dan cek manual."
  docker volume inspect "$vol" >/dev/null 2>&1 || die "volume $vol tidak ditemukan"

  # Credential EFEKTIF: yang dipakai app untuk konek (environment di compose menimpa env_file).
  # Compose lama memakai ${DB_PASSWORD:-password123} dari shell/.env root, BUKAN dari env/backend/.env.
  local db_user db_pass db_name
  db_user="$(cenv "$OLD_APP" DB_USER)";     [[ -n "$db_user" ]] || db_user="$(cenv "$OLD_DB" POSTGRES_USER)"
  db_pass="$(cenv "$OLD_APP" DB_PASSWORD)"; [[ -n "$db_pass" ]] || db_pass="$(cenv "$OLD_DB" POSTGRES_PASSWORD)"
  db_name="$(cenv "$OLD_APP" DB_NAME)";     [[ -n "$db_name" ]] || db_name="$(cenv "$OLD_DB" POSTGRES_DB)"
  [[ -n "$db_user" && -n "$db_pass" && -n "$db_name" ]] || die "DB_USER/DB_PASSWORD/DB_NAME tidak terbaca dari container lama"
  if [[ "$db_pass" =~ [[:space:]\$\"\'\\#] ]]; then
    die "password DB berisi karakter yang bermasalah di file .env compose (spasi, \$, kutip, \\, #). Ganti password di Postgres dulu (ALTER USER) lalu ulangi."
  fi

  info "Membuat $T_DIR"
  cp -R "$TENANTS_DIR/_template" "$T_DIR"
  rm -f "$T_DIR/.env.example" "$T_DIR/env/backend/.env.example"
  (
    umask 077
    cat > "$T_DIR/.env" <<EOF
COMPOSE_PROJECT_NAME=$project
TENANT_NAME=$TENANT_NAME

DB_USER=$db_user
DB_PASSWORD=$db_pass
DB_NAME=$db_name

BACKEND_TAG=latest
EOF
    cp "$old_dir/env/backend/.env" "$T_DIR/env/backend/.env"
  )
  chmod 600 "$T_DIR/.env" "$T_DIR/env/backend/.env"
  local b="$T_DIR/env/backend/.env"
  set_kv "$b" DB_HOST db
  set_kv "$b" DB_PORT 5432
  set_kv "$b" DB_USER "$db_user"
  set_kv "$b" DB_PASSWORD "$db_pass"
  set_kv "$b" DB_NAME "$db_name"
  set_kv "$b" APP_CORS_ALLOWED_ORIGINS "https://$PUBLIC_HOST"

  ( cd "$T_DIR" && docker compose config -q ) || die "docker compose config gagal di $T_DIR"

  ( umask 077; printf 'OLD_DIR=%s\nOLD_PROJECT=%s\nOLD_VOLUME=%s\n' "$old_dir" "$project" "$vol" > "$STATE_FILE" )

  cat <<EOF

============================================================
 Persiapan selesai. Stack lama MASIH berjalan, belum ada yang berubah.
============================================================
 Tenant baru    : $T_DIR  (project: $project, volume dipakai ulang: $vol)
 Stack lama     : $old_dir
 DB user / name : $db_user / $db_name
 JWT secret     : dipertahankan dari env lama
 CORS           : https://$PUBLIC_HOST

 Langkah berikut (downtime beberapa menit, lakukan di luar jam operasional):
   ./migrate-main-tenant.sh cutover
EOF
  if [[ "$db_pass" == "password123" ]]; then
    echo
    echo " PERHATIAN: password DB saat ini adalah default 'password123' (fallback compose lama)."
    echo " Setelah migrasi stabil, ganti: ALTER USER $db_user PASSWORD '<baru>'; lalu samakan di"
    echo " $T_DIR/.env dan $T_DIR/env/backend/.env, dan 'docker compose up -d' ulang."
  fi
}

# ============================================================================
# cutover
# ============================================================================
cmd_cutover() {
  local yes=0; [[ "${1:-}" == "--yes" ]] && yes=1
  load_state
  [[ -f "$T_DIR/docker-compose.yaml" && -f "$T_DIR/.env" ]] || die "tenant belum disiapkan: jalankan prepare dulu"
  [[ -f "$NGINX_DIR/docker-compose.yaml" ]] || die "shared-nginx belum ada"
  [[ -f "$NGINX_DIR/conf.d/madeprinting-main.conf" ]] || die "conf tenant utama tidak ada: $NGINX_DIR/conf.d/madeprinting-main.conf"
  [[ -f "$NGINX_DIR/cert/madeprinting/fullchain.pem" && -f "$NGINX_DIR/cert/madeprinting/privkey.pem" ]] \
    || die "cert belum ada: $NGINX_DIR/cert/madeprinting/{fullchain,privkey}.pem"
  docker ps --format '{{.Names}}' | grep -qx "$OLD_APP" || die "stack lama tidak berjalan ($OLD_APP). Cek manual; kalau sudah mati, rollback/up manual."

  info "Pre-flight (stack lama masih melayani user)"
  ( cd "$NGINX_DIR" && docker compose config -q ) || die "compose shared-nginx tidak valid"
  ( cd "$T_DIR" && docker compose config -q )     || die "compose tenant tidak valid"
  docker run --rm \
    -v "$NGINX_DIR/conf.d:/etc/nginx/conf.d:ro" -v "$NGINX_DIR/snippets:/etc/nginx/snippets:ro" \
    -v "$NGINX_DIR/cert:/etc/nginx/cert:ro" nginx:alpine nginx -t \
    || die "nginx -t gagal. Biasanya conf domain yang certnya belum ada (mis. cashpro.conf tanpa cert/cashpro/). Perbaiki dulu."

  info "Pull image baru (sebelum downtime)"
  ( cd "$NGINX_DIR" && docker compose pull frontend )
  ( cd "$T_DIR" && docker compose pull app )

  if [[ $yes -eq 0 ]]; then
    [[ -t 0 ]] || die "butuh terminal interaktif, atau pakai --yes"
    echo
    echo "Ini akan: backup DB, MEMATIKAN stack lama ($OLD_DIR), lalu menyalakan shared-nginx + tenants/made."
    echo "Website down beberapa menit."
    read -r -p "Ketik 'cutover' untuk lanjut: " ans
    [[ "$ans" == "cutover" ]] || die "dibatalkan"
  fi

  info "Backup DB (sebelum downtime)"
  local user db out
  user="$(get_env "$T_DIR/.env" DB_USER)"; db="$(get_env "$T_DIR/.env" DB_NAME)"
  mkdir -p "$BASE_DIR/backups/$TENANT_NAME"
  out="$BASE_DIR/backups/$TENANT_NAME/pre-cutover-$(date +%Y%m%d-%H%M%S).sql.gz"
  if ( umask 077; docker exec "$OLD_DB" pg_dump -U "$user" "$db" | gzip > "$out" ) && [[ -s "$out" ]]; then
    echo "    backup: $out  (salin juga ke luar VPS!)"
  else
    rm -f "$out"; die "backup gagal; tidak ada yang diubah"
  fi

  info "CUTOVER: matikan stack lama (tanpa -v)"
  ( cd "$OLD_DIR" && docker compose down )

  info "Nyalakan shared-nginx"
  ( cd "$NGINX_DIR" && docker compose up -d ) || { echo "GAGAL. Rollback: ./migrate-main-tenant.sh rollback"; exit 1; }

  info "Nyalakan tenants/made"
  ( cd "$T_DIR" && docker compose up -d --remove-orphans ) || { echo "GAGAL. Rollback: ./migrate-main-tenant.sh rollback"; exit 1; }

  info "Migrasi (idempoten; 'no change' = normal)"
  run_migrate || echo "    PERINGATAN: migrasi gagal. Cek: cd $T_DIR && docker compose logs --tail=50 app"

  info "Smoke test (lewat nginx lokal)"
  sleep 3
  local c_web c_env c_api c_api2
  c_web="$(code_of "$PUBLIC_HOST" /)"
  c_env="$(code_of "$PUBLIC_HOST" /env-config.js)"
  c_api="$(code_of "$PUBLIC_HOST" /api/v1/)"
  c_api2="$(code_of "$API_HOST" /api/v1/)"
  printf '    https://%s/             -> %s (harus 200)\n' "$PUBLIC_HOST" "$c_web"
  printf '    https://%s/env-config.js -> %s (harus 200)\n' "$PUBLIC_HOST" "$c_env"
  printf '    https://%s/api/v1/      -> %s (404 normal; 000/502/504 = masalah)\n' "$PUBLIC_HOST" "$c_api"
  printf '    https://%s/api/v1/      -> %s (idem)\n' "$API_HOST" "$c_api2"

  local bad=0
  [[ "$c_web" == 200 && "$c_env" == 200 ]] || bad=1
  case "$c_api$c_api2" in *000*|*502*|*504*) bad=1 ;; esac
  if [[ $bad -eq 1 ]]; then
    echo
    echo "SMOKE TEST GAGAL. Log: cd $T_DIR && docker compose logs --tail=50 app ; docker logs shared-nginx --tail=50"
    echo "Kembali ke stack lama: ./migrate-main-tenant.sh rollback"
    exit 1
  fi

  cat <<EOF

============================================================
 Cutover selesai. Tenant utama berjalan di stack multi-tenant.
============================================================
 - Buka https://$PUBLIC_HOST dan login (semua user perlu login ulang sekali).
 - Stack lama TIDAK dihapus ($OLD_DIR). Hapus setelah beberapa hari stabil.
 - Hapus blok api.madeprinting.com di madeprinting-main.conf kalau access log menunjukkan sudah tidak dipakai.
 - Tambah tenant baru: ./create-tenant.sh madeprinting <nama>
EOF
}

# ============================================================================
# rollback
# ============================================================================
cmd_rollback() {
  load_state
  info "Matikan stack baru (tanpa -v)"
  [[ -f "$T_DIR/docker-compose.yaml" ]] && ( cd "$T_DIR" && docker compose down ) || true
  [[ -f "$NGINX_DIR/docker-compose.yaml" ]] && ( cd "$NGINX_DIR" && docker compose down ) || true
  info "Nyalakan stack lama"
  ( cd "$OLD_DIR" && docker compose up -d )
  echo "Selesai. Stack lama berjalan lagi ($OLD_DIR). Volume data sama dan tidak berubah."
}

case "${1:-}" in
  prepare)  cmd_prepare ;;
  cutover)  shift; cmd_cutover "$@" ;;
  rollback) cmd_rollback ;;
  -h|--help|"") usage; [[ -n "${1:-}" ]] || exit 1 ;;
  *) usage; die "perintah tidak dikenal: $1" ;;
esac
