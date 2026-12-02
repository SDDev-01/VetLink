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
# La URL del túnel rápido cambia cada vez que el túnel arranca (por ejemplo, después de
# reiniciar Windows). Con Docker usa el servicio "tunel" de compose.yaml; con Podman lo corre
# como contenedor aparte en la misma red (podman-compose crea dependencias duras y recrear
# Spring obligaría a recrear el túnel, que cambiaría de URL). Con -InstalarInicio el script corre solo al iniciar sesión:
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
# Los cmdlets se detienen ante cualquier error, pero los programas nativos (docker, podman) no:
# en Windows PowerShell 5.1, con $ErrorActionPreference='Stop', cualquier línea que escriban en
# stderr (docker compose escribe ahí su progreso, "Pulling"; cloudflared escribe ahí todo su log)
# se vuelve un error que detiene el script. Sus fallos se revisan con $LASTEXITCODE o su salida.
$ErrorActionPreference = 'Continue'
$PSDefaultParameterValues['*:ErrorAction'] = 'Stop'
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
    $a = @('ps')
    if ($Todos) { $a += '-a' }
    $a += @('-q', '--filter', "label=com.docker.compose.project=$proyecto", '--filter', "label=com.docker.compose.service=$servicio")
    $r = & $motor @a 2>$null
    return ($r | Select-Object -First 1)
}

# ---------- Túnel: servicio de Compose (Docker) o contenedor aparte (Podman) ----------
$tunelLibre = "${proyecto}_tunel_libre"
$imagenTunel = $null
$enTunel = $false
foreach ($l in [System.IO.File]::ReadAllLines((Join-Path $raiz 'compose.yaml'))) {
    if ($l -match '^  tunel:') { $enTunel = $true; continue }
    if ($enTunel -and $l -match '^\s+image:\s*(\S+)') { $imagenTunel = $Matches[1]; break }
}
if (-not $imagenTunel) { throw "No encontré la imagen del servicio tunel en compose.yaml." }

function TunelId([switch]$Todos) {
    if ($motor -eq 'podman') {
        $a = @('ps'); if ($Todos) { $a += '-a' }
        $r = & $motor @a '-q' '--filter' "name=^$tunelLibre`$" 2>$null
        return ($r | Select-Object -First 1)
    }
    return (Contenedor 'tunel' -Todos:$Todos)
}
function UrlsEnLogs {
    $id = TunelId -Todos
    if (-not $id) { return @() }
    # cloudflared escribe en stderr; "$_" toma la línea tal cual (Out-String la formatearía como
    # error y la cortaría al ancho de la consola, partiendo la URL).
    $texto = (& $motor logs $id 2>&1 | ForEach-Object { "$_" }) -join "`n"
    return @([regex]::Matches($texto, 'https://[a-z0-9-]+\.trycloudflare\.com') | ForEach-Object { $_.Value })
}
function QuitarTunelCompose {
    $id = Contenedor 'tunel' -Todos
    if ($id) { & $motor rm -f $id *> $null }
}
function LevantarTunel {
    if ($motor -eq 'podman') {
        QuitarTunelCompose
        & $motor rm -f $tunelLibre *> $null
        if (-not (Contenedor 'nginx')) {
            Info "VetLink está apagado: levantando Nginx y lo que necesita..."
            & $motor compose up -d nginx *> $null
        }
        $nginx = Contenedor 'nginx'
        if (-not $nginx) { throw "Nginx no arrancó. Revisa: $motor compose ps" }
        $red = ((& $motor inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' $nginx) -split ' ')[0]
        & $motor run -d --name $tunelLibre --network $red --restart unless-stopped $imagenTunel tunnel --no-autoupdate --url http://nginx:80 *> $null
    } else {
        & $motor compose --profile tunel up -d tunel *> $null
    }
}
function ReiniciarTunel {
    if ($motor -eq 'podman') { LevantarTunel } else { & $motor compose --profile tunel restart tunel *> $null }
}
function ApagarTunel {
    if ($motor -eq 'podman') { & $motor rm -f $tunelLibre *> $null; QuitarTunelCompose }
    else { & $motor compose --profile tunel stop tunel *> $null }
}
# Valor de una variable dentro del contenedor (no son secretos: URL e interruptor).
function EnvDe([string]$servicio, [string]$variable) {
    $id = Contenedor $servicio
    if (-not $id) { return $null }
    $lineas = & $motor inspect -f '{{range .Config.Env}}{{println .}}{{end}}' $id
    $l = $lineas | Where-Object { $_.StartsWith("$variable=") } | Select-Object -First 1
    if ($l) { return $l.Substring($variable.Length + 1) } else { return $null }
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

function RecrearServicios([string]$esperado) {
    if ($SinReiniciar) { return }
    if (-not (Contenedor 'spring')) {
        Info "VetLink no está corriendo: tomará la dirección al levantarlo ($motor compose up -d)."
        return
    }
    Info "Recreando Spring y FastAPI para que tomen la nueva dirección..."
    & $motor compose up -d --force-recreate --no-deps fastapi spring *> $null
    # Con Podman, recrearlos también recrea Nginx (depende de ellos); se asegura que quede arriba.
    if (-not (Contenedor 'nginx')) { & $motor compose up -d --no-deps nginx *> $null }
    if ((EnvDe 'spring' 'USAR_PUBLIC_BASE_URL') -eq $esperado -and (EnvDe 'fastapi' 'USAR_PUBLIC_BASE_URL') -eq $esperado) {
        Info "Spring y FastAPI ya usan la nueva configuración (Spring tarda ~30 s en arrancar)."
    } else {
        Write-Warning "[tunel] Spring o FastAPI no se recrearon con la nueva configuración. Hazlo a mano:"
        Write-Warning "[tunel]   $motor compose up -d --force-recreate --no-deps fastapi spring"
    }
}

Push-Location $raiz
try {
    if ($Apagar) {
        ApagarTunel
        PonerVariable 'USAR_PUBLIC_BASE_URL' 'false'
        Info "Túnel detenido. USAR_PUBLIC_BASE_URL=false: los QR nuevos usarán la IP (misma Wi-Fi)."
        RecrearServicios 'false'
        exit 0
    }

    $url = $null
    if (-not $Nuevo -and (TunelId)) {
        $url = UrlsEnLogs | Select-Object -Last 1
        if ($url) { Info "El túnel ya estaba corriendo; se reutiliza su URL." }
    }
    if (-not $url) {
        $previas = (UrlsEnLogs).Count
        if ($Nuevo -and (TunelId)) {
            Info "Reiniciando el túnel para obtener una URL nueva..."
            ReiniciarTunel
        } else {
            Info "Levantando el túnel..."
            LevantarTunel
        }
        # Con Podman el contenedor se crea de nuevo: sus logs empiezan vacíos.
        if ($motor -eq 'podman') { $previas = 0 }
        Info "Esperando la URL pública de Cloudflare (hasta 90 s)..."
        for ($k = 0; $k -lt 45 -and -not $url; $k++) {
            $lista = UrlsEnLogs
            if ($lista.Count -gt $previas) { $url = $lista[$lista.Count - 1] } else { Start-Sleep -Seconds 2 }
        }
    }
    if (-not $url) { throw "El túnel no mostró su URL. Revisa los logs del contenedor del túnel ($motor logs ...)." }

    PonerVariable 'PUBLIC_BASE_URL' $url
    PonerVariable 'USAR_PUBLIC_BASE_URL' 'true'
    Info "PUBLIC_BASE_URL=$url"
    Info "USAR_PUBLIC_BASE_URL=true: los QR nuevos usarán el túnel."
    RecrearServicios 'true'

    # Comprobación: el nombre nuevo tarda en existir en el DNS y Spring en arrancar. Se espera un poco
    # antes de la primera consulta: si se pregunta demasiado pronto, el sistema guarda el "no existe" un rato.
    Info "Comprobando que la URL responda (puede tardar hasta 2 min)..."
    Start-Sleep -Seconds 15
    $ok = $false
    for ($k = 0; $k -lt 30 -and -not $ok; $k++) {
        try {
            $r = Invoke-WebRequest -Uri "$url/login" -UseBasicParsing -TimeoutSec 10 -MaximumRedirection 0 -ErrorAction Stop
            Info "El túnel responde ($url/login -> $($r.StatusCode))."; $ok = $true
        } catch {
            $codigo = $null
            if ($_.Exception.Response) { $codigo = [int]$_.Exception.Response.StatusCode }
            if ($codigo -eq 302) { Info "El túnel responde ($url/login -> 302)."; $ok = $true } else { Start-Sleep -Seconds 3 }
        }
    }
    if (-not $ok) { Write-Warning "[tunel] La URL todavía no responde. Prueba en un minuto: $url/login" }
    Info "Genera un QR nuevo en 'Compartir historial'. Los QR anteriores conservan su dirección."
    Info "Ojo: la URL pública abre todo VetLink (también el login). Apágalo al terminar con -Apagar."
} finally { Pop-Location }
