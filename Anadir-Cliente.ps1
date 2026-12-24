<#
=====================================================================
 Anadir-Cliente.ps1  -  Da de alta (o actualiza) un cliente en el catalogo
=====================================================================
 Guarda el cliente en el Key Vault de Terminus. Todos los operadores lo
 recibiran en la carpeta TERMINUS de mRemoteNG en su proximo "Iniciar dia".

 Se pregunta lo que falta; la contrasena se pide oculta y nunca se muestra.
 El puerto local se asigna solo (el siguiente libre del catalogo).

 RECORDAR: la contrasena tambien debe quedar en Odoo (copia de respaldo).

 Uso:
   .\Anadir-Cliente.ps1
   .\Anadir-Cliente.ps1 -Maquina SRV-CLI01 -Conexion "Cliente 01 - SQL" -Usuario administrador
=====================================================================
#>

param(
    [string]$Maquina,     # nombre del equipo en Azure Arc
    [string]$Conexion,    # nombre que se vera en mRemoteNG
    [string]$Usuario,     # usuario RDP del cliente
    [string]$Dominio = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Comun.ps1')
. (Join-Path $PSScriptRoot 'MRemote-Lib.ps1')

Function Pedir { param([string]$Texto, [string]$Actual)
    if ($Actual) { return $Actual }
    return (Read-Host $Texto).Trim()
}

try {
    if (-not $Op.KeyVault) { throw 'Falta KeyVault en Operador.config.local.ps1 (pedir la linea nueva al administrador).' }
    if (-not (Test-SesionAzure)) { throw "No hay sesion de Azure. Ejecutar antes: az login --tenant $($Op.Tenant)" }

    # --- datos del cliente ---
    $Maquina  = Pedir 'Nombre del equipo en Azure (Arc)' $Maquina
    if (-not (Test-NombreSeguro $Maquina)) { throw 'Nombre de equipo no valido (solo letras, numeros, . _ -).' }
    # Comprobar que existe en Arc: un nombre mal escrito dejaria un cliente que nunca conecta.
    # (sin "2>$null": con ErrorAction Stop cortaria el script en PowerShell 5.1)
    $existe = @(az resource list --subscription $Op.SubscriptionId --resource-group $Op.ResourceGroup `
                --resource-type 'Microsoft.HybridCompute/machines' --name $Maquina --query '[].name' -o tsv --only-show-errors)
    if ($existe.Count -eq 0) { throw "El equipo '$Maquina' no existe en Azure Arc (grupo $($Op.ResourceGroup)). Revisar el nombre." }

    $Conexion = Pedir 'Nombre de la conexion (como se vera en mRemoteNG)' $Conexion
    if (-not $Conexion -or $Conexion -match '[<>"&]') { throw 'Nombre de conexion no valido.' }
    $Usuario  = Pedir 'Usuario RDP del cliente' $Usuario
    if (-not $Usuario) { throw 'Falta el usuario.' }
    $seg = Read-Host 'Contrasena RDP del cliente (no se muestra)' -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($seg)
    try { $clave = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    if (-not $clave) { throw 'Falta la contrasena.' }

    # --- puerto: el del cliente si ya existe; si no, el siguiente libre ---
    $token = Get-KvToken
    $cat   = @(Get-CatalogoKv -Vault $Op.KeyVault -Token $token)
    $previo = $cat | Where-Object { $_.maquina -eq $Maquina } | Select-Object -First 1
    if ($previo) { $puerto = [int]$previo.puerto; Write-Host "  El cliente ya existia: se actualiza (puerto $puerto)." -ForegroundColor Yellow }
    else { $puerto = Get-PuertoLibre -Catalogo $cat -Minimo $Op.PuertoMinimo -Maximo $Op.PuertoMaximo }

    $cli = [pscustomobject]@{ conexion = $Conexion; maquina = $Maquina; puerto = $puerto; usuario = $Usuario; dominio = $Dominio; clave = $clave }
    [void](Set-ClienteKv -Vault $Op.KeyVault -Token $token -Cli $cli)

    # --- altas simultaneas: si otro operador cogio el mismo puerto, el de nombre de equipo mayor se mueve ---
    for ($i = 0; $i -lt 3; $i++) {
        Start-Sleep -Seconds 2
        $cat2 = @(Get-CatalogoKv -Vault $Op.KeyVault -Token $token)
        $choque = @($cat2 | Where-Object { [int]$_.puerto -eq $cli.puerto -and $_.maquina -ne $Maquina })
        if ($choque.Count -eq 0) { break }
        $soyElMayor = $true
        foreach ($c in $choque) { if ([string]::CompareOrdinal($c.maquina, $Maquina) -gt 0) { $soyElMayor = $false } }
        if (-not $soyElMayor) { break }   # el otro se movera
        $cli.puerto = Get-PuertoLibre -Catalogo $cat2 -Minimo $Op.PuertoMinimo -Maximo $Op.PuertoMaximo
        Write-Host "  Puerto ocupado por un alta simultanea: se usa el $($cli.puerto)." -ForegroundColor Yellow
        [void](Set-ClienteKv -Vault $Op.KeyVault -Token $token -Cli $cli)
    }

    Write-Host "`nCliente guardado: $Conexion  ($Maquina, puerto local $($cli.puerto))" -ForegroundColor Green
    Write-Host "RECORDAR: poner tambien la contrasena en Odoo (respaldo)." -ForegroundColor Yellow

    if (Get-Process -Name mRemoteNG -ErrorAction SilentlyContinue) {
        Write-Host "mRemoteNG esta abierto: cerrarlo y lanzar 'Terminus - Iniciar dia' para ver el cliente." -ForegroundColor Yellow
    } else {
        & (Join-Path $PSScriptRoot 'Sincronizar-mRemote.ps1')
    }
} catch {
    $m = $_.Exception.Message
    if ($m -match '403|Forbidden') { $m = 'Sin permiso en el Key Vault (pedir al administrador que te anada al grupo de operadores).' }
    Write-Host "No se pudo guardar el cliente: $m" -ForegroundColor Red
    exit 1
} finally { $clave = $null }
