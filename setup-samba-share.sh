#!/usr/bin/env bash
set -euo pipefail

DRY_RUN=0
LAN_CIDR_DEFAULT="192.168.0.0/16"
LAN_CIDR="$LAN_CIDR_DEFAULT"

usage() {
  cat <<USAGE
Uso: $0 [--dry-run]

Script interativo para configurar Samba em volume já montado.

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
    local ts
    local backup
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

ensure_package() {
  local pkg="$1"
  if dpkg -s "$pkg" >/dev/null 2>&1; then
    log "Pacote já instalado: ${pkg}"
  else
    run_cmd apt-get update
    run_cmd apt-get install -y "$pkg"
  fi
}

pick_mount_base() {
  mapfile -t MOUNTS < <(
    findmnt -rn -o TARGET,FSTYPE,SOURCE | awk '
      $2 !~ /^(tmpfs|devtmpfs|squashfs|overlay)$/ &&
      $1 !~ /^\/(proc|sys|dev|run|boot|snap)(\/|$)/ &&
      $1 != "/"
    '
  )

  if [[ "${#MOUNTS[@]}" -eq 0 ]]; then
    err "Nenhum ponto de montagem adequado encontrado."
    exit 1
  fi

  echo "Pontos de montagem disponíveis:"
  local i=1
  for line in "${MOUNTS[@]}"; do
    printf '  %d) %s\n' "$i" "$line"
    ((i++))
  done

  while true; do
    read -r -p "Escolha o número do volume base para o compartilhamento: " choice
    if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#MOUNTS[@]} )); then
      break
    fi
    warn "Opção inválida."
  done

  BASE_PATH="$(awk '{print $1}' <<<"${MOUNTS[$((choice-1))]}")"
  log "Volume base selecionado: ${BASE_PATH}"
}

ask_share_details() {
  local re_share='^[A-Za-z0-9._-]+$'
  local re_user='^[a-z_][a-z0-9_-]*[$]?$'
  local re_cidr='^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[1-2][0-9]|3[0-2])$'

  read -r -p "Nome da pasta (será criada dentro do volume base): " FOLDER_NAME
  FOLDER_NAME="${FOLDER_NAME:-compartilhado}"
  if [[ ! "$FOLDER_NAME" =~ $re_share ]]; then
    err "Nome de pasta inválido. Use apenas letras, números, ponto, underscore e hífen."
    exit 1
  fi

  SHARE_PATH="${BASE_PATH%/}/${FOLDER_NAME}"

  read -r -p "Nome do compartilhamento Samba [${FOLDER_NAME}]: " SHARE_NAME
  SHARE_NAME="${SHARE_NAME:-$FOLDER_NAME}"
  if [[ ! "$SHARE_NAME" =~ $re_share ]]; then
    err "Nome do compartilhamento inválido. Use apenas letras, números, ponto, underscore e hífen."
    exit 1
  fi

  while true; do
      read -r -p "Usuário Samba: " SAMBA_USER
      if [[ -z "$SAMBA_USER" ]]; then
        err "Usuário Samba não pode ser vazio."
        continue
      fi
      if [[ ! "$SAMBA_USER" =~ $re_user ]]; then
        err "Usuário inválido. Exemplo válido: samba_user"
        continue
      fi
      break
  done

  while true; do
    read -r -p "CIDR da LAN para liberar no firewall [${LAN_CIDR_DEFAULT}]: " LAN_CIDR
    LAN_CIDR="${LAN_CIDR:-$LAN_CIDR_DEFAULT}"
    if [[ "$LAN_CIDR" =~ $re_cidr ]]; then
      break
    fi
    warn "CIDR inválido. Exemplo válido: 192.168.1.0/24"
  done
}

ensure_user_and_group() {
  if ! getent group sambashare >/dev/null 2>&1; then
    run_cmd groupadd sambashare
  fi

  if id "$SAMBA_USER" >/dev/null 2>&1; then
    log "Usuário Linux já existe: ${SAMBA_USER}"
  else
    run_cmd useradd -m -s /usr/sbin/nologin "$SAMBA_USER"
  fi

  run_cmd usermod -aG sambashare "$SAMBA_USER"
}

setup_path_perms() {
  run_cmd mkdir -p "$SHARE_PATH"
  run_cmd chown root:sambashare "$SHARE_PATH"
  run_cmd chmod 2770 "$SHARE_PATH"
}

setup_samba_password() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    warn "Dry-run ativo: senha Samba não será definida."
    return
  fi

  local pass1 pass2
  while true; do
    read -r -s -p "Senha Samba para ${SAMBA_USER}: " pass1
    echo
    read -r -s -p "Confirme a senha Samba: " pass2
    echo

    [[ -n "$pass1" ]] || {
      warn "Senha vazia não é permitida."
      continue
    }

    [[ "$pass1" == "$pass2" ]] || {
      warn "Senhas não conferem. Tente novamente."
      continue
    }

    break
  done

  if ! printf '%s\n%s\n' "$pass1" "$pass1" | smbpasswd -a -s "$SAMBA_USER"; then
    err "Falha ao criar senha Samba."
    exit 1
  fi

  if ! smbpasswd -e "$SAMBA_USER"; then
    err "Falha ao habilitar usuário Samba."
    exit 1
  fi

  unset pass1 pass2

  log "Senha Samba configurada para ${SAMBA_USER}."
}

upsert_share_block() {
  local conf="/etc/samba/smb.conf"
  backup_file "$conf"

  if grep -Fxq "[${SHARE_NAME}]" "$conf"; then
    warn "Share [${SHARE_NAME}] já existe no smb.conf."
    if ! confirm "Deseja manter sem alterações nesse bloco?"; then
      err "Edite manualmente o bloco existente e rode novamente."
      exit 1
    fi
    return
  fi

  local block
  block="
[${SHARE_NAME}]
   path = ${SHARE_PATH}
   browseable = yes
   read only = no
   writable = yes
   valid users = ${SAMBA_USER}
   force group = sambashare
   create mask = 0660
   directory mask = 2770
"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '[DRY-RUN] append bloco Samba em %q\n' "$conf"
    printf '%s\n' "$block"
  else
    printf '%s\n' "$block" >> "$conf"
  fi
}

validate_and_restart_samba() {
  if ! run_cmd testparm -s; then
    err "Configuração Samba inválida."
    exit 1
  fi

  run_cmd systemctl enable smbd
  run_cmd systemctl restart smbd

  log "Samba validado e reiniciado."
}

configure_ufw_if_enabled() {
  if ! command -v ufw >/dev/null 2>&1; then
    warn "UFW não encontrado; instalando."
    ensure_package ufw
  fi

  if ufw status | grep -qiE '^Status:\s*(active|ativo)'; then
    log "UFW ativo: liberando SMB para ${LAN_CIDR}."
    run_cmd ufw allow from "$LAN_CIDR" to any port 137 proto udp
    run_cmd ufw allow from "$LAN_CIDR" to any port 138 proto udp
    run_cmd ufw allow from "$LAN_CIDR" to any port 139 proto tcp
    run_cmd ufw allow from "$LAN_CIDR" to any port 445 proto tcp
    run_cmd ufw status numbered
  else
    warn "UFW está inativo. Nenhuma regra de firewall foi alterada."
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

  log "Iniciando configuração interativa do Samba."
  [[ "$DRY_RUN" -eq 1 ]] && warn "Modo DRY-RUN ativo: nenhuma alteração será aplicada."

  ensure_package samba
  pick_mount_base
  ask_share_details

  ensure_user_and_group
  setup_path_perms
  upsert_share_block
  setup_samba_password
  validate_and_restart_samba
  configure_ufw_if_enabled

  echo
  echo "Resumo:"
  echo "  Share Samba:   [${SHARE_NAME}]"
  echo "  Caminho:       ${SHARE_PATH}"
  echo "  Usuário Samba: ${SAMBA_USER}"
  echo "  LAN liberada:  ${LAN_CIDR}"
  echo "  Serviço smbd:  configurado"
  [[ "$DRY_RUN" -eq 1 ]] && echo "  Execução:      simulação (dry-run)"
}

main "$@"
