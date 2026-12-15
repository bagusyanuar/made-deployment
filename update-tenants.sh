#!/usr/bin/env bash
#
# update-tenants.sh: update backend (container `app`) semua tenant, satu per satu.
# Dijalankan DI VPS (default BASE_DIR=/root/made-deployment). Frontend + nginx diupdate lewat deploy.sh.
#
#   ./update-tenants.sh --list                       # lihat tenant, tag, image yang sedang jalan
#   ./update-tenants.sh --dry-run                    # tampilkan rencana, tidak mengubah apa pun
#   ./update-tenants.sh --canary cashpro-maxis       # update 1 tenant dulu, tanya sebelum lanjut ke sisanya
#   ./update-tenants.sh --tag v1.4.0                 # pin semua tenant ke tag v1.4.0 (disimpan di .env tenant)
#   ./update-tenants.sh --only made,cashpro-maxis    # hanya tenant tertentu
#   ./update-tenants.sh --tag v1.3.2 --only made     # rollback 1 tenant ke tag lama
#
# Per tenant: backup DB -> pull image app -> recreate app (db TIDAK disentuh) -> migrate -> cek sehat.
# Berhenti di tenant pertama yang gagal (kecuali --keep-going) supaya tidak merusak semua tenant.
#
set -euo pipefail

BASE_DIR="${BASE_DIR:-/root/made-deployment}"
TENANTS_DIR="$BASE_DIR/tenants"
BACKUP_DIR="${BACKUP_DIR:-$BASE_DIR/backups}"
KEEP_BACKUPS="${KEEP_BACKUPS:-5}"       # backup terakhir yang disimpan per tenant
STABLE_SECS="${STABLE_SECS:-10}"        # app harus tetap running (tanpa restart) selama N detik
LOCK_DIR="${LOCK_DIR:-/tmp/update-tenants.lock}"

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo "==> $*"; }

usage() {
  cat <<'EOF'
Usage: update-tenants.sh [opsi]

  --list             tampilkan tenant, tag, dan image yang sedang berjalan, lalu keluar
  --dry-run          tampilkan rencana tanpa mengubah apa pun
  --tag TAG          set BACKEND_TAG=TAG di .env tiap tenant terpilih (pin versi / rollback)
  --only a,b         hanya tenant ini (default: semua)
  --canary NAME      update NAME dulu, lalu tanya sebelum lanjut ke tenant lain
  --yes              jangan tanya konfirmasi setelah canary
  --no-backup        lewati pg_dump sebelum update
  --no-migrate       lewati migrasi database
  --keep-going       lanjut ke tenant berikutnya walau ada yang gagal
EOF
}

# ---- Argumen ---------------------------------------------------------------
TAG="" ONLY="" CANARY="" DO_BACKUP=1 DO_MIGRATE=1 KEEP_GOING=0 ASSUME_YES=0 DRY_RUN=0 LIST=0
need_val() { [[ $# -ge 2 && -n "$2" ]] || die "opsi $1 butuh nilai"; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)     usage; exit 0 ;;
    --list)        LIST=1 ;;
    --dry-run)     DRY_RUN=1 ;;
    --tag)         need_val "$@"; TAG="$2"; shift ;;
    --only)        need_val "$@"; ONLY="$2"; shift ;;
    --canary)      need_val "$@"; CANARY="$2"; shift ;;
    --yes)         ASSUME_YES=1 ;;
    --no-backup)   DO_BACKUP=0 ;;
    --no-migrate)  DO_MIGRATE=0 ;;
    --keep-going)  KEEP_GOING=1 ;;
    *)             usage; die "opsi tidak dikenal: $1" ;;
  esac
  shift
done

[[ -z "$TAG" || "$TAG" =~ ^[A-Za-z0-9._-]+$ ]] || die "tag '$TAG' tidak valid"
command -v docker >/dev/null || die "docker tidak ditemukan"
[[ -d "$TENANTS_DIR" ]] || die "folder tidak ditemukan: $TENANTS_DIR"

# ---- Helper ----------------------------------------------------------------
get_env() {   # get_env FILE KEY -> nilai (tanpa kutip), kosong kalau tidak ada
  { grep -E "^$2=" "$1" 2>/dev/null || true; } | head -1 | cut -d= -f2- | sed -e 's/^"//' -e 's/"$//'
}

set_tag() {   # set_tag DIR TAG (menjaga permission file .env)
  local f="$1/.env" tmp
  if grep -q '^BACKEND_TAG=' "$f"; then
    tmp="$(mktemp)"
    sed "s|^BACKEND_TAG=.*|BACKEND_TAG=$2|" "$f" > "$tmp"
    cat "$tmp" > "$f"; rm -f "$tmp"
  else
    printf '\nBACKEND_TAG=%s\n' "$2" >> "$f"
  fi
}

app_cid()  { docker compose ps -q app 2>/dev/null | head -1 || true; }
short_img() {   # image ID 12 karakter dari container
  local cid; cid="$(app_cid)"
  [[ -n "$cid" ]] && docker inspect -f '{{.Image}}' "$cid" 2>/dev/null | sed 's/^sha256://' | cut -c1-12 || echo "-"
}

contains() {  # contains NEEDLE ITEM...
  local n="$1" i; shift
  for i in "$@"; do [[ "$i" == "$n" ]] && return 0; done
  return 1
}

# ---- Daftar tenant ---------------------------------------------------------
ALL=()
for d in "$TENANTS_DIR"/*/; do
  n="$(basename "$d")"
  [[ "$n" == _* ]] && continue
  [[ -f "$d/docker-compose.yaml" ]] && ALL+=("$n")
done
[[ ${#ALL[@]} -gt 0 ]] || die "tidak ada tenant di $TENANTS_DIR"

if [[ $LIST -eq 1 ]]; then
  printf '%-24s %-14s %-10s %s\n' TENANT TAG STATUS IMAGE
  for n in "${ALL[@]}"; do
    cd "$TENANTS_DIR/$n"
    cid="$(app_cid)"
    st="-"; [[ -n "$cid" ]] && st="$(docker inspect -f '{{.State.Status}}' "$cid" 2>/dev/null || echo "?")"
    tg="$(get_env .env BACKEND_TAG)"
    printf '%-24s %-14s %-10s %s\n' "$n" "${tg:-latest}" "$st" "$(short_img)"
  done
  exit 0
fi

SEL=()
if [[ -n "$ONLY" ]]; then
  IFS=, read -r -a WANT <<< "$ONLY"
  for w in "${WANT[@]}"; do
    contains "$w" "${ALL[@]}" || die "tenant '$w' tidak ada (tersedia: ${ALL[*]})"
    SEL+=("$w")
  done
else
  SEL=("${ALL[@]}")
fi

ORDER=()
if [[ -n "$CANARY" ]]; then
  contains "$CANARY" "${SEL[@]}" || die "canary '$CANARY' tidak ada di tenant terpilih"
  ORDER+=("$CANARY")
  for n in "${SEL[@]}"; do [[ "$n" == "$CANARY" ]] || ORDER+=("$n"); done
else
  ORDER=("${SEL[@]}")
fi

# ---- Lock (cegah 2 update berjalan bersamaan) ------------------------------
if [[ $DRY_RUN -eq 0 ]]; then
  mkdir "$LOCK_DIR" 2>/dev/null || die "update lain sedang berjalan (hapus $LOCK_DIR kalau yakin tidak ada)"
  trap 'rmdir "$LOCK_DIR" 2>/dev/null || true' EXIT
fi

# ---- Langkah per tenant ----------------------------------------------------
backup_db() {   # dijalankan di folder tenant
  local name="$1" user db out
  user="$(get_env .env DB_USER)"; db="$(get_env .env DB_NAME)"
  [[ -n "$user" && -n "$db" ]] || { echo "    DB_USER/DB_NAME tidak ada di .env"; return 1; }
  mkdir -p "$BACKUP_DIR/$name"
  out="$BACKUP_DIR/$name/$(date +%Y%m%d-%H%M%S).sql.gz"
  if ( umask 077; docker compose exec -T db pg_dump -U "$user" "$db" | gzip > "$out" ) && [[ -s "$out" ]]; then
    echo "    backup: $out"
    # simpan KEEP_BACKUPS terbaru
    ls -1t "$BACKUP_DIR/$name"/*.sql.gz 2>/dev/null | tail -n +"$((KEEP_BACKUPS + 1))" | while read -r old; do rm -f "$old"; done
    return 0
  fi
  rm -f "$out"; echo "    backup GAGAL"; return 1
}

run_migrate() {
  local user pass db i
  user="$(get_env .env DB_USER)"; pass="$(get_env .env DB_PASSWORD)"; db="$(get_env .env DB_NAME)"
  for i in 1 2 3 4 5; do
    if docker compose exec -T app ./migrate -path ./migrations \
         -database "postgres://${user}:${pass}@db:5432/${db}?sslmode=disable" up; then
      return 0
    fi
    echo "    migrate belum berhasil ($i/5), coba lagi 3 detik..."; sleep 3
  done
  return 1
}

check_container() {   # app harus running dan tidak restart selama STABLE_SECS
  local cid st rc1 rc2
  cid="$(app_cid)"; [[ -n "$cid" ]] || return 1
  st="$(docker inspect -f '{{.State.Status}}' "$cid")" || return 1
  [[ "$st" == "running" ]] || return 1
  rc1="$(docker inspect -f '{{.RestartCount}}' "$cid")"
  sleep "$STABLE_SECS"
  st="$(docker inspect -f '{{.State.Status}}' "$cid")"; rc2="$(docker inspect -f '{{.RestartCount}}' "$cid")"
  [[ "$st" == "running" && "$rc1" == "$rc2" ]]
}

check_http() {   # lewat nginx lokal; host diambil dari origin CORS pertama. Lewati kalau tidak bisa ditentukan.
  local origin host code
  origin="$(get_env env/backend/.env APP_CORS_ALLOWED_ORIGINS | cut -d, -f1)"
  host="${origin#https://}"; host="${host%%/*}"
  if [[ -z "$host" || "$host" == "$origin" ]]; then echo "    (cek HTTP dilewati: origin tidak terbaca)"; return 0; fi
  code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$host:443:127.0.0.1" "https://$host/api/v1/" || true)"
  echo "    HTTP https://$host/api/v1/ -> ${code:-000}"
  case "${code:-000}" in 000|502|504) return 1 ;; esac
  return 0
}

update_one() {   # return 0 = sukses
  local name="$1" dir="$TENANTS_DIR/$1" prev_tag prev_img new_tag i ok
  cd "$dir"
  prev_tag="$(get_env .env BACKEND_TAG)"; prev_tag="${prev_tag:-latest}"
  prev_img="$(short_img)"
  new_tag="${TAG:-$prev_tag}"
  CUR_PREV="$prev_img"
  info "[$name] tag $prev_tag -> $new_tag (image sekarang: $prev_img)"

  if [[ $DRY_RUN -eq 1 ]]; then
    echo "    [dry-run] backup=$DO_BACKUP migrate=$DO_MIGRATE; pull app; up -d --no-deps app; cek sehat"
    CUR_PREV="$prev_img"; CUR_NEW="(dry-run)"; return 0
  fi

  if [[ $DO_BACKUP -eq 1 ]]; then backup_db "$name" || return 1; fi

  [[ -n "$TAG" ]] && set_tag "$dir" "$TAG"
  if ! docker compose pull app; then
    [[ -n "$TAG" ]] && set_tag "$dir" "$prev_tag"
    echo "    pull gagal; .env dikembalikan, container lama tidak disentuh"
    return 1
  fi

  docker compose up -d --no-deps app || return 1

  if [[ $DO_MIGRATE -eq 1 ]]; then run_migrate || { echo "    migrasi GAGAL"; return 1; }; fi

  ok=0
  for i in 1 2 3; do
    if check_container && check_http; then ok=1; break; fi
    echo "    belum sehat ($i/3), tunggu..."; sleep 5
  done
  CUR_PREV="$prev_img"; CUR_NEW="$(short_img)"
  [[ $ok -eq 1 ]] || { echo "    app TIDAK sehat. Rollback: ./update-tenants.sh --only $name --tag $prev_tag"; return 1; }
  return 0
}

# ---- Eksekusi --------------------------------------------------------------
RESULTS=(); FAILED=0; CUR_PREV="-"; CUR_NEW="-"
idx=0; total=${#ORDER[@]}
for n in "${ORDER[@]}"; do
  idx=$((idx + 1))
  CUR_PREV="-"; CUR_NEW="-"
  if update_one "$n"; then
    RESULTS+=("$n|OK|$CUR_PREV|$CUR_NEW")
  else
    RESULTS+=("$n|GAGAL|$CUR_PREV|$CUR_NEW"); FAILED=$((FAILED + 1))
    if [[ $KEEP_GOING -eq 0 ]]; then
      echo "Berhenti di tenant '$n'. Sisa tenant TIDAK diupdate (pakai --keep-going untuk lanjut)."
      break
    fi
  fi

  # Setelah canary sukses: tanya sebelum lanjut
  if [[ -n "$CANARY" && $idx -eq 1 && $total -gt 1 && $FAILED -eq 0 && $DRY_RUN -eq 0 ]]; then
    if [[ $ASSUME_YES -eq 0 ]]; then
      if [[ -t 0 ]]; then
        read -r -p "Canary '$n' sehat. Lanjut ke $((total - 1)) tenant lain? [y/N] " ans
        [[ "$ans" == "y" || "$ans" == "Y" ]] || { echo "Dihentikan setelah canary."; break; }
      else
        echo "Canary '$n' sehat. Tidak ada terminal interaktif; jalankan lagi dengan --yes untuk lanjut."; break
      fi
    fi
  fi
done

[[ $DRY_RUN -eq 0 ]] && docker image prune -f >/dev/null 2>&1 || true

echo
printf '%-24s %-8s %-14s %s\n' TENANT HASIL IMAGE_LAMA IMAGE_BARU
for r in "${RESULTS[@]}"; do IFS='|' read -r a b c d <<< "$r"; printf '%-24s %-8s %-14s %s\n' "$a" "$b" "$c" "$d"; done
[[ $FAILED -eq 0 ]] || exit 1
