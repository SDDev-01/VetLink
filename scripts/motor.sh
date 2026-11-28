#!/usr/bin/env bash
# =====================================================================
# scripts/motor.sh — elige Docker o Podman para los scripts de VetLink.
# No se ejecuta solo: lo cargan migrate.sh, reset-db.sh, semilla-pruebas.sh y
# actualizar-ip.sh con «source».
#
# Cómo se elige el motor (el primero que aplique):
#   1. La opción --podman o --docker del script.
#   2. La variable de entorno VETLINK_MOTOR=podman|docker.
#   3. Docker si «docker compose» funciona; si no, Podman.
#
# Diferencias de podman-compose que se cubren aquí:
#   * «compose ps» no acepta -a ni el nombre de un servicio: el contenedor se
#     busca por las etiquetas com.docker.compose.project / .service.
#   * Los volúmenes no llevan la etiqueta com.docker.compose.volume: se buscan
#     por el nombre «<proyecto>_<volumen>» dentro de los del proyecto.
#   * Se silencia el aviso «Executing external compose provider».
#   * Podman rootless no puede publicar puertos < 1024: se avisa si
#     NGINX_HTTP_PORT del .env no lo tiene en cuenta.
# =====================================================================

VETLINK_MOTOR="${VETLINK_MOTOR:-}"

# Uso en el bucle de opciones de cada script:  --podman|--docker) motor_opcion "${arg}" ;;
motor_opcion() { VETLINK_MOTOR="${1#--}"; }

# Comprueba el motor y deja listos dk (motor) y dc (compose).
# $1: función de error del script que llama.
motor_preparar() {
    local fallar="${1:-false}"
    case "${VETLINK_MOTOR}" in
        docker|podman) ;;
        "")
            if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
                VETLINK_MOTOR=docker
            elif command -v podman >/dev/null 2>&1; then
                VETLINK_MOTOR=podman
            else
                { "${fallar}" "No se encontró Docker ni Podman. Instala Docker Desktop/Engine con Compose, o Podman con podman-compose."; return 1; }
            fi ;;
        *) { "${fallar}" "VETLINK_MOTOR debe ser docker o podman (vale «${VETLINK_MOTOR}»)."; return 1; } ;;
    esac

    command -v "${VETLINK_MOTOR}" >/dev/null 2>&1 || { "${fallar}" "No se encontró «${VETLINK_MOTOR}»."; return 1; }
    if [[ "${VETLINK_MOTOR}" == podman ]]; then
        export PODMAN_COMPOSE_WARNING_LOGS=false
    fi
    local pista=""
    [[ "${VETLINK_MOTOR}" == podman ]] && pista=" Instala podman-compose."
    "${VETLINK_MOTOR}" compose version >/dev/null 2>&1 \
        || { "${fallar}" "«${VETLINK_MOTOR} compose» no está disponible.${pista}"; return 1; }
    export VETLINK_MOTOR
    MOTOR_COMPOSE="${VETLINK_MOTOR} compose"   # para los mensajes al usuario

    if [[ "${VETLINK_MOTOR}" == podman ]]; then
        motor_avisar_puerto
    fi
}

dk() { "${VETLINK_MOTOR}" "$@"; }
dc() { "${VETLINK_MOTOR}" compose "$@"; }

motor_avisar_puerto() {
    [[ -f .env ]] || return 0
    [[ "$(podman info --format '{{.Host.Security.Rootless}}' 2>/dev/null)" == "true" ]] || return 0
    local minimo puerto
    minimo=$(cat /proc/sys/net/ipv4/ip_unprivileged_port_start 2>/dev/null || echo 1024)
    puerto=$(grep -m1 '^NGINX_HTTP_PORT=' .env | cut -d= -f2- | tr -d '\r[:space:]')
    puerto="${puerto:-80}"
    if [[ "${puerto}" =~ ^[0-9]+$ ]] && (( puerto < minimo )); then
        printf '[podman] AVISO: Podman rootless no puede publicar el puerto %s (mínimo %s). Pon NGINX_HTTP_PORT=8081 en .env.\n' \
            "${puerto}" "${minimo}" >&2
    fi
}

# Nombre del proyecto de Compose. $1: carpeta raíz del repositorio.
motor_proyecto() {
    if [[ -n "${COMPOSE_PROJECT_NAME:-}" ]]; then
        printf '%s\n' "${COMPOSE_PROJECT_NAME}"
        return
    fi
    local id=""
    if [[ "${VETLINK_MOTOR}" == podman ]]; then
        # El proyecto cuyos contenedores se crearon desde esta carpeta.
        id=$(podman ps -a -q --filter "label=com.docker.compose.project.working_dir=$1" \
                             --filter "label=com.docker.compose.service=mysql" 2>/dev/null | head -n1 || true)
    else
        id=$(docker compose ps -a -q mysql 2>/dev/null | head -n1 || true)
    fi
    if [[ -n "${id}" ]]; then
        dk inspect -f '{{ index .Config.Labels "com.docker.compose.project" }}' "${id}"
    else
        basename "$1" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-'
        echo
    fi
}

# ID del contenedor de un servicio. $1 proyecto, $2 servicio, $3 = "-a" para incluir detenidos.
motor_contenedor() {
    if [[ "${VETLINK_MOTOR}" == podman ]]; then
        podman ps ${3:-} -q --filter "label=com.docker.compose.project=$1" \
                            --filter "label=com.docker.compose.service=$2" 2>/dev/null | head -n1
    else
        docker compose ps ${3:-} -q "$2" 2>/dev/null | head -n1
    fi
}

# Enciende MySQL y espera a que su healthcheck esté en verde.
# Con Podman no se usa «up --wait»: podman-compose 1.6 espera a TODOS los contenedores
# del proyecto, también a «migrate», que termina y no vuelve a estar running: se cuelga.
# $1: carpeta raíz del repositorio. MOTOR_ESPERA_MYSQL: segundos máximos (180).
motor_levantar_mysql() {
    if [[ "${VETLINK_MOTOR}" != podman ]]; then
        docker compose up -d --wait mysql
        return
    fi
    podman compose up -d mysql >/dev/null || return 1
    local id estado inicio=${SECONDS} maximo="${MOTOR_ESPERA_MYSQL:-180}"
    id=$(motor_contenedor "$(motor_proyecto "$1")" mysql)
    [[ -n "${id}" ]] || { printf '[podman] ERROR: no se encontró el contenedor de mysql.\n' >&2; return 1; }
    until estado=$(podman inspect -f '{{.State.Health.Status}}' "${id}" 2>/dev/null) && [[ "${estado}" == healthy ]]; do
        if (( SECONDS - inicio >= maximo )); then
            printf '[podman] ERROR: MySQL no quedó healthy en %s s (estado: %s). Revisa: podman compose logs mysql\n' \
                "${maximo}" "${estado:-desconocido}" >&2
            return 1
        fi
        sleep 2
    done
}

# Nombre del volumen de Compose. $1 proyecto, $2 volumen declarado en compose.yaml.
motor_volumen() {
    if [[ "${VETLINK_MOTOR}" == podman ]]; then
        podman volume ls -q --filter "label=com.docker.compose.project=$1" 2>/dev/null \
            | grep -Fx "$1_$2" || true
    else
        docker volume ls -q --filter "label=com.docker.compose.project=$1" \
                            --filter "label=com.docker.compose.volume=$2"
    fi
}
