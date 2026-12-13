#!/usr/bin/env bash
# =============================================================
# setup.sh: asistente con menús para instalar y usar backup.sh
#           sin editar archivos a mano
# Proyecto: small-business-backup-aws
# Uso:      sudo ./setup.sh   (en la misma carpeta que backup.sh)
# =============================================================

# Sin "set -e": whiptail devuelve error cuando pulsas Cancelar y no queremos que el script se pare
set -uo pipefail

DIR_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="${DIR_SCRIPT}/backup.conf"
BACKUP="${DIR_SCRIPT}/backup.sh"
CRON="/etc/cron.d/backup-aws"
TITULO="small-business-backup-aws"

# backup.sh tiene que poder ejecutarse (al descargarlo a veces pierde el permiso x)
[ -f "$BACKUP" ] && [ ! -x "$BACKUP" ] && chmod +x "$BACKUP" 2>/dev/null

# ---------- Utilidades de pantalla ----------

# whiptail es el programa que dibuja los menús (el mismo del instalador de Debian)
if ! command -v whiptail > /dev/null; then
  echo "Falta 'whiptail'. Instálalo con: apt install whiptail" >&2
  exit 1
fi

# Mensaje con botón OK
aviso() { whiptail --title "$TITULO" --msgbox "$1" 0 0; }

# Pregunta sí/no: devuelve 0 si es sí
pregunta() { whiptail --title "$TITULO" --yesno "$1" 0 0; }

# Pide un texto. $1 = pregunta, $2 = valor por defecto. Lo escribe en la salida.
pedir() { whiptail --title "$TITULO" --inputbox "$1" 0 70 "${2:-}" 3>&1 1>&2 2>&3; }

# Ejecuta un comando, muestra lo que sale y espera a que pulses Enter
ejecutar() {
  clear
  echo "\$ $*"
  echo
  "$@"
  local codigo=$?
  echo
  if [ $codigo -eq 0 ]; then echo "Terminado correctamente."; else echo "Terminó con errores (código $codigo)."; fi
  read -rp "Pulsa Enter para volver al menú..." _
  return $codigo
}

# Lee un valor de backup.conf (si existe) para usarlo como valor por defecto.
# $1 = variable, $2 = valor si no hay. Con listas (CARPETAS) devuelve todos los elementos.
valor_actual() {
  local v=""
  [ -f "$CONFIG" ] && v=$( source "$CONFIG" 2>/dev/null; eval "echo \"\${$1[*]:-}\"" )
  echo "${v:-${2:-}}"
}

# Carga backup.conf y exporta lo que restic y aws necesitan (igual que backup.sh)
cargar_config() {
  if [ ! -f "$CONFIG" ]; then
    aviso "Todavía no hay configuración. Usa primero \"Configurar\"."
    return 1
  fi
  source "$CONFIG"
  export RESTIC_REPOSITORY="$RESTIC_REPO" RESTIC_PASSWORD_FILE
  export AWS_PROFILE="$AWS_PERFIL" AWS_DEFAULT_REGION="$AWS_REGION"
}

necesita_root() {
  if [ "$(id -u)" -ne 0 ]; then
    aviso "Este paso necesita root. Vuelve a abrir el asistente con: sudo $0"
    return 1
  fi
}

# ---------- 1. Requisitos ----------

requisitos() {
  local informe="" falta=()
  for p in restic aws; do
    if command -v "$p" > /dev/null; then
      informe+="[OK] $p: $("$p" --version 2>&1 | head -1)\n"
    else
      informe+="[FALTA] $p: no instalado\n"
      falta+=("$p")
    fi
  done
  [ -f "$BACKUP" ] && informe+="[OK] backup.sh en $DIR_SCRIPT\n" || informe+="[FALTA] No encuentro backup.sh junto a este asistente\n"
  [ -f "$CONFIG" ] && informe+="[OK] backup.conf creado\n" || informe+="[--] backup.conf todavía no existe (paso Configurar)\n"

  if [ ${#falta[@]} -eq 0 ]; then
    aviso "$(echo -e "$informe")\nTodo listo."
    return
  fi
  if pregunta "$(echo -e "$informe")\n¿Instalo lo que falta con apt? (restic y awscli)"; then
    necesita_root || return
    local paquetes=()
    for p in "${falta[@]}"; do [ "$p" = aws ] && paquetes+=(awscli) || paquetes+=("$p"); done
    ejecutar apt-get install -y "${paquetes[@]}"
  fi
}

# ---------- 2. Credenciales de AWS ----------

credenciales() {
  local perfil
  perfil=$(pedir "Nombre del perfil de AWS CLI para el usuario de backup:" "$(valor_actual AWS_PERFIL backup)") || return
  perfil=${perfil:-backup}
  aviso "Ahora te pedirá la Access Key ID y la Secret Access Key del usuario IAM de backup (NO las de admin), y la región.\n\nSe guardan en ~/.aws/credentials, nunca en backup.conf."
  clear
  aws configure --profile "$perfil"
  echo
  echo "Comprobando con qué usuario estás conectado:"
  aws sts get-caller-identity --profile "$perfil"
  read -rp "Debería decir \"user/...\" de tu usuario de backup. Pulsa Enter..." _
}

# ---------- 3. Configurar backup.conf ----------

configurar() {
  local bucket region repo perfil sns clase carpetas diarias semanales mensuales pass_file

  if pregunta "¿Creaste la parte de AWS con la plantilla de CloudFormation?\n\nSi dices que sí, leo el bucket, la región y el topic SNS de sus Outputs (necesita permisos para leer el stack: usa el perfil admin)."; then
    local stack perfil_admin
    stack=$(pedir "Nombre del stack de CloudFormation:" "backup") || return
    perfil_admin=$(pedir "Perfil de AWS CLI con permisos para leerlo:" "admin") || return
    region=$(pedir "Región del stack:" "eu-south-2") || return
    # Lee un Output del stack por su nombre
    leer_output() {
      aws cloudformation describe-stacks --stack-name "$stack" --region "$region" --profile "$perfil_admin" \
        --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text
    }
    local error
    if ! error=$(leer_output BucketName 2>&1); then aviso "No pude leer el stack:\n\n$error"; return; fi
    bucket=$(leer_output BucketName)
    sns=$(leer_output SnsTopicArn)
  fi

  bucket=$(pedir "Nombre del bucket de S3:" "${bucket:-}") || return
  region=$(pedir "Región de AWS (ej. eu-south-2):" "${region:-$(valor_actual AWS_REGION eu-south-2)}") || return
  repo="s3:s3.${region}.amazonaws.com/${bucket}/restic"
  repo=$(pedir "Repositorio restic (normalmente no hace falta cambiarlo):" "$repo") || return
  perfil=$(pedir "Perfil de AWS CLI del usuario de backup:" "$(valor_actual AWS_PERFIL backup)") || return
  sns=$(pedir "ARN del topic SNS para los emails:" "${sns:-$(valor_actual SNS_TOPIC_ARN)}") || return

  clase=$(whiptail --title "$TITULO" --menu "Clase de almacenamiento (lo nuevo que se suba):" 0 0 0 \
    GLACIER_IR  "Barata y se lee al momento (recomendada)" \
    STANDARD_IA "Más cara, mínimo 30 días" \
    STANDARD    "La más cara, sin mínimos" 3>&1 1>&2 2>&3) || return

  carpetas=$(pedir "Carpetas a copiar, separadas por espacios (sin espacios dentro de cada ruta):" \
    "$(valor_actual CARPETAS "/mnt/backups/offsite /mnt/backups/host")") || return

  diarias=$(pedir "¿Cuántas copias diarias guardo?" "$(valor_actual KEEP_DAILY 7)") || return
  semanales=$(pedir "¿Cuántas semanales?" "$(valor_actual KEEP_WEEKLY 4)") || return
  mensuales=$(pedir "¿Cuántas mensuales?" "$(valor_actual KEEP_MONTHLY 6)") || return
  pass_file=$(valor_actual RESTIC_PASSWORD_FILE /root/.config/restic/password)

  # Comprueba que las carpetas existen (solo avisa: a lo mejor aún no las has creado)
  local faltan=""
  for c in $carpetas; do [ -d "$c" ] || faltan+="  $c\n"; done
  [ -n "$faltan" ] && aviso "Ojo, estas carpetas no existen ahora mismo:\n\n$faltan\nbackup.sh avisará por email si siguen sin existir."

  # Escribe backup.conf (guarda una copia del anterior)
  [ -f "$CONFIG" ] && cp "$CONFIG" "${CONFIG}.anterior"
  {
    echo "# Generado por setup.sh el $(date '+%F %T'). Puedes editarlo a mano."
    echo "RESTIC_REPO=\"$repo\""
    echo "RESTIC_PASSWORD_FILE=\"$pass_file\""
    echo "S3_STORAGE_CLASS=\"$clase\""
    echo "AWS_PERFIL=\"$perfil\""
    echo "AWS_REGION=\"$region\""
    echo "SNS_TOPIC_ARN=\"$sns\""
    echo "CARPETAS=("
    for c in $carpetas; do echo "  \"$c\""; done
    echo ")"
    echo "KEEP_DAILY=$diarias"
    echo "KEEP_WEEKLY=$semanales"
    echo "KEEP_MONTHLY=$mensuales"
  } > "$CONFIG"
  chmod 600 "$CONFIG"
  aviso "Guardado en $CONFIG\n\n$(cat "$CONFIG")"
}

# ---------- 4. Contraseña de restic ----------

contrasena() {
  local fichero
  fichero=$(valor_actual RESTIC_PASSWORD_FILE /root/.config/restic/password)
  if [ -s "$fichero" ]; then
    aviso "Ya existe una contraseña en $fichero.\n\nNo la cambio: si el repositorio ya está creado, perderías el acceso a las copias."
    return
  fi
  pregunta "Voy a crear una contraseña aleatoria en:\n$fichero\n\nTe la enseñaré UNA vez para que la guardes en tu gestor de contraseñas. Sin ella no se puede restaurar NADA. ¿Sigo?" || return
  mkdir -p "$(dirname "$fichero")"
  ( umask 077; openssl rand -base64 32 > "$fichero" )
  chmod 600 "$fichero"
  aviso "Contraseña del repositorio (cópiala AHORA en tu gestor de contraseñas):\n\n$(cat "$fichero")"
}

# ---------- 5–7. Usar backup.sh ----------

iniciar()  { ejecutar bash "$BACKUP" --iniciar; }
probar()   { ejecutar bash "$BACKUP" --dry-run; }
copiar()   { pregunta "Hago una copia real ahora y la subo a S3. ¿Sigo?" && ejecutar bash "$BACKUP"; }

# ---------- 8. Programar con cron ----------

programar() {
  necesita_root || return
  local actual hora min
  actual=$( [ -f "$CRON" ] && awk '{printf "%02d:%02d", $2, $1}' "$CRON" || echo "05:30")
  hora=$(pedir "¿A qué hora se hace la copia cada día? (HH:MM, 24 h)\nPonla después de tus backups locales." "$actual") || return
  if ! [[ "$hora" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then aviso "Hora no válida: $hora"; return; fi
  min=$((10#${hora#*:})); hora=$((10#${hora%:*}))
  echo "$min $hora * * * root /bin/bash $BACKUP > /dev/null 2>&1" > "$CRON"
  aviso "Programado todos los días a las $(printf '%02d:%02d' "$hora" "$min").\n\nArchivo: $CRON\n$(cat "$CRON")"
}

# ---------- 9. Ver copias ----------

ver_copias() {
  cargar_config || return
  ejecutar restic snapshots
}

# ---------- 10. Restaurar ----------

restaurar() {
  cargar_config || return
  local lista snap ruta destino
  lista=$(restic snapshots --compact 2>/dev/null | awk '$1 ~ /^[0-9a-f]{8}$/ {print $1, $2"_"$3}')
  if [ -z "$lista" ]; then aviso "No encuentro copias (o no puedo abrir el repositorio)."; return; fi
  # shellcheck disable=SC2086
  snap=$(whiptail --title "$TITULO" --menu "¿Qué copia restauro?" 0 0 0 latest "La más reciente" $lista 3>&1 1>&2 2>&3) || return
  ruta=$(pedir "¿Qué restauro? Una ruta o patrón (ej. /mnt/backups/offsite/dump/vzdump-lxc-103-*.tar).\nVacío = todo." "") || return
  destino=$(pedir "¿Dónde lo dejo? (carpeta nueva; no toco los originales)" "/tmp/restaurado") || return
  if [ -n "$ruta" ]; then
    ejecutar restic restore "$snap" --target "$destino" --include "$ruta"
  else
    ejecutar restic restore "$snap" --target "$destino"
  fi
  aviso "Los archivos están en $destino, con su ruta original dentro.\n\nPara un contenedor de Proxmox:\npct restore <ID nuevo> <ruta al .tar> --storage local-lvm"
}

# ---------- Menú principal ----------

while true; do
  opcion=$(whiptail --title "$TITULO" --menu "Elige un paso. La primera vez, ve en orden del 1 al 8." 0 0 0 \
    1 "Comprobar requisitos (restic, AWS CLI)" \
    2 "Credenciales de AWS del usuario de backup" \
    3 "Configurar (bucket, carpetas, retención)" \
    4 "Crear la contraseña de restic" \
    5 "Crear el repositorio en S3 (solo la primera vez)" \
    6 "Prueba sin subir nada (--dry-run)" \
    7 "Hacer una copia ahora" \
    8 "Programar la copia diaria" \
    9 "Ver las copias que hay" \
    10 "Restaurar" \
    0 "Salir" 3>&1 1>&2 2>&3) || break
  case "$opcion" in
    1) requisitos ;;
    2) credenciales ;;
    3) configurar ;;
    4) contrasena ;;
    5) iniciar ;;
    6) probar ;;
    7) copiar ;;
    8) programar ;;
    9) ver_copias ;;
    10) restaurar ;;
    0) break ;;
  esac
done
clear
