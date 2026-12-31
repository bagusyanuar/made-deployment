#!/usr/bin/env bash
#
# backup-gdrive.sh: dump DB semua tenant lalu upload ke Google Drive (rclone). Dijalankan DI VPS (cron).
#
#   ./backup-gdrive.sh              # semua tenant
#   ./backup-gdrive.sh --only a,b   # tenant tertentu
#   ./backup-gdrive.sh --dry-run    # tampilkan rencana saja
#
# Konfigurasi opsional di $BASE_DIR/backup.env (di-ignore git, chmod 600):
#   RCLONE_REMOTE=gdrive            # nama remote rclone (boleh remote "crypt")
#   REMOTE_DIR=made-backups         # folder tujuan di Drive
#   REMOTE_KEEP_DAYS=30             # hapus file di Drive yang lebih tua dari N hari
#   LOCAL_KEEP=3                    # dump terbaru per tenant yang disimpan di VPS
#   GPG_PASSFILE=/root/.backup-passphrase   # kalau diisi: secret (.env + cert) ikut di-backup, terenkripsi
#   HEALTHCHECK_URL=https://hc-ping.com/<uuid>       # kalau diisi: ping sukses/gagal
#
set -euo pipefail

BASE_DIR="${BASE_DIR:-/root/made-deployment}"
[[ -f "$BASE_DIR/backup.env" ]] && { set -a; . "$BASE_DIR/backup.env"; set +a; }

TENANTS_DIR="$BASE_DIR/tenants"
OUT_DIR="${OUT_DIR:-$BASE_DIR/backups/gdrive}"   # terpisah dari backups/<tenant>/ milik update-tenants.sh
RCLONE_REMOTE="${RCLONE_REMOTE:-gdrive}"
REMOTE_DIR="${REMOTE_DIR:-made-backups}"
REMOTE_KEEP_DAYS="${REMOTE_KEEP_DAYS:-30}"
LOCAL_KEEP="${LOCAL_KEEP:-3}"
GPG_PASSFILE="${GPG_PASSFILE:-}"
HEALTHCHECK_URL="${HEALTHCHECK_URL:-}"
LOCK_DIR="${LOCK_DIR:-/tmp/backup-gdrive.lock}"

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo "[$(date '+%F %T')] $*"; }

ONLY="" DRY_RUN=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --only)    [[ $# -ge 2 ]] || die "--only butuh nilai"; ONLY="$2"; shift ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    *) die "opsi tidak dikenal: $1" ;;
  esac
  shift
done

get_env() { { grep -E "^$2=" "$1" 2>/dev/null || true; } | head -1 | cut -d= -f2- | sed -e 's/^"//' -e 's/"$//'; }
ping_hc() { [[ -n "$HEALTHCHECK_URL" ]] && curl -fsS -m 10 --retry 3 -o /dev/null "$HEALTHCHECK_URL$1" || true; }

command -v rclone >/dev/null || die "rclone belum terpasang"
command -v docker >/dev/null || die "docker tidak ditemukan"
rclone listremotes | grep -qx "$RCLONE_REMOTE:" || die "remote rclone '$RCLONE_REMOTE' tidak ada (rclone config)"
[[ -z "$GPG_PASSFILE" || -r "$GPG_PASSFILE" ]] || die "GPG_PASSFILE tidak terbaca: $GPG_PASSFILE"

# Cegah dua backup jalan bersamaan (mkdir atomik). Lock basi (proses mati) dibersihkan.
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  pid="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then die "backup lain sedang jalan (pid $pid)"; fi
  rm -rf "$LOCK_DIR"; mkdir "$LOCK_DIR"
fi
echo $$ > "$LOCK_DIR/pid"
trap 'rm -rf "$LOCK_DIR"' EXIT

ping_hc /start
STAMP="$(date +%Y%m%d-%H%M%S)"
FAILED=()

# ---- Daftar tenant ---------------------------------------------------------
TENANTS=()
for d in "$TENANTS_DIR"/*/; do
  n="$(basename "$d")"
  [[ "$n" == _* ]] && continue
  [[ -f "$d/.env" && -f "$d/docker-compose.yaml" ]] || continue
  if [[ -n "$ONLY" ]]; then [[ ",$ONLY," == *",$n,"* ]] || continue; fi
  TENANTS+=("$n")
done
[[ ${#TENANTS[@]} -gt 0 ]] || die "tidak ada tenant yang cocok"

backup_tenant() {
  local name="$1" dir="$TENANTS_DIR/$1" user db out
  user="$(get_env "$dir/.env" DB_USER)"; db="$(get_env "$dir/.env" DB_NAME)"
  [[ -n "$user" && -n "$db" ]] || { echo "    DB_USER/DB_NAME kosong"; return 1; }
  mkdir -p "$OUT_DIR/$name"
  out="$OUT_DIR/$name/$name-$STAMP.sql.gz"
  # pipefail aktif: kalau pg_dump gagal, seluruh pipeline gagal
  if ( umask 077; cd "$dir" && docker compose exec -T db pg_dump -U "$user" "$db" | gzip > "$out" ) \
     && [[ -s "$out" ]] && gzip -t "$out"; then
    echo "    dump: $out ($(du -h "$out" | cut -f1))"
  else
    rm -f "$out"; echo "    dump GAGAL"; return 1
  fi
  rclone copy "$out" "$RCLONE_REMOTE:$REMOTE_DIR/$name/" --retries 3 || { echo "    upload GAGAL"; return 1; }
  echo "    upload: $RCLONE_REMOTE:$REMOTE_DIR/$name/"
  # retensi lokal: simpan LOCAL_KEEP terbaru
  ls -1t "$OUT_DIR/$name"/*.sql.gz 2>/dev/null | tail -n +"$((LOCAL_KEEP + 1))" | while read -r old; do rm -f "$old"; done
}

backup_secrets() {
  local out="$OUT_DIR/secrets/secrets-$STAMP.tar.gz.gpg" files=()
  mkdir -p "$OUT_DIR/secrets"
  while IFS= read -r f; do files+=("${f#"$BASE_DIR"/}"); done < <(
    find "$TENANTS_DIR" -maxdepth 4 \( -path '*/_template' -prune \) -o \
      \( -name .env -o -path '*/env/backend/.env' \) -type f -print
    find "$BASE_DIR/shared-nginx/cert" -type f 2>/dev/null
    find "$BASE_DIR/shared-nginx/branding" -type f 2>/dev/null
    [[ -f "$BASE_DIR/shared-nginx/.env" ]] && echo "$BASE_DIR/shared-nginx/.env"
  )
  [[ ${#files[@]} -gt 0 ]] || return 0
  if ( umask 077; tar -C "$BASE_DIR" -czf - "${files[@]}" \
        | gpg --batch --yes --pinentry-mode loopback --symmetric --cipher-algo AES256 \
              --passphrase-file "$GPG_PASSFILE" -o "$out" ) && [[ -s "$out" ]]; then
    rclone copy "$out" "$RCLONE_REMOTE:$REMOTE_DIR/secrets/" --retries 3 || return 1
    echo "    secrets terenkripsi: $RCLONE_REMOTE:$REMOTE_DIR/secrets/ (${#files[@]} file)"
    ls -1t "$OUT_DIR/secrets"/*.gpg 2>/dev/null | tail -n +"$((LOCAL_KEEP + 1))" | while read -r old; do rm -f "$old"; done
  else
    rm -f "$out"; return 1
  fi
}

# ---- Jalankan --------------------------------------------------------------
info "Tenant: ${TENANTS[*]}"
if [[ $DRY_RUN -eq 1 ]]; then
  info "DRY-RUN: dump -> $OUT_DIR, upload -> $RCLONE_REMOTE:$REMOTE_DIR/<tenant>/, retensi Drive ${REMOTE_KEEP_DAYS} hari"
  [[ -n "$GPG_PASSFILE" ]] && info "DRY-RUN: secrets ikut di-backup (gpg)"
  exit 0
fi

for t in "${TENANTS[@]}"; do
  info "Backup $t"
  backup_tenant "$t" || FAILED+=("$t")
done

if [[ -n "$GPG_PASSFILE" ]]; then
  info "Backup secrets"
  backup_secrets || FAILED+=("secrets")
fi

# Retensi di Drive. Hanya jalan kalau semua sukses, supaya backup lama tidak terhapus saat yang baru gagal.
if [[ ${#FAILED[@]} -eq 0 ]]; then
  info "Hapus file di Drive yang lebih tua dari ${REMOTE_KEEP_DAYS} hari"
  rclone delete "$RCLONE_REMOTE:$REMOTE_DIR" --min-age "${REMOTE_KEEP_DAYS}d" || echo "    retensi Drive gagal (diabaikan)"
  rclone rmdirs "$RCLONE_REMOTE:$REMOTE_DIR" --leave-root >/dev/null 2>&1 || true   # hanya folder yang sudah kosong
fi

if [[ ${#FAILED[@]} -gt 0 ]]; then
  ping_hc /fail
  die "GAGAL: ${FAILED[*]}"
fi
ping_hc ""
info "Selesai: ${#TENANTS[@]} tenant"
