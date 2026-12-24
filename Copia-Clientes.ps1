<#
=====================================================================
 Copia-Clientes.ps1  -  Copia un fichero a todos los clientes (o a varios)
=====================================================================
 Se ejecuta en el BASTION, con sesion de Azure iniciada. Dos pasos:

 1. TEST (lo lanza el operador, sin pedir permiso a nadie)
      .\Copia-Clientes.ps1 -Fichero C:\Envios\parche.exe -Destino C:\Advisorsy -Todos
      .\Copia-Clientes.ps1 -Fichero C:\Envios\parche.exe -Destino C:\Advisorsy -Clientes C33441,C33345
    Entra en cada servidor, deja un fichero de prueba en el destino y lo
    comprueba. NO copia el fichero real. Al acabar da un CODIGO.

 2. COPIA REAL (solo con la aprobacion de un aprobador)
      .\Copia-Clientes.ps1 -Ejecutar
    - Solo va a los servidores que han pasado el test.
    - Espera a que un APROBADOR escriba el codigo en Azure (cuenta
      Microsoft + MFA): etiqueta "aprobado" del grupo de recursos
      rg-terminus-aprobaciones. Los operadores solo pueden leerla.
    - El codigo depende del fichero, el destino, los servidores y el test:
      si cambia cualquiera de ellos, la aprobacion no sirve.
    - CUATRO OJOS: se mira en el Activity Log de Azure quien escribio la
      etiqueta. Solo vale si es miembro del grupo Aprobadores-Copias y NO es
      la misma cuenta que pide la copia. Si no, no se copia.
    - Cada aprobacion vale para UNA copia (el test se consume al empezar).
    - Pide escribir COPIAR antes de empezar.
    - Si el fichero ya existe en un servidor, se guarda como .bak-<fecha>.
    - Queda registrado quien pidio y quien aprobo: columna Aprobador de los
      informes (copias\*.csv) y copias\aprobaciones.log.

 Preparacion (una vez, un administrador): admin\Preparar-Aprobaciones.ps1
   (repositorio de administracion) y, en el Bastion, crear el fichero vacio
   C:\Terminus\bastion.txt
=====================================================================
#>

[CmdletBinding(DefaultParameterSetName = "Test")]
param(
    [Parameter(ParameterSetName = "Test", Mandatory)][string]$Fichero,
    [Parameter(ParameterSetName = "Test", Mandatory)][string]$Destino,
    [Parameter(ParameterSetName = "Test")][switch]$Todos,
    [Parameter(ParameterSetName = "Test")][string[]]$Clientes,
    [Parameter(ParameterSetName = "Ejecutar", Mandatory)][switch]$Ejecutar,
    [string]$MarcaBastion      = "C:\Terminus\bastion.txt",
    [int]   $EsperaMin         = 30,
    [int]   $EsperaLogMin      = 8       # el Activity Log puede tardar unos minutos en reflejar la aprobacion
)

$ErrorActionPreference = "Continue"
. (Join-Path $PSScriptRoot "Comun.ps1")
# Fijos a proposito (no son parametros): quien aprueba no lo elige quien pide.
$GrupoAprobaciones = "rg-terminus-aprobaciones"
$GrupoAprobadores  = "Aprobadores-Copias"
$DirCopias = Join-Path $PSScriptRoot "copias"
$Estado    = Join-Path $DirCopias "ultimo-test.json"

# ------------------------------------------------------------------
# BLOQUE 1 - Funciones
# ------------------------------------------------------------------
# OJO con "@(az ... | ConvertFrom-Json)": en PowerShell 5.1 ConvertFrom-Json
# devuelve la lista entera como UN objeto. Con parentesis alrededor de la
# llamada, "@((az ... | ConvertFrom-Json))", se recorre elemento a elemento.
Function Parar { param([string]$t) Write-Host "ERROR: $t" -ForegroundColor Red; exit 1 }

# Codigo de aprobacion: huella de todo lo que Alvaro aprueba.
Function Get-Codigo {
    param([string]$Sha, [string]$Nombre, [string]$Dest, [string[]]$Equipos, [string]$Marca)
    $texto = (@($Sha, $Nombre, $Dest.ToLower(), (($Equipos | Sort-Object) -join ","), $Marca) -join "|")
    $h = [Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($texto))
    $hex = -join ($h[0..3] | ForEach-Object { $_.ToString("X2") })
    return "$($hex.Substring(0,4))-$($hex.Substring(4,4))"
}

# Comillas simples para meter un valor dentro de un comando PowerShell remoto.
Function Q { param([string]$v) "'" + ($v -replace "'", "''") + "'" }

# Envia UN fichero a UN servidor y comprueba su SHA256 alli.
# Sube primero a la carpeta del usuario y luego lo mueve al destino.
# Devuelve "" si ha ido bien o el motivo del fallo.
Function Enviar {
    param($Equipo, [string]$Origen, [string]$Nombre, [string]$Dest, [string]$Sha)
    $usuario = if ($Equipo.Usuario) { $Equipo.Usuario } else { $Op.UsuarioDefecto }
    if (-not (Test-NombreSeguro $Equipo.Nombre)) { return "nombre de equipo no valido" }
    if (-not $usuario -or -not (Test-UsuarioSeguro $usuario)) { return "sin usuario de tunel valido" }

    # Carpeta temporal propia: az deja aqui credenciales del relay. Se borra siempre.
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("terminus_copia_" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    try {
        $cfg = Join-Path $tmp "ssh_config"
        $r = az ssh config --subscription $Op.SubscriptionId --resource-group $Op.ResourceGroup --name $Equipo.Nombre `
             --resource-type "Microsoft.HybridCompute/machines" --local-user $usuario --private-key-file $Op.Clave `
             --file $cfg --overwrite --yes --only-show-errors 2>&1 | Out-String
        $linea = if (Test-Path $cfg) { Get-Content $cfg | Where-Object { $_ -match '^\s*Host\s+\S' } | Select-Object -First 1 }
        if (-not $linea) { return "az ssh config: $($r.Trim())" }
        $hostSsh = ($linea.Trim() -split '\s+')[1]
        $opc = @("-F", $cfg, "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=accept-new", "-o", "ConnectTimeout=30")

        $subida = "terminus_subida_" + [guid]::NewGuid().ToString("N")
        $r = scp @opc $Origen "${hostSsh}:$subida" 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { return "scp: $($r.Trim())" }

        $remoto = @"
`$ProgressPreference = 'SilentlyContinue'
try {
  `$ErrorActionPreference = 'Stop'
  `$o = Join-Path `$env:USERPROFILE $(Q $subida)
  if ((Get-FileHash `$o -Algorithm SHA256).Hash -ne $(Q $Sha)) { Remove-Item `$o -Force; 'TERMINUS_ERROR huella distinta tras subir'; exit }
  New-Item -ItemType Directory -Path $(Q $Dest) -Force | Out-Null
  `$d = Join-Path $(Q $Dest) $(Q $Nombre)
  if (Test-Path `$d) { Move-Item `$d (`$d + '.bak-' + (Get-Date -Format yyyyMMddHHmmss)) -Force }
  Move-Item `$o `$d
  if ((Get-FileHash `$d -Algorithm SHA256).Hash -eq $(Q $Sha)) { 'TERMINUS_OK' } else { 'TERMINUS_ERROR huella distinta en destino' }
} catch { 'TERMINUS_ERROR ' + `$_.Exception.Message }
"@
        $b64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($remoto))
        $r = ssh @opc $hostSsh "powershell -NoProfile -NonInteractive -EncodedCommand $b64" 2>&1 | Out-String
        if ($r -match 'TERMINUS_OK') { return "" }
        if ($r -match 'TERMINUS_ERROR (.+)') { return $Matches[1].Trim() }
        return "ssh: $($r.Trim())"
    } finally {
        Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Recorre los servidores, muestra el resultado de cada uno y guarda un CSV.
Function Recorrer {
    param($Equipos, [string]$Origen, [string]$Nombre, [string]$Dest, [string]$Sha, [string]$Tipo)
    $i = 0
    $res = foreach ($e in $Equipos) {
        $i++
        Write-Host ("[{0,3}/{1}] {2,-45} " -f $i, @($Equipos).Count, $e.Nombre) -NoNewline
        $t0 = Get-Date
        $err = Enviar $e $Origen $Nombre $Dest $Sha
        if ($err) { Write-Host "FALLO  $err" -ForegroundColor Red }
        else      { Write-Host ("OK  {0} s" -f [int]((Get-Date) - $t0).TotalSeconds) -ForegroundColor Green }
        [pscustomobject]@{ Fecha = (Get-Date -Format s); Operador = $script:Cuenta; Tipo = $Tipo; Equipo = $e.Nombre
                           Usuario = $e.Usuario; Fichero = $Nombre; Destino = $Dest; OK = (-not $err); Error = $err
                           Aprobador = $script:Aprobador }
    }
    $csv = Join-Path $DirCopias ("{0}_{1}.csv" -f $Tipo, (Get-Date -Format yyyyMMdd_HHmmss))
    $res | Export-Csv $csv -NoTypeInformation -Encoding UTF8
    Write-Host "`nInforme: $csv" -ForegroundColor DarkGray
    return $res
}

# Quien ha escrito la etiqueta: ultimo cambio correcto en el grupo de aprobaciones desde el test.
# Devuelve @{ Cuenta; Fecha } o $null si el Activity Log aun no lo muestra.
Function Get-EscrituraEtiqueta {
    param([datetime]$DesdeUtc)
    $ev = @((az monitor activity-log list --subscription $Op.SubscriptionId --resource-group $GrupoAprobaciones `
            --start-time $DesdeUtc.ToString("yyyy-MM-ddTHH:mm:ssZ") --status Succeeded `
            --query "[].{c:caller, t:eventTimestamp, o:operationName.value}" -o json 2>$null | ConvertFrom-Json))
    $ev = @($ev | Where-Object { $_.c -and $_.o -match 'tags|resourceGroups/write' } | Sort-Object { [datetime]$_.t } -Descending)
    if ($ev.Count -eq 0) { return $null }
    return [pscustomobject]@{ Cuenta = [string]$ev[0].c; Fecha = [datetime]$ev[0].t }
}

# Identificador (objectId) de una cuenta; vacio si no es un usuario.
Function Get-IdUsuario {
    param([string]$Cuenta)
    return (az ad user show --id $Cuenta --query id -o tsv 2>$null | Out-String).Trim()
}

# Es miembro del grupo de aprobadores?
Function Test-EsAprobador {
    param([string]$Id)
    if (-not $Id) { return $false }
    $r = (az ad group member check --group $GrupoAprobadores --member-id $Id --query value -o tsv 2>$null | Out-String).Trim()
    return ($r -eq "true")
}

# ------------------------------------------------------------------
# BLOQUE 2 - Comprobaciones: Bastion, sesion, clave
# ------------------------------------------------------------------
if (-not (Test-Path $MarcaBastion)) { Parar "Este script solo se ejecuta en el Bastion." }
if (-not (Test-Path $Op.Clave))     { Parar "No encuentro la clave de operador. Preparar este usuario con la linea 'Anadir operador'." }
$script:Aprobador = ""     # se rellena en la copia real; vacio en los tests
$script:IdPide    = ""     # objectId de quien pide (para la comparacion de cuatro ojos)
$script:Cuenta = (az account show --subscription $Op.SubscriptionId --query user.name -o tsv 2>$null | Out-String).Trim()
if (-not $script:Cuenta) { Parar "Sin sesion de Azure: az login --tenant $($Op.Tenant)" }
New-Item -ItemType Directory -Path $DirCopias -Force | Out-Null

# ------------------------------------------------------------------
# BLOQUE 3 - TEST
# ------------------------------------------------------------------
if ($PSCmdlet.ParameterSetName -eq "Test") {
    if (-not (Test-Path $Fichero -PathType Leaf)) { Parar "No existe el fichero $Fichero" }
    if ($Destino -notmatch '^[A-Za-z]:\\[^:*?"<>|'']*$') { Parar "Destino no valido. Ejemplo: C:\Advisorsy" }
    if ([bool]$Todos -eq [bool]$Clientes) { Parar "Indica -Todos o -Clientes C33441,C33345 (una de las dos)." }

    $lista = @((az resource list --subscription $Op.SubscriptionId --resource-group $Op.ResourceGroup `
               --resource-type "Microsoft.HybridCompute/machines" `
               --query "[].{Nombre:name, Codigo:tags.Codigo, Cliente:tags.Cliente, Usuario:tags.UsuarioTunel}" -o json | ConvertFrom-Json))
    if ($Clientes) {
        foreach ($c in $Clientes) {
            if (-not ($lista | Where-Object { $_.Nombre -eq $c -or $_.Codigo -eq $c })) { Parar "No encuentro ningun servidor con codigo o nombre '$c'." }
        }
        $lista = @($lista | Where-Object { $Clientes -contains $_.Nombre -or $Clientes -contains $_.Codigo })
    }
    if (-not $lista) { Parar "No hay servidores." }

    Remove-Item $Estado -Force -ErrorAction SilentlyContinue      # un test nuevo anula el anterior
    $f   = Get-Item $Fichero
    $sha = (Get-FileHash $f.FullName -Algorithm SHA256).Hash
    Write-Host "`nTEST: $($lista.Count) servidor(es), destino $Destino. No se copia $($f.Name), solo un fichero de prueba.`n" -ForegroundColor Cyan

    $prueba = Join-Path ([IO.Path]::GetTempPath()) "terminus_prueba.txt"
    "Prueba de copia de Terminus. $(Get-Date -Format s) $($script:Cuenta). Se puede borrar." | Set-Content $prueba -Encoding ASCII
    $res  = @(Recorrer $lista $prueba "terminus_prueba.txt" $Destino (Get-FileHash $prueba -Algorithm SHA256).Hash "test")
    $bien = @($res | Where-Object OK | ForEach-Object Equipo)
    $mal  = @($res | Where-Object { -not $_.OK })
    Write-Host "`nResultado: $($bien.Count) OK, $($mal.Count) con fallo." -ForegroundColor $(if ($mal) { "Yellow" } else { "Green" })
    if (-not $bien) { Parar "Ningun servidor ha pasado el test." }

    $marca  = [guid]::NewGuid().ToString("N")
    $codigo = Get-Codigo $sha $f.Name $Destino $bien $marca
    @{ Fichero = $f.FullName; Destino = $Destino; Equipos = $bien; Marca = $marca; Fecha = (Get-Date -Format s) } |
        ConvertTo-Json | Set-Content $Estado -Encoding UTF8

    Write-Host "`n----- Envia esto a un aprobador (Alvaro) -----" -ForegroundColor Cyan
    Write-Host "Terminus: peticion de copia a clientes"
    Write-Host "  Pide      : $($script:Cuenta)"
    Write-Host "  Fichero   : $($f.Name)  ($([Math]::Round($f.Length / 1MB, 2)) MB)"
    Write-Host "  SHA256    : $sha"
    Write-Host "  Destino   : $Destino"
    Write-Host "  Servidores: $($bien.Count) (test correcto)"
    Write-Host "  Para aprobar: portal.azure.com > Grupos de recursos > $GrupoAprobaciones > Etiquetas"
    Write-Host "                nombre  aprobado   valor  $codigo"
    Write-Host "                (con una cuenta del grupo $GrupoAprobadores que NO sea la de quien pide)"
    Write-Host "-------------------------------" -ForegroundColor Cyan
    Write-Host "`nCuando quieras hacer la copia real:  .\Copia-Clientes.ps1 -Ejecutar  (el test vale 24 h)"
    exit 0
}

# ------------------------------------------------------------------
# BLOQUE 4 - COPIA REAL
# ------------------------------------------------------------------
if (-not (Test-Path $Estado)) { Parar "No hay ningun test pendiente. Lanza primero el test." }
$t = Get-Content $Estado -Raw | ConvertFrom-Json
if (((Get-Date) - [datetime]$t.Fecha).TotalHours -gt 24) { Parar "El test tiene mas de 24 h. Repitelo." }
if (-not (Test-Path $t.Fichero -PathType Leaf)) { Parar "Ya no existe $($t.Fichero)" }
$f      = Get-Item $t.Fichero
$sha    = (Get-FileHash $f.FullName -Algorithm SHA256).Hash
$codigo = Get-Codigo $sha $f.Name $t.Destino @($t.Equipos) $t.Marca

Write-Host "Copia de $($f.Name) a $(@($t.Equipos).Count) servidor(es), destino $($t.Destino)"
Write-Host "Esperando la aprobacion. Codigo: $codigo  (Ctrl+C para salir; se puede volver luego)" -ForegroundColor Yellow
$script:IdPide = (az ad signed-in-user show --query id -o tsv 2>$null | Out-String).Trim()
$limite    = (Get-Date).AddMinutes($EsperaMin)
$desdeUtc  = ([datetime]$t.Fecha).ToUniversalTime().AddMinutes(-1)
$limiteLog = $null
$aviso     = ""
while ($true) {
    $valor = (az group show --subscription $Op.SubscriptionId --name $GrupoAprobaciones --query "tags.aprobado" -o tsv 2>$null | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { Parar "No puedo leer $GrupoAprobaciones. Revisar la preparacion (cabecera del script)." }
    if ($valor -eq $codigo) {
        # El codigo es correcto: ahora, QUIEN lo ha escrito (cuatro ojos).
        if (-not $limiteLog) { $limiteLog = (Get-Date).AddMinutes($EsperaLogMin) }
        $w = Get-EscrituraEtiqueta $desdeUtc
        if (-not $w) { $motivo = "el registro de Azure aun no muestra quien ha aprobado (puede tardar unos minutos)" }
        elseif (($w.Cuenta -ieq $script:Cuenta) -or ($script:IdPide -and $script:IdPide -eq (Get-IdUsuario $w.Cuenta))) { $motivo = "la aprobacion la ha escrito la misma cuenta que pide la copia ($($w.Cuenta)); hace falta otra persona" }
        elseif (-not (Test-EsAprobador (Get-IdUsuario $w.Cuenta))) { $motivo = "$($w.Cuenta) no es miembro de $GrupoAprobadores" }
        else { $script:Aprobador = $w.Cuenta; break }
        if ($motivo -ne $aviso) { Write-Host "  Aprobacion pendiente de validar: $motivo" -ForegroundColor Yellow; $aviso = $motivo }
        if ((Get-Date) -gt $limiteLog) { Parar "Aprobacion no valida: $motivo." }
    }
    if ((Get-Date) -gt $limite) { Parar "Sin aprobacion tras $EsperaMin min. Vuelve a lanzar -Ejecutar cuando un aprobador haya aprobado." }
    Start-Sleep -Seconds 10
}
Write-Host "Aprobado por $($script:Aprobador)." -ForegroundColor Green
if ((Read-Host "Escribe COPIAR para enviar $($f.Name) a $(@($t.Equipos).Count) servidor(es)") -cne "COPIAR") { Write-Host "Cancelado. No se ha copiado nada."; exit 0 }

$lista = @((az resource list --subscription $Op.SubscriptionId --resource-group $Op.ResourceGroup `
           --resource-type "Microsoft.HybridCompute/machines" `
           --query "[].{Nombre:name, Usuario:tags.UsuarioTunel}" -o json | ConvertFrom-Json) |
           Where-Object { @($t.Equipos) -contains $_.Nombre })
if ($lista.Count -ne @($t.Equipos).Count) { Parar "Algun servidor del test ya no esta en Azure. Repite el test." }

# La aprobacion sirve para un solo uso: el test se consume antes de empezar.
Remove-Item $Estado -Force -ErrorAction Stop
("{0} | pide {1} | aprueba {2} | codigo {3} | {4} | sha256 {5} | destino {6} | {7} servidor(es)" -f
    (Get-Date -Format s), $script:Cuenta, $script:Aprobador, $codigo, $f.Name, $sha, $t.Destino, @($t.Equipos).Count) |
    Add-Content -Path (Join-Path $DirCopias "aprobaciones.log") -Encoding UTF8
$res = @(Recorrer $lista $f.FullName $f.Name $t.Destino $sha "copia")
$mal = @($res | Where-Object { -not $_.OK })
Write-Host "`nTerminado: $($res.Count - $mal.Count) OK, $($mal.Count) con fallo." -ForegroundColor $(if ($mal) { "Yellow" } else { "Green" })
if ($mal) { $mal | Format-Table Equipo, Error -Wrap }
