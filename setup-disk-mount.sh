#!/usr/bin/env bash
set -euo pipefail

DRY_RUN=0

usage() {
  cat <<USAGE
Uso: $0 [--dry-run]

Script interativo para montar APENAS dispositivo não montado (sem formatar).

Opções:
  --dry-run   Mostra as ações sem aplicar mudanças.
  -h, --help  Exibe esta ajuda.
USAGE
}

log() {
  printf '[INFO] %s\n' "$*"
}

warn() {
  printf '[WARN] %s\n' "$*" >&2
}

err() {
  printf '[ERRO] %s\n' "$*" >&2
}

run_cmd() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '[DRY-RUN] %q ' "$@"
    printf '\n'
  else
    "$@"
  fi
}

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    err "Este script precisa ser executado como root (use sudo)."
    exit 1
  fi
}

backup_file() {
  local file="$1"
  if [[ -f "$file" ]]; then
    local ts backup
    ts="$(date +%Y%m%d-%H%M%S)"
    backup="${file}.bak.${ts}"
    run_cmd cp "$file" "$backup"
    if [[ "$DRY_RUN" -eq 1 ]]; then
      log "Backup seria criado: $backup"
    else
      log "Backup criado: $backup"
    fi
  fi
}

confirm() {
  local prompt="$1"
  local resp
  read -r -p "$prompt [s/N]: " resp
  [[ "$resp" =~ ^([sS][iI]?[mM]?|[yY][eE]?[sS]?)$ ]]
}

pick_unmounted_target() {
  mapfile -t CANDIDATES < <(
    lsblk -rpn -o NAME,TYPE,FSTYPE,UUID,MOUNTPOINT,SIZE | awk '
      $2=="part" && $5=="" && $3!="" && $4!="" {
        print $1"\t"$2"\t"$3"\t"$4"\t"$6
      }
    '
  )

  if [[ "${#CANDIDATES[@]}" -eq 0 ]]; then
    err "Nenhum dispositivo/partição não montado com filesystem+UUID foi encontrado."
    err "Sem filesystem/UUID o script não prossegue (segurança)."
    exit 1
  fi

  echo "Alvos não montados disponíveis (seguros para montar):"
  local i=1
  for line in "${CANDIDATES[@]}"; do
    IFS=$'\t' read -r dev typ fs uuid size <<<"$line"
    printf '  %d) %s  type=%s fs=%s uuid=%s size=%s\n' "$i" "$dev" "$typ" "$fs" "$uuid" "$size"
    ((i++))
  done

  local choice
  while true; do
    read -r -p "Escolha o número do alvo para montar: " choice
    if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#CANDIDATES[@]} )); then
      break
    fi
    warn "Opção inválida."
  done

  IFS=$'\t' read -r TARGET_DEV TARGET_TYPE FS_TYPE UUID TARGET_SIZE <<<"${CANDIDATES[$((choice-1))]}"
  log "Alvo selecionado: ${TARGET_DEV} (${FS_TYPE}, ${TARGET_SIZE})"
}

ask_mountpoint() {
  local default_name
  read -r -p "Nome lógico para o volume (ex.: dados, backup): " default_name
  default_name="${default_name:-dados}"

  local default_mp="/srv/storage/${default_name}"
  read -r -p "Ponto de montagem [${default_mp}]: " MOUNT_POINT
  MOUNT_POINT="${MOUNT_POINT:-$default_mp}"

  if [[ ! "$MOUNT_POINT" =~ ^/ ]]; then
    err "Ponto de montagem deve ser caminho absoluto."
    exit 1
  fi

  if [[ "$MOUNT_POINT" == "/" ]]; then
    err "Ponto de montagem '/' não é permitido."
    exit 1
  fi

  if findmnt -rn "$MOUNT_POINT" >/dev/null 2>&1; then
    err "${MOUNT_POINT} já está montado. Escolha outro ponto."
    exit 1
  fi

  log "Ponto de montagem definido: ${MOUNT_POINT}"
}

ensure_mountpoint() {
  [[ -z "$MOUNT_POINT" ]] && {
    err "MOUNT_POINT não definido"
    return 1
  }

  run_cmd mkdir -p "$MOUNT_POINT"
  run_cmd chmod 755 "$MOUNT_POINT"
}

update_fstab() {
  local opts="defaults,nofail,x-systemd.automount"
  local entry="UUID=${UUID} ${MOUNT_POINT} ${FS_TYPE} ${opts} 0 2"

  backup_file "/etc/fstab"

  if grep -qE "^[#[:space:]]*UUID=${UUID}[[:space:]]" /etc/fstab; then
    warn "UUID ${UUID} já existe no fstab."
    if ! confirm "Deseja substituir a linha existente por: ${MOUNT_POINT}?"; then
      err "Sem alteração no fstab. Encerrando."
      exit 1
    fi
    run_cmd sed -i -E "s|^[#[:space:]]*UUID=${UUID}[[:space:]].*|${entry}|" /etc/fstab
  elif grep -qE "^[^#].*[[:space:]]${MOUNT_POINT//\//\/}[[:space:]]" /etc/fstab; then
    err "Já existe entrada ativa para ${MOUNT_POINT} no fstab."
    exit 1
  else
    if [[ "$DRY_RUN" -eq 1 ]]; then
      printf '[DRY-RUN] append em /etc/fstab: %s\n' "$entry"
    else
      printf '%s\n' "$entry" >> /etc/fstab
    fi
  fi
}

mount_and_validate() {
  run_cmd mount "$MOUNT_POINT"

  if [[ "$DRY_RUN" -eq 0 ]]; then
    if mountpoint -q "$MOUNT_POINT"; then
      log "Montagem confirmada em ${MOUNT_POINT}."
    else
      err "Falha ao montar ${MOUNT_POINT}."
      exit 1
    fi
  else
    log "Dry-run ativo: validação real de montagem foi pulada."
  fi
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dry-run)
        DRY_RUN=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        err "Argumento desconhecido: $1"
        usage
        exit 1
        ;;
    esac
  done
}

main() {
  parse_args "$@"
  require_root

  log "Iniciando montagem segura de dispositivo não montado (sem formatação)."
  [[ "$DRY_RUN" -eq 1 ]] && warn "Modo DRY-RUN ativo: nenhuma alteração será aplicada."

  pick_unmounted_target
  ask_mountpoint
  ensure_mountpoint
  update_fstab
  mount_and_validate

  echo
  echo "Resumo:"
  echo "  Dispositivo:   ${TARGET_DEV}"
  echo "  Tipo:          ${TARGET_TYPE}"
  echo "  Filesystem:    ${FS_TYPE}"
  echo "  UUID:          ${UUID}"
  echo "  Mountpoint:    ${MOUNT_POINT}"
  echo "  fstab:         atualizado"
  [[ "$DRY_RUN" -eq 1 ]] && echo "  Execução:      simulação (dry-run)"
}

main "$@"
