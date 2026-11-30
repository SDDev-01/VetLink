#!/usr/bin/env bash
# =====================================================================
# scripts/actualizar-tunel.sh — levanta el túnel público de Cloudflare, copia su URL
# https://....trycloudflare.com en PUBLIC_BASE_URL, pone USAR_PUBLIC_BASE_URL=true y recrea
# Spring y FastAPI para que los QR del pasaporte abran desde datos móviles u otras redes.
#
#   bash scripts/actualizar-tunel.sh                 levanta el túnel (o reutiliza el que está corriendo)
#   bash scripts/actualizar-tunel.sh --nuevo         reinicia el túnel para obtener una URL nueva
#   bash scripts/actualizar-tunel.sh --apagar        detiene el túnel y vuelve a la IP (USAR_PUBLIC_BASE_URL=false)
#   bash scripts/actualizar-tunel.sh --sin-reiniciar solo cambia el .env (no recrea Spring ni FastAPI)
#
# La URL del túnel rápido cambia cada vez que el túnel arranca (por ejemplo, después de
# reiniciar el equipo): vuelve a ejecutar este script y genera un QR nuevo.
# Con Docker usa el servicio "tunel" de compose.yaml (perfil "tunel"). Con Podman lo corre
# como contenedor aparte en la misma red: podman-compose crea dependencias duras y recrear
# Spring obligaría a recrear el túnel, que cambiaría de URL.
# Funciona en Git Bash (Windows), Linux y macOS. Solo toca las líneas PUBLIC_BASE_URL= y
# USAR_PUBLIC_BASE_URL= del .env; no muestra ni cambia las contraseñas.
# =====================================================================
set -Eeuo pipefail

RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${RAIZ}"

info()  { printf '[tunel] %s\n' "$*"; }
aviso() { printf '[tunel] AVISO: %s\n' "$*" >&2; }
error() { printf '[tunel] ERROR: %s\n' "$*" >&2; exit 1; }

MODO="levantar"; REINICIAR=1
for arg in "$@"; do
    case "${arg}" in
        --nuevo) MODO="nuevo" ;;
        --apagar) MODO="apagar" ;;
        --sin-reiniciar) REINICIAR=0 ;;
        -h|--help) sed -n '2,19p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *) error "Opción desconocida: ${arg} (usa --help)" ;;
    esac
done

[[ -f .env ]] || error "No existe .env. Créalo primero (README, sección 3)."

# Motor de contenedores: Docker si responde; si no, Podman. Se puede forzar con VETLINK_MOTOR=podman.
MOTOR="${VETLINK_MOTOR:-}"
if [[ -z "${MOTOR}" ]]; then
    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then MOTOR=docker
    elif command -v podman >/dev/null 2>&1; then MOTOR=podman
    else error "No se encontró Docker ni Podman (¿Docker Desktop está abierto?)."
    fi
fi
dc() { "${MOTOR}" compose "$@"; }

# Contenedores del proyecto por sus etiquetas (mismas en Docker Compose y podman-compose).
PROYECTO="${COMPOSE_PROJECT_NAME:-$(basename "${RAIZ}" | tr '[:upper:]' '[:lower:]')}"
de_servicio() {   # de_servicio <servicio> [-a]
    "${MOTOR}" ps ${2:-} -q --filter "label=com.docker.compose.project=${PROYECTO}" \
        --filter "label=com.docker.compose.service=$1" 2>/dev/null | head -n1
}

# ---------- Túnel: servicio de Compose (Docker) o contenedor aparte (Podman) ----------
TUNEL_LIBRE="${PROYECTO}_tunel_libre"
IMAGEN_TUNEL="$(awk '/^  tunel:/{t=1} t&&/image:/{print $2; exit}' compose.yaml)"
[[ -n "${IMAGEN_TUNEL}" ]] || error "No encontré la imagen del servicio tunel en compose.yaml."

tunel_corriendo() {
    if [[ "${MOTOR}" == podman ]]; then
        "${MOTOR}" ps -q --filter "name=^${TUNEL_LIBRE}\$" 2>/dev/null | head -n1
    else
        de_servicio tunel
    fi
}
tunel_existente() {
    if [[ "${MOTOR}" == podman ]]; then
        "${MOTOR}" ps -a -q --filter "name=^${TUNEL_LIBRE}\$" 2>/dev/null | head -n1
    else
        de_servicio tunel -a
    fi
}
urls_en_logs() {
    local id; id="$(tunel_existente)"
    [[ -n "${id}" ]] || return 0
    "${MOTOR}" logs "${id}" 2>&1 | grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' || true
}
detener_tunel_compose() {   # el del perfil de Compose, si quedó de otra ejecución
    local id; id="$(de_servicio tunel -a)"
    [[ -n "${id}" ]] && "${MOTOR}" rm -f "${id}" >/dev/null 2>&1 || true
}
levantar_tunel() {
    if [[ "${MOTOR}" == podman ]]; then
        detener_tunel_compose
        "${MOTOR}" rm -f "${TUNEL_LIBRE}" >/dev/null 2>&1 || true
        if [[ -z "$(de_servicio nginx)" ]]; then
            info "VetLink está apagado: levantando Nginx y lo que necesita..."
            dc up -d nginx >/dev/null
        fi
        local nginx red
        nginx="$(de_servicio nginx)"
        [[ -n "${nginx}" ]] || error "Nginx no arrancó. Revisa: ${MOTOR} compose ps"
        red="$("${MOTOR}" inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "${nginx}" | awk '{print $1}')"
        "${MOTOR}" run -d --name "${TUNEL_LIBRE}" --network "${red}" --restart unless-stopped \
            "${IMAGEN_TUNEL}" tunnel --no-autoupdate --url http://nginx:80 >/dev/null
    else
        dc --profile tunel up -d tunel >/dev/null
    fi
}
reiniciar_tunel() {
    if [[ "${MOTOR}" == podman ]]; then levantar_tunel; else dc --profile tunel restart tunel >/dev/null; fi
}
apagar_tunel() {
    if [[ "${MOTOR}" == podman ]]; then
        "${MOTOR}" rm -f "${TUNEL_LIBRE}" >/dev/null 2>&1 || true
        detener_tunel_compose
    else
        dc --profile tunel stop tunel >/dev/null 2>&1 || true
    fi
}

# Escribe CLAVE=valor en .env: reemplaza la línea si existe (respeta CRLF) o la agrega al final.
poner_variable() {
    local clave="$1" valor="$2" tmp
    tmp="$(mktemp)"
    awk -v k="${clave}" -v v="${valor}" '
        { cr = sub(/\r$/, "") ? "\r" : "" }
        index($0, k "=") == 1 { if (!hecho) print k "=" v cr; hecho = 1; next }
        { print $0 cr; ultimo_cr = cr }
        END { if (!hecho) print k "=" v ultimo_cr }
    ' .env > "${tmp}"
    cat "${tmp}" > .env      # cat > conserva los permisos del archivo original
    rm -f "${tmp}"
}

# Valor de una variable de entorno dentro del contenedor (no son secretos: URL e interruptor).
env_de() {   # env_de <servicio> <VARIABLE>
    local id; id="$(de_servicio "$1")"
    [[ -n "${id}" ]] || return 0
    "${MOTOR}" inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "${id}" | sed -n "s/^$2=//p" | head -n1
}

recrear_servicios() {
    local esperado="$1"
    (( REINICIAR )) || return 0
    if [[ -z "$(de_servicio spring)" ]]; then
        info "VetLink no está corriendo: tomará la dirección al levantarlo (${MOTOR} compose up -d)."
        return 0
    fi
    info "Recreando Spring y FastAPI para que tomen la nueva dirección..."
    dc up -d --force-recreate --no-deps fastapi spring >/dev/null 2>&1 || true
    # Con Podman, recrearlos también recrea Nginx (depende de ellos); se asegura que quede arriba.
    [[ -n "$(de_servicio nginx)" ]] || dc up -d --no-deps nginx >/dev/null 2>&1 || true
    local s f
    s="$(env_de spring USAR_PUBLIC_BASE_URL)"; f="$(env_de fastapi USAR_PUBLIC_BASE_URL)"
    if [[ "${s}" == "${esperado}" && "${f}" == "${esperado}" ]]; then
        info "Spring y FastAPI ya usan la nueva configuración (Spring tarda ~30 s en arrancar)."
    else
        aviso "Spring o FastAPI no se recrearon con la nueva configuración. Hazlo a mano:"
        aviso "  ${MOTOR} compose up -d --force-recreate --no-deps fastapi spring"
    fi
}

if [[ "${MODO}" == "apagar" ]]; then
    apagar_tunel
    poner_variable USAR_PUBLIC_BASE_URL false
    info "Túnel detenido. USAR_PUBLIC_BASE_URL=false: los QR nuevos usarán la IP (misma Wi-Fi)."
    recrear_servicios false
    exit 0
fi

url=""
if [[ "${MODO}" == "levantar" && -n "$(tunel_corriendo)" ]]; then
    url="$(urls_en_logs | tail -n1)"
    [[ -n "${url}" ]] && info "El túnel ya estaba corriendo; se reutiliza su URL."
fi

if [[ -z "${url}" ]]; then
    if [[ "${MODO}" == "nuevo" && -n "$(tunel_corriendo)" ]]; then
        info "Reiniciando el túnel para obtener una URL nueva..."
        previas="$(urls_en_logs | wc -l | tr -d ' ')"
        reiniciar_tunel
    else
        info "Levantando el túnel..."
        previas="$(urls_en_logs | wc -l | tr -d ' ')"
        levantar_tunel
    fi
    # Con Podman el contenedor se crea de nuevo: sus logs empiezan vacíos.
    [[ "${MOTOR}" == podman ]] && previas=0
    info "Esperando la URL pública de Cloudflare (hasta 90 s)..."
    for _ in $(seq 1 45); do
        lista="$(urls_en_logs)"
        if [[ "$(printf '%s' "${lista}" | grep -c . || true)" -gt "${previas}" ]]; then
            url="$(printf '%s\n' "${lista}" | tail -n1)"
            break
        fi
        sleep 2
    done
fi

[[ -n "${url}" ]] || error "El túnel no mostró su URL. Revisa los logs: ${MOTOR} logs $( [[ ${MOTOR} == podman ]] && echo "${TUNEL_LIBRE}" || echo "<contenedor tunel>")"

poner_variable PUBLIC_BASE_URL "${url}"
poner_variable USAR_PUBLIC_BASE_URL true
info "PUBLIC_BASE_URL=${url}"
info "USAR_PUBLIC_BASE_URL=true: los QR nuevos usarán el túnel."
recrear_servicios true

# Comprobación: el nombre nuevo tarda en existir en el DNS y Spring en arrancar. Se espera un poco
# antes de la primera consulta: si se pregunta demasiado pronto, el sistema guarda el "no existe" un rato.
if command -v curl >/dev/null 2>&1; then
    info "Comprobando que la URL responda (puede tardar hasta 2 min)..."
    sleep 15
    ok=0
    for _ in $(seq 1 30); do
        codigo="$(curl -s -o /dev/null -m 10 -w '%{http_code}' "${url}/login" || true)"
        if [[ "${codigo}" =~ ^(200|302)$ ]]; then info "El túnel responde (${url}/login -> ${codigo})."; ok=1; break; fi
        sleep 3
    done
    (( ok )) || aviso "La URL todavía no responde (último código: ${codigo:-ninguno}). Prueba en un minuto: ${url}/login"
fi
info "Genera un QR nuevo en «Compartir historial». Los QR anteriores conservan su dirección."
info "Ojo: la URL pública abre todo VetLink (también el login). Apágalo al terminar: bash scripts/actualizar-tunel.sh --apagar"
