#!/usr/bin/env bash

set -Eeuo pipefail
umask 0077

# Configuración
export HOME="/tmp"
export AWS_DEFAULT_REGION="auto"

NAMESPACE="immich"
DEPLOYMENT="immich-server"
SELECTOR="app=immich-server"

LIBRARY="/mnt/storage/immich"
BACKUP_DIR="$LIBRARY/backups"

BACKUP_HOST="server"
MODE="${MODE:-preflight}"

IMMICH_STOPPED=0

# Logging
log() {
    echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] $*"
}

# Configuración de acceso interno a Kubernetes
SA_DIR="/var/run/secrets/kubernetes.io/serviceaccount"
export KUBECONFIG="/tmp/kubeconfig"

if [[ ! -r "$SA_DIR/token" || ! -r "$SA_DIR/ca.crt" ]]; then
    log "ERROR: No se encontraron las credenciales del ServiceAccount."
    exit 1
fi

log "Configurando acceso interno a Kubernetes..."

API_SERVER="https://kubernetes.default.svc:443"

if [[ -n "${KUBERNETES_SERVICE_HOST:-}" ]]; then
    API_HOST="$KUBERNETES_SERVICE_HOST"

    if [[ "$API_HOST" == *:* ]]; then
        API_HOST="[$API_HOST]"
    fi

    API_SERVER="https://${API_HOST}:${KUBERNETES_SERVICE_PORT_HTTPS:-443}"
fi

cat > "$KUBECONFIG" <<KUBECONFIG_EOF
apiVersion: v1
kind: Config
clusters:
  - name: k3s
    cluster:
      server: ${API_SERVER}
      certificate-authority: ${SA_DIR}/ca.crt
users:
  - name: immich-backup
    user:
      tokenFile: ${SA_DIR}/token
contexts:
  - name: immich-backup
    context:
      cluster: k3s
      user: immich-backup
      namespace: ${NAMESPACE}
current-context: immich-backup
KUBECONFIG_EOF

chmod 600 "$KUBECONFIG"

log "API de Kubernetes: $API_SERVER"

# Cliente Kubernetes
k() {
    kubectl \
        --namespace="$NAMESPACE" \
        --request-timeout=10s \
        "$@"
}

# Comprobar disponibilidad de Immich
immich_ready() {
    k get deployment "$DEPLOYMENT" -o json |
        jq -e '
            .spec.replicas == 1 and
            .status.readyReplicas == 1 and
            .status.availableReplicas == 1 and
            .status.observedGeneration >= .metadata.generation
        ' > /dev/null
}

# Recuperar Immich ante errores
cleanup() {
    local exit_code=$?
    local deadline

    trap - EXIT
    trap '' TERM INT

    if [[ "$IMMICH_STOPPED" -eq 1 ]]; then
        log "Iniciando nuevamente Immich Server..."

        deadline=$((SECONDS + 180))

        until k scale deployment "$DEPLOYMENT" --replicas=1; do
            if (( SECONDS >= deadline )); then
                log "ERROR: No se pudo reactivar Immich."
                exit 1
            fi

            sleep 3
        done

        until immich_ready; do
            if (( SECONDS >= deadline )); then
                log "ERROR: Immich no está disponible."
                exit 1
            fi

            sleep 3
        done

        log "Immich Server disponible."
    fi

    if [[ "$exit_code" -eq 0 ]]; then
        log "Proceso finalizado correctamente."
    else
        log "ERROR: Proceso finalizado con código $exit_code."
    fi

    exit "$exit_code"
}

trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

log "===== Inicio del respaldo Immich ====="
log "Modo de ejecución: $MODE"

# Validar modo de ejecución
case "$MODE" in
    preflight|trial|monthly)
        ;;
    *)
        log "ERROR: Modo de ejecución desconocido."
        exit 1
        ;;
esac

# Validar dependencias
log "Comprobando dependencias..."

restic version
kubectl version --client

# Validar almacenamiento
log "Comprobando almacenamiento..."

if [[ ! -d "$LIBRARY" || ! -d "$BACKUP_DIR" ]]; then
    log "ERROR: No se encontró la biblioteca de Immich."
    exit 1
fi

find "$LIBRARY" \
    \( ! -readable -o \( -type d ! -executable \) \) \
    -print -quit > /tmp/unreadable-files

if [[ -s /tmp/unreadable-files ]]; then
    log "ERROR: Existen archivos o directorios inaccesibles."
    cat /tmp/unreadable-files
    exit 1
fi

log "Permisos de lectura correctos."

# Validar disponibilidad de Immich
log "Comprobando estado de Immich..."

if ! immich_ready; then
    log "ERROR: Se esperaba una réplica disponible."
    exit 1
fi

pods=$(k get pods -l "$SELECTOR" -o name)

if [[ -z "$pods" ]]; then
    log "ERROR: No se encontraron pods de Immich Server."
    exit 1
fi

log "Immich Server disponible."

# Buscar el último dump de PostgreSQL
log "Buscando respaldo de PostgreSQL..."

find "$BACKUP_DIR" \
    -type f \
    -name 'immich-db-backup-*.sql.gz' \
    -printf '%T@ %p\n' |
    sort -nr > /tmp/immich-dumps

if ! read -r timestamp latest_dump < /tmp/immich-dumps; then
    log "ERROR: No se encontraron dumps de PostgreSQL."
    exit 1
fi

log "Último dump: $latest_dump"

# Validar tamaño y antigüedad del dump
if [[ ! -s "$latest_dump" ]]; then
    log "ERROR: El dump está vacío."
    exit 1
fi

dump_age=$(( $(date +%s) - $(stat -c %Y "$latest_dump") ))

if (( dump_age > 172800 || dump_age < 0 )); then
    log "ERROR: El dump supera las 48 horas o tiene fecha inválida."
    exit 1
fi

log "Antigüedad del dump: $((dump_age / 3600)) horas."

# Validar integridad del archivo comprimido
log "Validando compresión del dump..."

gzip -t "$latest_dump"

log "Archivo comprimido válido."

# Verificar conexión con Cloudflare R2
log "Comprobando conexión con Restic..."

restic snapshots --tag immich

# Política de retención
RETENTION=(
    --tag immich
    --host "$BACKUP_HOST"
    --path "$LIBRARY"
    --group-by host
    --keep-last 1
)

# Modo de diagnóstico
if [[ "$MODE" == "preflight" ]]; then
    log "Simulando política de retención..."

    restic forget "${RETENTION[@]}" --dry-run

    log "Preflight completado correctamente."
    exit 0
fi

# Detener Immich Server
log "Deteniendo Immich Server..."

IMMICH_STOPPED=1

k scale deployment "$DEPLOYMENT" \
    --current-replicas=1 \
    --replicas=0

# Esperar la eliminación de los pods
for attempt in {1..60}; do
    pods=$(k get pods -l "$SELECTOR" -o name)

    if [[ -z "$pods" ]]; then
        break
    fi

    sleep 3
done

pods=$(k get pods -l "$SELECTOR" -o name)

if [[ -n "$pods" ]]; then
    log "ERROR: Immich Server no se detuvo correctamente."
    exit 1
fi

log "Immich Server detenido correctamente."

# Ejecutar respaldo
log "Iniciando respaldo Restic hacia Cloudflare R2..."

restic backup "$LIBRARY" \
    --host "$BACKUP_HOST" \
    --tag immich \
    --tag monthly

log "Respaldo Restic finalizado."

# Comprobar integridad del repositorio
log "Verificando repositorio Restic..."

restic check

log "Verificación completada."

# Aplicar política de retención
if [[ "$MODE" == "monthly" ]]; then
    log "Aplicando política de retención..."

    restic forget "${RETENTION[@]}" --prune

    log "Retención aplicada."
else
    log "Simulando política de retención..."

    restic forget "${RETENTION[@]}" --dry-run

    log "Simulación completada."
fi

# Mostrar snapshots disponibles
log "Snapshots disponibles:"

restic snapshots --tag immich

log "===== Operaciones de respaldo completadas ====="

# El trap EXIT se encarga de reactivar Immich.
