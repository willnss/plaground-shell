#!/usr/bin/env bash
set -euo pipefail

DRY_RUN=0
FORCE_FORMAT=0

usage() {
  cat <<USAGE
Uso: $0 [--dry-run]

Script interativo para montar disco em Debian/Ubuntu com boas práticas.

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
    printf '[DRY-RUN] %s\n' "$*"
  else
    eval "$@"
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
    local ts
    ts="$(date +%Y%m%d-%H%M%S)"
    run_cmd "cp '$file' '${file}.bak.${ts}'"
    log "Backup criado: ${file}.bak.${ts}"
  fi
}

confirm() {
  local prompt="$1"
  local resp
  read -r -p "$prompt [s/N]: " resp
  [[ "$resp" =~ ^([sS][iI]?[mM]?|[yY][eE]?[sS]?)$ ]]
}

pick_disk() {
  mapfile -t DISK_LINES < <(lsblk -dn -o NAME,SIZE,TYPE,MODEL | awk '$3=="disk" {print $0}')

  if [[ "${#DISK_LINES[@]}" -eq 0 ]]; then
    err "Nenhum disco encontrado."
    exit 1
  fi

  echo "Discos detectados:"
  local i=1
  for line in "${DISK_LINES[@]}"; do
    printf '  %d) %s\n' "$i" "$line"
    ((i++))
  done

  local choice
  while true; do
    read -r -p "Escolha o número do disco para configurar: " choice
    if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#DISK_LINES[@]} )); then
      break
    fi
    warn "Opção inválida."
  done

  local selected
  selected="${DISK_LINES[$((choice-1))]}"
  DISK_NAME="$(awk '{print $1}' <<<"$selected")"
  DISK_DEV="/dev/${DISK_NAME}"

  log "Disco selecionado: ${DISK_DEV}"
}

pick_partition_or_disk() {
  mapfile -t PARTS < <(lsblk -ln -o NAME,TYPE,FSTYPE,MOUNTPOINT "$DISK_DEV" | awk '$2=="part" {print $0}')

  if [[ "${#PARTS[@]}" -gt 0 ]]; then
    echo "Partições disponíveis em ${DISK_DEV}:"
    local i=1
    for p in "${PARTS[@]}"; do
      printf '  %d) %s\n' "$i" "$p"
      ((i++))
    done
    printf '  %d) Usar disco inteiro (%s)\n' "$i" "$DISK_DEV"

    local choice
    while true; do
      read -r -p "Escolha a partição/disco: " choice
      if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#PARTS[@]} + 1 )); then
        break
      fi
      warn "Opção inválida."
    done

    if (( choice == ${#PARTS[@]} + 1 )); then
      TARGET_DEV="$DISK_DEV"
    else
      TARGET_DEV="/dev/$(awk '{print $1}' <<<"${PARTS[$((choice-1))]}")"
    fi
  else
    TARGET_DEV="$DISK_DEV"
  fi

  log "Dispositivo alvo: ${TARGET_DEV}"
}

get_fs_and_uuid() {
  FS_TYPE="$(blkid -o value -s TYPE "$TARGET_DEV" 2>/dev/null || true)"
  UUID="$(blkid -o value -s UUID "$TARGET_DEV" 2>/dev/null || true)"
}

maybe_format() {
  if [[ -n "$FS_TYPE" ]]; then
    log "Filesystem existente detectado em ${TARGET_DEV}: ${FS_TYPE}"
    return
  fi

  warn "Nenhum filesystem detectado em ${TARGET_DEV}."
  if confirm "Deseja formatar ${TARGET_DEV} como ext4? (APAGA TODOS OS DADOS)"; then
    run_cmd "mkfs.ext4 -F '$TARGET_DEV'"
    if [[ "$DRY_RUN" -eq 0 ]]; then
      get_fs_and_uuid
    else
      FS_TYPE="ext4"
      UUID="<uuid-gerado-apos-formatacao>"
    fi
  else
    err "Sem filesystem, não é possível montar. Encerrando."
    exit 1
  fi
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

  log "Ponto de montagem definido: ${MOUNT_POINT}"
}

ensure_mountpoint() {
  run_cmd "mkdir -p '$MOUNT_POINT'"
  run_cmd "chmod 755 '$MOUNT_POINT'"
}

update_fstab() {
  if [[ -z "$UUID" ]]; then
    err "UUID não encontrado para ${TARGET_DEV}."
    exit 1
  fi

  local opts="defaults,nofail,x-systemd.automount"
  local entry="UUID=${UUID} ${MOUNT_POINT} ${FS_TYPE} ${opts} 0 2"

  backup_file "/etc/fstab"

  if grep -qE "^[#[:space:]]*UUID=${UUID}[[:space:]]" /etc/fstab; then
    log "Entrada UUID já existe no fstab; ajustando linha para novo mountpoint/opções."
    run_cmd "sed -i'' -E 's|^[#[:space:]]*UUID=${UUID}[[:space:]].*|${entry}|' /etc/fstab"
  elif grep -qE "^[^#].*[[:space:]]${MOUNT_POINT//\//\/}[[:space:]]" /etc/fstab; then
    warn "Já existe uma entrada ativa para ${MOUNT_POINT} no fstab."
    if confirm "Deseja substituir a entrada existente por UUID=${UUID}?"; then
      run_cmd "sed -i'' -E '\\|^[^#].*[[:space:]]${MOUNT_POINT//\//\/}[[:space:]]|d' /etc/fstab"
      run_cmd "printf '%s\n' '$entry' >> /etc/fstab"
    else
      err "Sem alteração no fstab. Encerrando."
      exit 1
    fi
  else
    run_cmd "printf '%s\n' '$entry' >> /etc/fstab"
  fi
}

mount_and_validate() {
  run_cmd "mount '$MOUNT_POINT' || mount -a"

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

  log "Iniciando configuração interativa de montagem de disco."
  [[ "$DRY_RUN" -eq 1 ]] && warn "Modo DRY-RUN ativo: nenhuma alteração será aplicada."

  pick_disk
  pick_partition_or_disk

  get_fs_and_uuid
  maybe_format

  ask_mountpoint
  ensure_mountpoint
  update_fstab
  mount_and_validate

  echo
  echo "Resumo:"
  echo "  Dispositivo:   ${TARGET_DEV}"
  echo "  Filesystem:    ${FS_TYPE}"
  echo "  UUID:          ${UUID}"
  echo "  Mountpoint:    ${MOUNT_POINT}"
  echo "  fstab:         atualizado"
  [[ "$DRY_RUN" -eq 1 ]] && echo "  Execução:      simulação (dry-run)"
}

main "$@"
