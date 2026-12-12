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
