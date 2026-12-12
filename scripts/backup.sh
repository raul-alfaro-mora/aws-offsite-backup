#!/usr/bin/env bash
# =============================================================
# backup.sh: copia externa cifrada y deduplicada del homelab a AWS S3
#            (restic + aviso por email con SNS)
# Proyecto: small-business-backup-aws
# Uso:      ./backup.sh [--dry-run] [--iniciar] [--ayuda]
# =============================================================

# Para el script ante cualquier error, variable sin definir o fallo en una tubería
set -euo pipefail

# Por defecto el script trabaja de verdad; --dry-run lo cambia a simulación
DRY_RUN=false
INICIAR=false

# Muestra cómo se usa el script
mostrar_ayuda() {
  cat <<'AYUDA'
Uso: backup.sh [opciones]

  --dry-run   Simula: muestra lo que haría, sin subir, borrar ni enviar nada
  --iniciar   Crea el repositorio restic en S3 (solo la primera vez) y sale
  --ayuda     Muestra esta ayuda
AYUDA
}

# Recorre los argumentos que se le pasan al script
for arg in "$@"; do
  case "$arg" in
    --dry-run)         DRY_RUN=true ;;
    --iniciar)         INICIAR=true ;;
    --ayuda|-h|--help) mostrar_ayuda; exit 0 ;;
    *)                 echo "Opción desconocida: $arg" >&2; mostrar_ayuda; exit 1 ;;
  esac
done

# ---------- Configuración y requisitos ----------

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
for var in RESTIC_REPO RESTIC_PASSWORD_FILE AWS_PERFIL AWS_REGION SNS_TOPIC_ARN \
           KEEP_DAILY KEEP_WEEKLY KEEP_MONTHLY; do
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
for programa in restic aws; do
  if ! command -v "$programa" > /dev/null; then
    echo "ERROR: no encuentro '$programa'. Instálalo antes de seguir." >&2
    exit 1
  fi
done

# La contraseña del repositorio va en un archivo aparte (chmod 600)
if [ ! -r "$RESTIC_PASSWORD_FILE" ]; then
  echo "ERROR: no puedo leer el archivo de contraseña $RESTIC_PASSWORD_FILE" >&2
  exit 1
fi

# restic y aws leen estas variables de entorno: qué repositorio, qué contraseña,
# qué perfil de ~/.aws/credentials y qué región usar
export RESTIC_REPOSITORY="$RESTIC_REPO"
export RESTIC_PASSWORD_FILE
export AWS_PROFILE="$AWS_PERFIL"
export AWS_DEFAULT_REGION="$AWS_REGION"

# Clase de almacenamiento de los datos (restic deja los metadatos en STANDARD)
OPCIONES_S3=(-o "s3.storage-class=${S3_STORAGE_CLASS:-STANDARD}")

# Solo la primera vez: crea el repositorio y sale
if [ "$INICIAR" = true ]; then
  restic init "${OPCIONES_S3[@]}"
  echo "Repositorio creado. Guarda la contraseña de $RESTIC_PASSWORD_FILE en tu gestor de contraseñas."
  exit 0
fi

# ---------- Log con fecha ----------

# Carpeta de logs: la de backup.conf si la define, si no scripts/logs
DIR_LOGS="${DIR_LOGS:-${DIR_SCRIPT}/logs}"
mkdir -p "$DIR_LOGS"
LOG="${DIR_LOGS}/backup-$(date +%Y-%m-%d_%H%M%S).log"

# A partir de aquí, todo lo que se escriba sale en pantalla Y se guarda en el log
exec > >(tee -a "$LOG") 2>&1
echo "Inicio: $(date '+%Y-%m-%d %H:%M:%S') en $(hostname)"
echo "Log:    $LOG"

# ---------- Aviso por email (SNS) ----------

# Resumen que se añade al email (se rellena tras el backup)
RESUMEN=""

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
${RESUMEN}
Log:      ${LOG}"

  if [ "$DRY_RUN" = true ]; then
    echo "--- [SIMULACIÓN] Se enviaría este email ---"
    echo "Asunto: $asunto"
    echo "$mensaje"
    return
  fi

  # Si falla el envío, avisa en el log pero no rompe el script
  if ! aws sns publish --topic-arn "$SNS_TOPIC_ARN" \
       --subject "$asunto" --message "$mensaje" > /dev/null; then
    echo "AVISO: no se pudo enviar el email por SNS" >&2
  fi
}

# Si el script se para por un error inesperado, también avisa
trap 'enviar_aviso ERROR "Fallo inesperado en la línea $LINENO"' ERR

# Dice en qué modo va a trabajar
if [ "$DRY_RUN" = true ]; then
  echo "Modo: SIMULACIÓN (no se sube, borra ni envía nada)"
else
  echo "Modo: REAL"
fi

# Resumen de la configuración cargada
echo "Repositorio: $RESTIC_REPO"
echo "Perfil:      $AWS_PERFIL ($AWS_REGION)"
echo "Carpetas:    ${CARPETAS[*]}"
echo "Retención:   ${KEEP_DAILY} diarias, ${KEEP_WEEKLY} semanales, ${KEEP_MONTHLY} mensuales"

# ---------- Comprobar el repositorio ----------

# Si no se puede abrir (no existe, contraseña mala, sin permisos...), error
if ! restic cat config > /dev/null; then
  echo "ERROR: no puedo abrir el repositorio. ¿Lo creaste con --iniciar?" >&2
  enviar_aviso ERROR "No se pudo abrir el repositorio restic."
  exit 1
fi

# ---------- Backup ----------

# Lista donde se apuntan los fallos, y las carpetas que sí existen
FALLOS=()
EXISTENTES=()

for carpeta in "${CARPETAS[@]}"; do
  # Si la carpeta no existe, se apunta como fallo y se pasa a la siguiente
  if [ ! -d "$carpeta" ]; then
    echo "ERROR: no existe la carpeta $carpeta" >&2
    FALLOS+=("no existe $carpeta")
    continue
  fi
  EXISTENTES+=("$carpeta")
done

# Opciones del backup; en simulación se le añade el --dry-run de restic
OPCIONES_BACKUP=(--tag auto "${OPCIONES_S3[@]}")
OPCIONES_FORGET=(--keep-daily "$KEEP_DAILY" --keep-weekly "$KEEP_WEEKLY"
                 --keep-monthly "$KEEP_MONTHLY" --prune)
if [ "$DRY_RUN" = true ]; then
  OPCIONES_BACKUP+=(--dry-run)
  OPCIONES_FORGET+=(--dry-run)
fi

# Copia temporal de la salida de restic, para sacar el resumen al email
SALIDA="$(mktemp)"

if [ "${#EXISTENTES[@]}" -gt 0 ]; then
  echo "== Backup de: ${EXISTENTES[*]}"
  # Un solo snapshot con todas las carpetas; restic solo sube lo que ha cambiado
  if restic backup "${EXISTENTES[@]}" "${OPCIONES_BACKUP[@]}" | tee "$SALIDA"; then
    # Línea de restic con lo que se ha subido de verdad (lo nuevo)
    RESUMEN="$(grep -E 'Added to the repo|would add' "$SALIDA" || true)"

    # ---------- Retención: borrar snapshots viejos ----------
    echo "== Retención (forget + prune)"
    if ! restic forget "${OPCIONES_FORGET[@]}"; then
      FALLOS+=("falló la limpieza (forget/prune)")
    fi
  else
    # Código 3 = backup hecho, pero algunos archivos no se pudieron leer
    FALLOS+=("restic backup terminó con errores (código ${PIPESTATUS[0]})")
  fi
fi
rm -f "$SALIDA"

# ---------- Resultado final y aviso ----------

# OK si no hubo fallos, ERROR si algo falló
if [ "${#FALLOS[@]}" -eq 0 ]; then
  echo "Resultado: OK"
  enviar_aviso OK "Todo copiado sin errores."
else
  echo "Resultado: ERROR: $(printf '%s; ' "${FALLOS[@]}")" >&2
  enviar_aviso ERROR "Fallos: $(printf '%s; ' "${FALLOS[@]}")"
  exit 1
fi
