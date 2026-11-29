#!/usr/bin/env bash
# =====================================================================
# scripts/actualizar-tunel.sh — levanta el túnel público de Cloudflare (servicio "tunel",
# perfil "tunel" de compose.yaml), copia su URL https://....trycloudflare.com en
# PUBLIC_BASE_URL, pone USAR_PUBLIC_BASE_URL=true y recrea Spring y FastAPI para que los QR
# del pasaporte abran desde datos móviles u otras redes.
#
#   bash scripts/actualizar-tunel.sh                 levanta el túnel (o reutiliza el que está corriendo)
#   bash scripts/actualizar-tunel.sh --nuevo         reinicia el túnel para obtener una URL nueva
#   bash scripts/actualizar-tunel.sh --apagar        detiene el túnel y vuelve a la IP (USAR_PUBLIC_BASE_URL=false)
#   bash scripts/actualizar-tunel.sh --sin-reiniciar solo cambia el .env (no recrea Spring ni FastAPI)
#
# La URL del túnel rápido cambia cada vez que el contenedor "tunel" arranca (por ejemplo,
# después de reiniciar el equipo): vuelve a ejecutar este script y genera un QR nuevo.
# Funciona con Docker o Podman, en Git Bash (Windows), Linux y macOS. Solo toca las líneas
# PUBLIC_BASE_URL= y USAR_PUBLIC_BASE_URL= del .env; no muestra ni cambia las contraseñas.
# =====================================================================
set -Eeuo pipefail

RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${RAIZ}"

info()  { printf '[tunel] %s\n' "$*"; }
error() { printf '[tunel] ERROR: %s\n' "$*" >&2; exit 1; }

MODO="levantar"; REINICIAR=1
for arg in "$@"; do
    case "${arg}" in
        --nuevo) MODO="nuevo" ;;
        --apagar) MODO="apagar" ;;
        --sin-reiniciar) REINICIAR=0 ;;
        -h|--help) sed -n '2,17p' "${BASH_SOURCE[0]}"; exit 0 ;;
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

# Contenedor de un servicio del proyecto (mismas etiquetas en Docker Compose y podman-compose).
PROYECTO="${COMPOSE_PROJECT_NAME:-$(basename "${RAIZ}" | tr '[:upper:]' '[:lower:]')}"
contenedor() {
    "${MOTOR}" ps "$@" -q --filter "label=com.docker.compose.project=${PROYECTO}" \
        --filter "label=com.docker.compose.service=${SERVICIO}" 2>/dev/null | head -n1
}
corriendo() { SERVICIO="$1" contenedor; }
existente() { SERVICIO="$1" contenedor -a; }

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

recrear_servicios() {
    if (( REINICIAR )) && [[ -n "$(corriendo spring)" ]]; then
        info "Recreando Spring y FastAPI para que tomen la nueva dirección..."
        dc up -d --force-recreate --no-deps fastapi spring >/dev/null
        info "Spring tarda ~30 s en arrancar."
    elif (( REINICIAR )); then
        info "VetLink no está corriendo: tomará la dirección al levantarlo (${MOTOR} compose up -d)."
    fi
}

urls_en_logs() {
    local id; id="$(existente tunel)"
    [[ -n "${id}" ]] || return 0
    "${MOTOR}" logs "${id}" 2>&1 | grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' || true
}

if [[ "${MODO}" == "apagar" ]]; then
    dc --profile tunel stop tunel >/dev/null 2>&1 || true
    poner_variable USAR_PUBLIC_BASE_URL false
    info "Túnel detenido. USAR_PUBLIC_BASE_URL=false: los QR nuevos usarán la IP (misma Wi-Fi)."
    recrear_servicios
    exit 0
fi

url=""
if [[ "${MODO}" == "levantar" && -n "$(corriendo tunel)" ]]; then
    url="$(urls_en_logs | tail -n1)"
    [[ -n "${url}" ]] && info "El túnel ya estaba corriendo; se reutiliza su URL."
fi

if [[ -z "${url}" ]]; then
    previas="$(urls_en_logs | wc -l | tr -d ' ')"
    if [[ "${MODO}" == "nuevo" && -n "$(corriendo tunel)" ]]; then
        info "Reiniciando el túnel para obtener una URL nueva..."
        dc --profile tunel restart tunel >/dev/null
    else
        info "Levantando el túnel (si VetLink está apagado, también arranca Nginx y lo que necesita)..."
        dc --profile tunel up -d tunel >/dev/null
    fi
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

[[ -n "${url}" ]] || error "El túnel no mostró su URL. Revisa: ${MOTOR} compose --profile tunel logs tunel"

poner_variable PUBLIC_BASE_URL "${url}"
poner_variable USAR_PUBLIC_BASE_URL true
info "PUBLIC_BASE_URL=${url}"
info "USAR_PUBLIC_BASE_URL=true: los QR nuevos usarán el túnel."
recrear_servicios

# Comprobación opcional: el DNS del túnel tarda unos segundos en responder.
if command -v curl >/dev/null 2>&1; then
    for _ in $(seq 1 10); do
        codigo="$(curl -s -o /dev/null -m 10 -w '%{http_code}' "${url}/login" || true)"
        [[ "${codigo}" =~ ^(200|302)$ ]] && { info "El túnel responde (${url}/login -> ${codigo})."; break; }
        sleep 3
    done
fi
info "Genera un QR nuevo en «Compartir historial». Los QR anteriores conservan su dirección."
info "Ojo: la URL pública abre todo VetLink (también el login). Apágalo al terminar: bash scripts/actualizar-tunel.sh --apagar"
