<#
=====================================================================
 Sincronizar-mRemote.ps1  -  Catalogo de clientes (Key Vault) -> mRemoteNG
=====================================================================
 Crea (o recrea) la carpeta TERMINUS en el mRemoteNG de este usuario con
 todos los clientes del catalogo. Lo demas del fichero (conexiones y
 contrasenas propias) no se toca nunca.

   - Cada ejecucion borra la carpeta TERMINUS y la deja como esta el
     catalogo. Lo que se cambie dentro de TERMINUS se pierde (es lo previsto).
   - Si mRemoteNG esta abierto NO se hace nada (lo sobrescribiria al cerrar).
   - Si el catalogo no se puede leer o viene vacio, no se toca nada.
   - Antes de escribir se guarda una copia: confCons.xml.terminus.bak
   - Si el fichero no cambia, no se reescribe.

 Lo llama Iniciar-Dia.ps1 despues del login de Azure. Tambien se puede
 lanzar a mano:
   .\Sincronizar-mRemote.ps1            -> sincroniza
   .\Sincronizar-mRemote.ps1 -Simular   -> dice que haria, sin escribir
   .\Sincronizar-mRemote.ps1 -AutoTest  -> prueba el cifrado en este PC
=====================================================================
#>

param(
    [string]$Ruta = "$env:APPDATA\mRemoteNG\confCons.xml",
    [switch]$Simular,
    [switch]$AutoTest
)

. (Join-Path $PSScriptRoot "Comun.ps1")
. (Join-Path $PSScriptRoot "MRemote-Lib.ps1")

# ---------------------------------------------------------------------------
# Autotest: comprueba cifrado/descifrado y (si hay) el DPAPI de este usuario.
# ---------------------------------------------------------------------------
if ($AutoTest) {
    $ok = $true
    try {
        $texto = 'prueba-' + [char]241 + '-123'      # con caracter no ASCII
        $c = Protect-MrngTexto -Texto $texto -Maestra 'mR3m' -Iter 1000
        $d = Unprotect-MrngTexto -Base64 $c -Maestra 'mR3m' -Iter 1000
        if ($d -ceq $texto) { Write-Host 'GCM + PBKDF2 ........ OK' -ForegroundColor Green } else { Write-Host 'GCM + PBKDF2 ........ FALLO' -ForegroundColor Red; $ok = $false }
        if ($env:OS -eq 'Windows_NT') {
            $p = Protect-MrngDpapi 'prueba-dpapi'
            if ((Unprotect-MrngDpapi $p) -ceq 'prueba-dpapi') { Write-Host 'DPAPI ............... OK' -ForegroundColor Green } else { Write-Host 'DPAPI ............... FALLO' -ForegroundColor Red; $ok = $false }
        }
    } catch { Write-Host "Autotest: $($_.Exception.Message)" -ForegroundColor Red; $ok = $false }
    if ($ok) { exit 0 } else { exit 1 }
}

Function Write-Aviso { param([string]$T) Write-Host "  mRemoteNG: $T" -ForegroundColor Yellow }

try {
    if (-not $Op.KeyVault) { Write-Aviso 'Falta KeyVault en Operador.config.local.ps1 (pedir la linea nueva al administrador). Se omite.'; exit 2 }

    # mRemoteNG abierto: sobrescribiria nuestros cambios al cerrarse.
    if (Get-Process -Name mRemoteNG -ErrorAction SilentlyContinue) {
        Write-Aviso 'esta abierto: cierralo y vuelve a lanzar "Iniciar dia" para actualizar la carpeta TERMINUS.'
        exit 3
    }

    # 1. Catalogo. Si falla o viene vacio, no se toca nada.
    $token    = Get-KvToken
    $catalogo = @(Get-CatalogoKv -Vault $Op.KeyVault -Token $token)
    if ($catalogo.Count -eq 0) { Write-Aviso 'el catalogo esta vacio o no se pudo leer. No se toca nada.'; exit 4 }

    # 2. Datos validos: las conexiones acaban en ordenes de ssh, solo caracteres seguros.
    $validos = @()
    foreach ($c in $catalogo) {
        if (-not (Test-NombreSeguro ([string]$c.maquina))) { Write-Aviso "cliente ignorado (nombre de equipo no valido): $($c.conexion)"; continue }
        if ([int]$c.puerto -lt 1024 -or [int]$c.puerto -gt 65535) { Write-Aviso "cliente ignorado (puerto no valido): $($c.conexion)"; continue }
        $validos += $c
    }
    if ($validos.Count -eq 0) { Write-Aviso 'ningun cliente valido en el catalogo. No se toca nada.'; exit 4 }
    $dup = Test-PuertosDuplicados $validos
    if ($dup) { Write-Aviso "puertos repetidos en el catalogo (avisar al administrador): $dup" }

    # 3. Fichero del operador: cargar (o crear) y aplicar.
    $nuevo = -not (Test-Path -LiteralPath $Ruta)
    if ($nuevo) { $doc = New-DocumentoMrng } else { $doc = New-Object System.Xml.XmlDocument; $doc.Load($Ruta) }
    $ctx = Get-MrngContexto $doc.DocumentElement
    $cambio = Set-CarpetaTerminus -Doc $doc -Ctx $ctx -Catalogo $validos

    if (-not $cambio -and -not $nuevo) { Write-Host "  mRemoteNG: carpeta TERMINUS al dia ($($validos.Count) clientes)." -ForegroundColor Green; exit 0 }
    if ($Simular) { Write-Host "  mRemoteNG: [simulacion] se escribirian $($validos.Count) clientes en TERMINUS." -ForegroundColor Cyan; exit 0 }

    Save-DocumentoMrng -Doc $doc -Ruta $Ruta
    Write-Host "  mRemoteNG: carpeta TERMINUS actualizada ($($validos.Count) clientes)." -ForegroundColor Green
    exit 0
} catch {
    Write-Aviso "no se pudo sincronizar: $($_.Exception.Message) (no se ha tocado nada)"
    exit 1
}
