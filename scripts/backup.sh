#!/usr/bin/env bash
# =============================================================
# backup.sh: copia externa cifrada del homelab a AWS S3 (rclone + SNS)
# Proyecto: homelab-backup-aws
# Uso:      ./backup.sh [--dry-run] [--ayuda]
# =============================================================

# Para el script ante cualquier error, variable sin definir o fallo en una tubería
set -euo pipefail

# Por defecto el script trabaja de verdad; --dry-run lo cambia a simulación
DRY_RUN=false

# Muestra cómo se usa el script
mostrar_ayuda() {
  cat <<'AYUDA'
Uso: backup.sh [opciones]

  --dry-run   Simula: muestra lo que haría, sin subir ni enviar nada
  --ayuda     Muestra esta ayuda
AYUDA
}

# Recorre los argumentos que se le pasan al script
for arg in "$@"; do
  case "$arg" in
    --dry-run)         DRY_RUN=true ;;
    --ayuda|-h|--help) mostrar_ayuda; exit 0 ;;
    *)                 echo "Opción desconocida: $arg" >&2; mostrar_ayuda; exit 1 ;;
  esac
done

# ---------- Fase 6.2: configuración y requisitos ----------

# Carpeta donde está este script, para buscar backup.conf a su lado
DIR_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="${DIR_SCRIPT}/backup.conf"

# Si no existe backup.conf, avisa y sale
if [ ! -f "$CONFIG" ]; then
  echo "ERROR: no encuentro $CONFIG" >&2
  echo "Copia backup.conf.example como backup.conf y rellénalo." >&2
  exit 1
fi

# Carga las variables de backup.conf como si estuvieran escritas aquí
source "$CONFIG"

# Comprueba que las variables obligatorias existen y no están vacías
for var in RCLONE_REMOTO AWS_PERFIL SNS_TOPIC_ARN; do
  if [ -z "${!var:-}" ]; then
    echo "ERROR: falta la variable $var en $CONFIG" >&2
    exit 1
  fi
done

# CARPETAS es una lista: comprueba que existe y tiene al menos una carpeta
if [ -z "${CARPETAS+x}" ] || [ "${#CARPETAS[@]}" -eq 0 ]; then
  echo "ERROR: CARPETAS está vacía en $CONFIG" >&2
  exit 1
fi

# Comprueba que los programas que necesita están instalados
for programa in rclone aws; do
  if ! command -v "$programa" > /dev/null; then
    echo "ERROR: no encuentro '$programa'. Instálalo antes de seguir." >&2
    exit 1
  fi
done

# ---------- Fase 6.4: log con fecha ----------

# Carpeta de logs: la de backup.conf si la define, si no scripts/logs
DIR_LOGS="${DIR_LOGS:-${DIR_SCRIPT}/logs}"
mkdir -p "$DIR_LOGS"
LOG="${DIR_LOGS}/backup-$(date +%Y-%m-%d_%H%M%S).log"

# A partir de aquí, todo lo que se escriba sale en pantalla Y se guarda en el log
exec > >(tee -a "$LOG") 2>&1
echo "Inicio: $(date '+%Y-%m-%d %H:%M:%S') en $(hostname)"
echo "Log:    $LOG"

# ---------- Fase 6.5: aviso por email (SNS) ----------

# La región va dentro del ARN (4º campo separado por ":")
REGION_SNS="$(echo "$SNS_TOPIC_ARN" | cut -d: -f4)"

# Envía el aviso; en simulación solo muestra lo que enviaría
enviar_aviso() {
  local estado="$1" detalle="$2"
  local asunto="Backup ${estado} - $(hostname) - $(date +%Y-%m-%d)"
  local mensaje
  mensaje="Estado:   ${estado}
Equipo:   $(hostname)
Fecha:    $(date '+%Y-%m-%d %H:%M:%S')
Duración: ${SECONDS} s
Carpetas: ${CARPETAS[*]}
${detalle}
Log:      ${LOG}"

  if [ "$DRY_RUN" = true ]; then
    echo "--- [SIMULACIÓN] Se enviaría este email ---"
    echo "Asunto: $asunto"
    echo "$mensaje"
    return
  fi

  # Si falla el envío, avisa en el log pero no rompe el script
  if ! aws sns publish --profile "$AWS_PERFIL" --region "$REGION_SNS" \
       --topic-arn "$SNS_TOPIC_ARN" --subject "$asunto" --message "$mensaje" > /dev/null; then
    echo "AVISO: no se pudo enviar el email por SNS" >&2
  fi
}

# Si el script se para por un error inesperado, también avisa
trap 'enviar_aviso ERROR "Fallo inesperado en la línea $LINENO"' ERR

# Dice en qué modo va a trabajar
if [ "$DRY_RUN" = true ]; then
  echo "Modo: SIMULACIÓN (no se sube ni se envía nada)"
else
  echo "Modo: REAL"
fi

# Resumen de la configuración cargada
echo "Remoto:   $RCLONE_REMOTO"
echo "Perfil:   $AWS_PERFIL"
echo "Carpetas: ${CARPETAS[*]}"

# ---------- Fase 6.3: copia de cada carpeta ----------

# Opciones de rclone; en simulación se le añade su propio --dry-run
OPCIONES_RCLONE=(--verbose)
if [ "$DRY_RUN" = true ]; then
  OPCIONES_RCLONE+=(--dry-run)
fi

# Lista donde se apuntan las carpetas que fallen
FALLOS=()

for carpeta in "${CARPETAS[@]}"; do
  # Si la carpeta no existe, se apunta como fallo y se pasa a la siguiente
  if [ ! -d "$carpeta" ]; then
    echo "ERROR: no existe la carpeta $carpeta" >&2
    FALLOS+=("$carpeta")
    continue
  fi

  # Destino: el remoto + el nombre de la carpeta (p. ej. aws-crypt:fotos)
  destino="${RCLONE_REMOTO}$(basename "$carpeta")"
  echo "Copiando $carpeta -> $destino"

  # sync deja el destino igual que el origen; si falla, se apunta
  if ! rclone sync "$carpeta" "$destino" "${OPCIONES_RCLONE[@]}"; then
    FALLOS+=("$carpeta")
  fi
done

# ---------- Resultado final y aviso ----------

# OK si no hubo fallos, ERROR si alguna carpeta falló
if [ "${#FALLOS[@]}" -eq 0 ]; then
  echo "Resultado: OK"
  enviar_aviso OK "Todo copiado sin errores."
else
  echo "Resultado: ERROR en ${#FALLOS[@]} carpeta(s): ${FALLOS[*]}" >&2
  enviar_aviso ERROR "Fallaron: ${FALLOS[*]}"
  exit 1
fi
