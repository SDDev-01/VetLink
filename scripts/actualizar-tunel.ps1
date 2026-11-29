# =====================================================================
# scripts/actualizar-tunel.ps1 — levanta el túnel público de Cloudflare (servicio "tunel",
# perfil "tunel" de compose.yaml), copia su URL https://....trycloudflare.com en
# PUBLIC_BASE_URL, pone USAR_PUBLIC_BASE_URL=true y recrea Spring y FastAPI para que los QR
# del pasaporte abran desde datos móviles u otras redes.
#
#   powershell -ExecutionPolicy Bypass -File scripts\actualizar-tunel.ps1                 levanta o reutiliza el túnel
#   powershell -ExecutionPolicy Bypass -File scripts\actualizar-tunel.ps1 -Nuevo          URL nueva
#   powershell -ExecutionPolicy Bypass -File scripts\actualizar-tunel.ps1 -Apagar         detiene el túnel y vuelve a la IP
#   powershell -ExecutionPolicy Bypass -File scripts\actualizar-tunel.ps1 -SinReiniciar   solo cambia el .env
#   powershell -ExecutionPolicy Bypass -File scripts\actualizar-tunel.ps1 -InstalarInicio ejecutarlo solo al iniciar sesión en Windows
#   powershell -ExecutionPolicy Bypass -File scripts\actualizar-tunel.ps1 -QuitarInicio   deja de ejecutarlo al iniciar sesión
#
# La URL del túnel rápido cambia cada vez que el contenedor "tunel" arranca (por ejemplo,
# después de reiniciar Windows). Con -InstalarInicio el script corre solo al iniciar sesión:
# espera a Docker Desktop, levanta el túnel y actualiza el .env. Solo toca las líneas
# PUBLIC_BASE_URL= y USAR_PUBLIC_BASE_URL= del .env; no muestra ni cambia las contraseñas.
# =====================================================================
param(
    [switch]$Nuevo,
    [switch]$Apagar,
    [switch]$SinReiniciar,
    [switch]$InstalarInicio,
    [switch]$QuitarInicio,
    # Uso interno del inicio automático: espera hasta 5 min a que Docker Desktop responda.
    [switch]$EsperarMotor
)
$ErrorActionPreference = 'Stop'
$raiz = Split-Path -Parent $PSScriptRoot
$envPath = Join-Path $raiz '.env'
$inicioCmd = Join-Path ([Environment]::GetFolderPath('Startup')) 'VetLink-tunel.cmd'

function Info([string]$m) { Write-Host "[tunel] $m" }

# ---------- Inicio automático con Windows (carpeta Inicio del usuario; no requiere administrador) ----------
if ($QuitarInicio) {
    if (Test-Path $inicioCmd) { Remove-Item $inicioCmd; Info "Ya no se ejecutará al iniciar sesión." }
    else { Info "No estaba instalado en el inicio de Windows." }
    exit 0
}
if ($InstalarInicio) {
    $log = Join-Path $env:TEMP 'vetlink-tunel.log'
    $cmd = "@echo off`r`n" +
           "rem VetLink: levanta el túnel de Cloudflare y actualiza PUBLIC_BASE_URL al iniciar sesión.`r`n" +
           "rem Para quitarlo: powershell -ExecutionPolicy Bypass -File `"$PSCommandPath`" -QuitarInicio`r`n" +
           "start `"`" /min powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Minimized -Command `"& '$PSCommandPath' -EsperarMotor *> '$log'`"`r`n"
    [System.IO.File]::WriteAllText($inicioCmd, $cmd, (New-Object System.Text.UTF8Encoding($false)))
    Info "Instalado: al iniciar sesión se levantará el túnel y se actualizará el .env."
    Info "Requisito: en Docker Desktop activa 'Start Docker Desktop when you sign in'."
    Info "Registro de cada ejecución: $log"
    exit 0
}

if (-not (Test-Path $envPath)) { throw "No existe .env. Créalo primero (README, sección 3)." }

# ---------- Motor de contenedores: Docker si responde; si no, Podman ----------
function Responde([string]$m) {
    if (-not (Get-Command $m -ErrorAction SilentlyContinue)) { return $false }
    & $m info *> $null
    return ($LASTEXITCODE -eq 0)
}
$motor = $env:VETLINK_MOTOR
if (-not $motor) {
    $limite = if ($EsperarMotor) { (Get-Date).AddMinutes(5) } else { Get-Date }
    do {
        if (Responde 'docker') { $motor = 'docker' } elseif (Responde 'podman') { $motor = 'podman' }
        if (-not $motor -and (Get-Date) -lt $limite) { Info "Esperando a Docker Desktop..."; Start-Sleep -Seconds 10 }
    } while (-not $motor -and (Get-Date) -lt $limite)
}
if (-not $motor) { throw "No se encontró Docker ni Podman (¿Docker Desktop está abierto?)." }

$proyecto = if ($env:COMPOSE_PROJECT_NAME) { $env:COMPOSE_PROJECT_NAME } else { (Split-Path -Leaf $raiz).ToLowerInvariant() }
function Contenedor([string]$servicio, [switch]$Todos) {
    $a = @('ps', '-q', '--filter', "label=com.docker.compose.project=$proyecto", '--filter', "label=com.docker.compose.service=$servicio")
    if ($Todos) { $a = @('ps', '-a') + $a[1..($a.Count - 1)] }
    $r = & $motor @a 2>$null
    return ($r | Select-Object -First 1)
}
function UrlsEnLogs {
    $id = Contenedor 'tunel' -Todos
    if (-not $id) { return @() }
    $texto = (& $motor logs $id 2>&1 | Out-String)
    return @([regex]::Matches($texto, 'https://[a-z0-9-]+\.trycloudflare\.com') | ForEach-Object { $_.Value })
}

# Escribe CLAVE=valor en .env (reemplaza la línea o la agrega), conservando el tipo de salto de línea.
function PonerVariable([string]$clave, [string]$valor) {
    $texto = [System.IO.File]::ReadAllText($envPath)
    $salto = if ($texto -match "`r`n") { "`r`n" } else { "`n" }
    $lineas = [System.Collections.Generic.List[string]]($texto -split "\r?\n")
    if ($lineas.Count -gt 0 -and $lineas[$lineas.Count - 1] -eq '') { $lineas.RemoveAt($lineas.Count - 1) }
    $i = $lineas.FindIndex([Predicate[string]] { param($l) $l.StartsWith("$clave=") })
    if ($i -ge 0) {
        $lineas[$i] = "$clave=$valor"
        for ($j = $lineas.Count - 1; $j -gt $i; $j--) { if ($lineas[$j].StartsWith("$clave=")) { $lineas.RemoveAt($j) } }
    } else {
        $lineas.Add("$clave=$valor")
    }
    # UTF-8 sin BOM (Docker Compose no acepta el BOM al inicio del .env).
    [System.IO.File]::WriteAllText($envPath, (($lineas -join $salto) + $salto), (New-Object System.Text.UTF8Encoding($false)))
}

function RecrearServicios {
    if ($SinReiniciar) { return }
    if (Contenedor 'spring') {
        Info "Recreando Spring y FastAPI para que tomen la nueva dirección..."
        & $motor compose up -d --force-recreate --no-deps fastapi spring *> $null
        Info "Spring tarda ~30 s en arrancar."
    } else {
        Info "VetLink no está corriendo: tomará la dirección al levantarlo ($motor compose up -d)."
    }
}

Push-Location $raiz
try {
    if ($Apagar) {
        & $motor compose --profile tunel stop tunel *> $null
        PonerVariable 'USAR_PUBLIC_BASE_URL' 'false'
        Info "Túnel detenido. USAR_PUBLIC_BASE_URL=false: los QR nuevos usarán la IP (misma Wi-Fi)."
        RecrearServicios
        exit 0
    }

    $url = $null
    if (-not $Nuevo -and (Contenedor 'tunel')) {
        $url = UrlsEnLogs | Select-Object -Last 1
        if ($url) { Info "El túnel ya estaba corriendo; se reutiliza su URL." }
    }
    if (-not $url) {
        $previas = (UrlsEnLogs).Count
        if ($Nuevo -and (Contenedor 'tunel')) {
            Info "Reiniciando el túnel para obtener una URL nueva..."
            & $motor compose --profile tunel restart tunel *> $null
        } else {
            Info "Levantando el túnel (si VetLink está apagado, también arranca Nginx y lo que necesita)..."
            & $motor compose --profile tunel up -d tunel *> $null
        }
        Info "Esperando la URL pública de Cloudflare (hasta 90 s)..."
        for ($k = 0; $k -lt 45 -and -not $url; $k++) {
            $lista = UrlsEnLogs
            if ($lista.Count -gt $previas) { $url = $lista[$lista.Count - 1] } else { Start-Sleep -Seconds 2 }
        }
    }
    if (-not $url) { throw "El túnel no mostró su URL. Revisa: $motor compose --profile tunel logs tunel" }

    PonerVariable 'PUBLIC_BASE_URL' $url
    PonerVariable 'USAR_PUBLIC_BASE_URL' 'true'
    Info "PUBLIC_BASE_URL=$url"
    Info "USAR_PUBLIC_BASE_URL=true: los QR nuevos usarán el túnel."
    RecrearServicios

    # Comprobación opcional: el DNS del túnel tarda unos segundos en responder.
    for ($k = 0; $k -lt 10; $k++) {
        try {
            $r = Invoke-WebRequest -Uri "$url/login" -UseBasicParsing -TimeoutSec 10 -MaximumRedirection 0 -ErrorAction Stop
            Info "El túnel responde ($url/login -> $($r.StatusCode))."; break
        } catch {
            $codigo = $_.Exception.Response.StatusCode.value__
            if ($codigo -eq 302) { Info "El túnel responde ($url/login -> 302)."; break }
            Start-Sleep -Seconds 3
        }
    }
    Info "Genera un QR nuevo en 'Compartir historial'. Los QR anteriores conservan su dirección."
    Info "Ojo: la URL pública abre todo VetLink (también el login). Apágalo al terminar con -Apagar."
} finally { Pop-Location }
