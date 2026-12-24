<#
 MRemote-Lib.ps1  -  Funciones comunes para sincronizar mRemoteNG con el catalogo de clientes
 de Terminus (Azure Key Vault). Se usa con dot-sourcing:  . "$PSScriptRoot\MRemote-Lib.ps1"

 ARQUITECTURA (de arriba abajo)
   1. Cripto mRemoteNG   -> AES-256-GCM + PBKDF2 (clave maestra por defecto "mR3m") o DPAPI.
   2. Fichero confCons   -> se lee/escribe el XML del operador. SOLO se toca la carpeta TERMINUS.
   3. Key Vault (REST)   -> catalogo de clientes: un secreto por cliente, formato JSON.
   4. Nodos              -> como se construye la carpeta TERMINUS y cada conexion RDP.

 Compatible con Windows PowerShell 5.1 y PowerShell 7. No necesita modulos adicionales.
#>

Set-StrictMode -Version 2
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }

$script:MrngClaveDefecto = 'mR3m'     # clave maestra por defecto de mRemoteNG (es publica)
$script:MrngCarpeta      = 'TERMINUS' # unica carpeta que gestiona Terminus
$script:MrngVersionNueva = '2.6'      # ConfVersion para ficheros creados desde cero
$script:KvApi            = '7.4'

# ---------------------------------------------------------------------------------------------
# 1. CRIPTO
# ---------------------------------------------------------------------------------------------

# AES-GCM implementado en C# gestionado: .NET Framework (PS 5.1) no trae AesGcm y mRemoteNG usa
# nonces de 16 bytes (AesGcm de .NET solo admite 12). Validado contra 300 vectores de Python.
if (-not ('MrngGcm' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Security.Cryptography;

// AES-GCM con nonce de cualquier longitud (mRemoteNG usa 16 bytes; AesGcm de .NET solo admite 12).
// Implementacion minima de NIST SP 800-38D sobre AES-ECB. Solo para textos cortos (contrasenas).
public static class MrngGcm
{
    private static byte[] Bloque(ICryptoTransform aes, byte[] entrada)
    {
        byte[] salida = new byte[16];
        aes.TransformBlock(entrada, 0, 16, salida, 0);
        return salida;
    }

    private static void Xor(byte[] a, byte[] b)
    {
        for (int i = 0; i < 16; i++) { a[i] = (byte)(a[i] ^ b[i]); }
    }

    // Producto en GF(2^128), bits de mayor a menor peso.
    private static byte[] Mul(byte[] x, byte[] y)
    {
        byte[] z = new byte[16];
        byte[] v = (byte[])y.Clone();
        for (int i = 0; i < 128; i++)
        {
            if (((x[i >> 3] >> (7 - (i & 7))) & 1) != 0) { Xor(z, v); }
            bool ultimo = (v[15] & 1) != 0;
            for (int j = 15; j > 0; j--) { v[j] = (byte)((v[j] >> 1) | (v[j - 1] << 7)); }
            v[0] = (byte)(v[0] >> 1);
            if (ultimo) { v[0] = (byte)(v[0] ^ 0xE1); }
        }
        return z;
    }

    private static byte[] Absorber(byte[] h, byte[] y, byte[] datos)
    {
        for (int off = 0; off < datos.Length; off += 16)
        {
            byte[] b = new byte[16];
            int n = Math.Min(16, datos.Length - off);
            Array.Copy(datos, off, b, 0, n);
            Xor(y, b);
            y = Mul(y, h);
        }
        return y;
    }

    private static void PonerLong(byte[] dst, int pos, long v)
    {
        for (int i = 7; i >= 0; i--) { dst[pos + i] = (byte)(v & 0xFF); v = v >> 8; }
    }

    private static byte[] J0(byte[] h, byte[] nonce)
    {
        if (nonce.Length == 12)
        {
            byte[] j = new byte[16];
            Array.Copy(nonce, 0, j, 0, 12);
            j[15] = 1;
            return j;
        }
        byte[] y = Absorber(h, new byte[16], nonce);
        byte[] largo = new byte[16];
        PonerLong(largo, 8, (long)nonce.Length * 8);
        Xor(y, largo);
        return Mul(y, h);
    }

    private static void Inc32(byte[] c)
    {
        for (int i = 15; i >= 12; i--) { c[i] = (byte)(c[i] + 1); if (c[i] != 0) { break; } }
    }

    private static byte[] Ctr(ICryptoTransform aes, byte[] j0, byte[] datos)
    {
        byte[] c = (byte[])j0.Clone();
        byte[] salida = new byte[datos.Length];
        for (int off = 0; off < datos.Length; off += 16)
        {
            Inc32(c);
            byte[] ks = Bloque(aes, c);
            int n = Math.Min(16, datos.Length - off);
            for (int i = 0; i < n; i++) { salida[off + i] = (byte)(datos[off + i] ^ ks[i]); }
        }
        return salida;
    }

    private static byte[] Etiqueta(ICryptoTransform aes, byte[] h, byte[] j0, byte[] aad, byte[] cifrado)
    {
        byte[] y = new byte[16];
        y = Absorber(h, y, aad);
        y = Absorber(h, y, cifrado);
        byte[] largo = new byte[16];
        PonerLong(largo, 0, (long)aad.Length * 8);
        PonerLong(largo, 8, (long)cifrado.Length * 8);
        Xor(y, largo);
        y = Mul(y, h);
        Xor(y, Bloque(aes, j0));
        return y;
    }

    private static ICryptoTransform NuevoAes(byte[] clave)
    {
        Aes a = Aes.Create();
        a.Mode = CipherMode.ECB;
        a.Padding = PaddingMode.None;
        a.Key = clave;
        return a.CreateEncryptor();
    }

    // Devuelve texto cifrado + etiqueta de 16 bytes.
    public static byte[] Cifrar(byte[] clave, byte[] nonce, byte[] aad, byte[] texto)
    {
        using (ICryptoTransform t = NuevoAes(clave))
        {
            byte[] h = Bloque(t, new byte[16]);
            byte[] j0 = J0(h, nonce);
            byte[] c = Ctr(t, j0, texto);
            byte[] tag = Etiqueta(t, h, j0, aad, c);
            byte[] r = new byte[c.Length + 16];
            Array.Copy(c, 0, r, 0, c.Length);
            Array.Copy(tag, 0, r, c.Length, 16);
            return r;
        }
    }

    public static byte[] Descifrar(byte[] clave, byte[] nonce, byte[] aad, byte[] cifradoYEtiqueta)
    {
        if (cifradoYEtiqueta.Length < 16) { throw new CryptographicException("Datos demasiado cortos."); }
        int n = cifradoYEtiqueta.Length - 16;
        byte[] c = new byte[n];
        byte[] tag = new byte[16];
        Array.Copy(cifradoYEtiqueta, 0, c, 0, n);
        Array.Copy(cifradoYEtiqueta, n, tag, 0, 16);
        using (ICryptoTransform t = NuevoAes(clave))
        {
            byte[] h = Bloque(t, new byte[16]);
            byte[] j0 = J0(h, nonce);
            byte[] esperada = Etiqueta(t, h, j0, aad, c);
            int dif = 0;
            for (int i = 0; i < 16; i++) { dif |= (esperada[i] ^ tag[i]); }
            if (dif != 0) { throw new CryptographicException("Etiqueta GCM no valida (otra clave maestra o datos alterados)."); }
            return Ctr(t, j0, c);
        }
    }
}
'@ -Language CSharp
}
Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue

# Clave de 32 bytes: PBKDF2-HMAC-SHA1(clave maestra, sal, iteraciones)
Function Get-MrngClave {
    param([string]$Maestra, [byte[]]$Sal, [int]$Iter)
    $kdf = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($Maestra, $Sal, $Iter)
    try { return ,$kdf.GetBytes(32) } finally { $kdf.Dispose() }
}

# Formato del campo cifrado: base64( sal(16) + nonce(16) + cifrado + etiqueta(16) ), AAD = sal
Function Protect-MrngTexto {
    param([string]$Texto, [string]$Maestra, [int]$Iter)
    $rng   = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $sal   = New-Object byte[] 16; $rng.GetBytes($sal)
    $nonce = New-Object byte[] 16; $rng.GetBytes($nonce)
    $rng.Dispose()
    $clave = Get-MrngClave -Maestra $Maestra -Sal $sal -Iter $Iter
    $cif   = [MrngGcm]::Cifrar($clave, $nonce, $sal, [Text.Encoding]::UTF8.GetBytes($Texto))
    $todo  = New-Object byte[] (32 + $cif.Length)
    [Array]::Copy($sal,   0, $todo, 0,  16)
    [Array]::Copy($nonce, 0, $todo, 16, 16)
    [Array]::Copy($cif,   0, $todo, 32, $cif.Length)
    return [Convert]::ToBase64String($todo)
}

Function Unprotect-MrngTexto {
    param([string]$Base64, [string]$Maestra, [int]$Iter)
    $todo = [Convert]::FromBase64String($Base64)
    if ($todo.Length -lt 48) { throw 'Campo cifrado demasiado corto.' }
    $sal = New-Object byte[] 16;   [Array]::Copy($todo, 0,  $sal,   0, 16)
    $non = New-Object byte[] 16;   [Array]::Copy($todo, 16, $non,   0, 16)
    $cif = New-Object byte[] ($todo.Length - 32); [Array]::Copy($todo, 32, $cif, 0, $cif.Length)
    $clave = Get-MrngClave -Maestra $Maestra -Sal $sal -Iter $Iter
    return [Text.Encoding]::UTF8.GetString([MrngGcm]::Descifrar($clave, $non, $sal, $cif))
}

Function Protect-MrngDpapi {
    param([string]$Texto)
    $b = [Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($Texto), $null, 'CurrentUser')
    return [Convert]::ToBase64String($b)
}
Function Unprotect-MrngDpapi {
    param([string]$Base64)
    $b = [Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($Base64), $null, 'CurrentUser')
    return [Text.Encoding]::UTF8.GetString($b)
}

# Contexto de cifrado de un fichero: @{ Modo = 'Clave'|'Dpapi'; Maestra; Iter }
Function Protect-MrngCampo {
    param($Ctx, [string]$Texto)
    if ($Ctx.Modo -eq 'Dpapi') { return (Protect-MrngDpapi $Texto) }
    return (Protect-MrngTexto -Texto $Texto -Maestra $Ctx.Maestra -Iter $Ctx.Iter)
}
Function Unprotect-MrngCampo {
    param($Ctx, [string]$Valor)
    if ($Ctx.Modo -eq 'Dpapi') { return (Unprotect-MrngDpapi $Valor) }
    return (Unprotect-MrngTexto -Base64 $Valor -Maestra $Ctx.Maestra -Iter $Ctx.Iter)
}

# Detecta como esta protegido un fichero ya cargado. Devuelve el contexto o lanza error con
# un mensaje que el operador pueda entender (sin tocar nada).
Function Get-MrngContexto {
    param([System.Xml.XmlElement]$Raiz)
    if ($Raiz.GetAttribute('FullFileEncryption') -eq 'true') {
        throw 'El fichero de mRemoteNG tiene activado "Cifrar el fichero completo". Desactivalo en Opciones > Seguridad.'
    }
    if ($Raiz.GetAttribute('KeyProtection') -eq 'Dpapi') {
        return @{ Modo = 'Dpapi'; Maestra = $null; Iter = 0 }
    }
    $iter = 1000
    $it = $Raiz.GetAttribute('KdfIterations')
    if ($it -match '^\d+$') { $iter = [int]$it }
    $ctx = @{ Modo = 'Clave'; Maestra = $script:MrngClaveDefecto; Iter = $iter }
    $prot = $Raiz.GetAttribute('Protected')
    if ($prot) {
        $ok = $false
        try { $ok = ((Unprotect-MrngTexto -Base64 $prot -Maestra $ctx.Maestra -Iter $iter) -eq 'ThisIsNotProtected') } catch { $ok = $false }
        if (-not $ok) {
            throw 'El fichero de mRemoteNG usa una clave maestra propia. Terminus no la conoce: no se toca nada.'
        }
    }
    return $ctx
}

# ---------------------------------------------------------------------------------------------
# 2. PLANTILLAS DE NODOS (valores genericos de RDP; no contienen datos de clientes)
# ---------------------------------------------------------------------------------------------

$script:PlantillaConexion = @'
Icon=mRemoteNG
Panel=General
Protocol=RDP
PuttySession=Default Settings
ConnectToConsole=false
UseCredSsp=true
RenderingEngine=IE
ICAEncryptionStrength=EncrBasic
RDPAuthenticationLevel=WarnOnFailedAuth
RDPMinutesToIdleTimeout=0
RDPAlertIdleTimeout=false
LoadBalanceInfo=
Colors=Colors16Bit
Resolution=Res1600x900
AutomaticResize=true
DisplayWallpaper=false
DisplayThemes=false
EnableFontSmoothing=false
EnableDesktopComposition=false
CacheBitmaps=false
RedirectDiskDrives=false
RedirectPorts=false
RedirectPrinters=false
RedirectSmartCards=false
RedirectSound=DoNotPlay
SoundQuality=Dynamic
RedirectKeys=false
Connected=false
MacAddress=
VNCCompression=CompNone
VNCEncoding=EncHextile
VNCAuthMode=AuthVNC
VNCProxyType=ProxyNone
VNCProxyIP=
VNCProxyPort=0
VNCProxyUsername=
VNCProxyPassword=
VNCColors=ColNormal
VNCSmartSizeMode=SmartSAspect
VNCViewOnly=false
RDGatewayUsageMethod=Never
RDGatewayHostname=
RDGatewayUseConnectionCredentials=Yes
RDGatewayUsername=
RDGatewayPassword=
RDGatewayDomain=
InheritCacheBitmaps=false
InheritColors=false
InheritDisplayThemes=false
InheritDisplayWallpaper=false
InheritEnableFontSmoothing=false
InheritEnableDesktopComposition=false
InheritDomain=false
InheritIcon=false
InheritPanel=false
InheritPassword=false
InheritPort=false
InheritProtocol=false
InheritPuttySession=false
InheritRedirectDiskDrives=false
InheritRedirectKeys=false
InheritRedirectPorts=false
InheritRedirectPrinters=false
InheritRedirectSmartCards=false
InheritRedirectSound=false
InheritSoundQuality=false
InheritResolution=false
InheritAutomaticResize=false
InheritUseConsoleSession=false
InheritUseCredSsp=false
InheritRenderingEngine=false
InheritUsername=false
InheritICAEncryptionStrength=false
InheritRDPAuthenticationLevel=false
InheritRDPMinutesToIdleTimeout=false
InheritRDPAlertIdleTimeout=false
InheritLoadBalanceInfo=false
InheritPreExtApp=false
InheritPostExtApp=false
InheritMacAddress=false
InheritUserField=false
InheritExtApp=false
InheritVNCCompression=false
InheritVNCEncoding=false
InheritVNCAuthMode=false
InheritVNCProxyType=false
InheritVNCProxyIP=false
InheritVNCProxyPort=false
InheritVNCProxyUsername=false
InheritVNCProxyPassword=false
InheritVNCColors=false
InheritVNCSmartSizeMode=false
InheritVNCViewOnly=false
InheritRDGatewayUsageMethod=false
InheritRDGatewayHostname=false
InheritRDGatewayUseConnectionCredentials=false
InheritRDGatewayUsername=false
InheritRDGatewayPassword=false
InheritRDGatewayDomain=false
'@
$script:PlantillaCarpeta = @'
Expanded=true
Icon=mRemoteNG
Panel=General
Protocol=RDP
PuttySession=Default Settings
ConnectToConsole=false
UseCredSsp=true
RenderingEngine=IE
ICAEncryptionStrength=EncrBasic
RDPAuthenticationLevel=NoAuth
RDPMinutesToIdleTimeout=0
RDPAlertIdleTimeout=false
LoadBalanceInfo=
Colors=Colors16Bit
Resolution=FitToWindow
AutomaticResize=true
DisplayWallpaper=false
DisplayThemes=false
EnableFontSmoothing=false
EnableDesktopComposition=false
CacheBitmaps=false
RedirectDiskDrives=false
RedirectPorts=false
RedirectPrinters=false
RedirectSmartCards=false
RedirectSound=DoNotPlay
SoundQuality=Dynamic
RedirectKeys=false
Connected=false
MacAddress=
VNCCompression=CompNone
VNCEncoding=EncHextile
VNCAuthMode=AuthVNC
VNCProxyType=ProxyNone
VNCProxyIP=
VNCProxyPort=0
VNCProxyUsername=
VNCProxyPassword=
VNCColors=ColNormal
VNCSmartSizeMode=SmartSAspect
VNCViewOnly=false
RDGatewayUsageMethod=Never
RDGatewayHostname=
RDGatewayUseConnectionCredentials=Yes
RDGatewayUsername=
RDGatewayPassword=
RDGatewayDomain=
InheritCacheBitmaps=false
InheritColors=false
InheritDisplayThemes=false
InheritDisplayWallpaper=false
InheritEnableFontSmoothing=false
InheritEnableDesktopComposition=false
InheritDomain=false
InheritIcon=false
InheritPanel=false
InheritPassword=false
InheritPort=false
InheritProtocol=false
InheritPuttySession=false
InheritRedirectDiskDrives=false
InheritRedirectKeys=false
InheritRedirectPorts=false
InheritRedirectPrinters=false
InheritRedirectSmartCards=false
InheritRedirectSound=false
InheritSoundQuality=false
InheritResolution=false
InheritAutomaticResize=false
InheritUseConsoleSession=false
InheritUseCredSsp=false
InheritRenderingEngine=false
InheritUsername=false
InheritICAEncryptionStrength=false
InheritRDPAuthenticationLevel=false
InheritRDPMinutesToIdleTimeout=false
InheritRDPAlertIdleTimeout=false
InheritLoadBalanceInfo=false
InheritPreExtApp=false
InheritPostExtApp=false
InheritMacAddress=false
InheritUserField=false
InheritExtApp=false
InheritVNCCompression=false
InheritVNCEncoding=false
InheritVNCAuthMode=false
InheritVNCProxyType=false
InheritVNCProxyIP=false
InheritVNCProxyPort=false
InheritVNCProxyUsername=false
InheritVNCProxyPassword=false
InheritVNCColors=false
InheritVNCSmartSizeMode=false
InheritVNCViewOnly=false
InheritRDGatewayUsageMethod=false
InheritRDGatewayHostname=false
InheritRDGatewayUseConnectionCredentials=false
InheritRDGatewayUsername=false
InheritRDGatewayPassword=false
InheritRDGatewayDomain=false
'@

Function ConvertFrom-Plantilla {
    param([string]$Texto)
    $lista = New-Object System.Collections.Specialized.OrderedDictionary
    foreach ($l in ($Texto -split "`r?`n")) {
        if ($l -match '^([A-Za-z0-9_]+)=(.*)$') { $lista[$Matches[1]] = $Matches[2] }
    }
    return $lista
}

# GUID estable por maquina: el Id no cambia entre dias (mRemoteNG conserva seleccion y paneles).
Function Get-IdEstable {
    param([string]$Semilla)
    $md5 = [System.Security.Cryptography.MD5]::Create()
    try { $h = $md5.ComputeHash([Text.Encoding]::UTF8.GetBytes('terminus:' + $Semilla)) } finally { $md5.Dispose() }
    return ([Guid]::new($h)).ToString()
}

# ---------------------------------------------------------------------------------------------
# 3. CARPETA TERMINUS
# ---------------------------------------------------------------------------------------------

Function New-NodoCarpeta {
    param([System.Xml.XmlDocument]$Doc)
    $n = $Doc.CreateElement('Node')
    $n.SetAttribute('Name', $script:MrngCarpeta)
    $n.SetAttribute('Type', 'Container')
    $n.SetAttribute('Descr', 'Gestionada por Terminus: se recrea en cada Iniciar dia. No guardes aqui nada propio.')
    $n.SetAttribute('Id', (Get-IdEstable 'carpeta'))
    $n.SetAttribute('Parent', '')
    $n.SetAttribute('Expanded', 'false')
    $plt = ConvertFrom-Plantilla $script:PlantillaCarpeta
    foreach ($k in $plt.Keys) { if (-not $n.HasAttribute($k)) { $n.SetAttribute($k, [string]$plt[$k]) } }
    return $n
}

# Cliente del catalogo -> nodo RDP. El puerto es el de la boca local del tunel (127.0.0.1).
Function New-NodoConexion {
    param([System.Xml.XmlDocument]$Doc, $Ctx, $Cli, [string]$IdCarpeta)
    $n = $Doc.CreateElement('Node')
    $n.SetAttribute('Name',     [string]$Cli.conexion)
    $n.SetAttribute('Type',     'Connection')
    $n.SetAttribute('Descr',    'Terminus')
    $n.SetAttribute('Id',       (Get-IdEstable ([string]$Cli.maquina)))
    $n.SetAttribute('Parent',   $IdCarpeta)
    $n.SetAttribute('Hostname', '127.0.0.1')
    $n.SetAttribute('Port',     [string]$Cli.puerto)
    $n.SetAttribute('Username', [string]$Cli.usuario)
    $n.SetAttribute('Domain',   [string]$Cli.dominio)
    $n.SetAttribute('Password', (Protect-MrngCampo -Ctx $Ctx -Texto ([string]$Cli.clave)))
    # Iniciar-Dia.ps1 localiza las conexiones Terminus por estos tres campos:
    $n.SetAttribute('UserField',  [string]$Cli.maquina)
    $n.SetAttribute('PreExtApp',  'Terminus-Abrir')
    $n.SetAttribute('PostExtApp', 'Terminus-Cerrar')
    $n.SetAttribute('ExtApp',     '')
    $plt = ConvertFrom-Plantilla $script:PlantillaConexion
    foreach ($k in $plt.Keys) { if (-not $n.HasAttribute($k)) { $n.SetAttribute($k, [string]$plt[$k]) } }
    return $n
}

# Firma de la carpeta (con las claves en claro) para saber si hace falta reescribir el fichero.
Function Get-FirmaCarpeta {
    param([System.Xml.XmlElement]$Carpeta, $Ctx)
    if ($null -eq $Carpeta) { return '' }
    $lineas = New-Object System.Collections.Generic.List[string]
    foreach ($c in $Carpeta.SelectNodes('Node')) {
        $pw = ''
        try { $pw = Unprotect-MrngCampo -Ctx $Ctx -Valor $c.GetAttribute('Password') } catch { $pw = '<ilegible>' }
        $lineas.Add(('{0}|{1}|{2}|{3}|{4}|{5}|{6}|{7}' -f $c.GetAttribute('Name'), $c.GetAttribute('Id'),
            $c.GetAttribute('Port'), $c.GetAttribute('Username'), $c.GetAttribute('Domain'),
            $c.GetAttribute('UserField'), $pw, $c.GetAttribute('PreExtApp')))
    }
    return (($lineas | Sort-Object) -join "`n")
}

# Aplica el catalogo sobre un documento XML cargado. Devuelve $true si cambio algo.
# - Borra SOLO el contenedor TERMINUS de primer nivel (y duplicados con ese nombre) y lo recrea.
# - No toca ningun otro nodo ni atributo de la raiz.
Function Set-CarpetaTerminus {
    param([System.Xml.XmlDocument]$Doc, $Ctx, $Catalogo)
    $raiz = $Doc.DocumentElement
    $viejas = @($raiz.SelectNodes("Node[@Type='Container' and @Name='$($script:MrngCarpeta)']"))
    $firmaVieja = ''
    if ($viejas.Count -eq 1) { $firmaVieja = Get-FirmaCarpeta -Carpeta $viejas[0] -Ctx $Ctx }

    $carpeta = New-NodoCarpeta -Doc $Doc
    foreach ($cli in ($Catalogo | Sort-Object { [string]$_.conexion })) {
        [void]$carpeta.AppendChild((New-NodoConexion -Doc $Doc -Ctx $Ctx -Cli $cli -IdCarpeta $carpeta.GetAttribute('Id')))
    }
    $firmaNueva = Get-FirmaCarpeta -Carpeta $carpeta -Ctx $Ctx
    if ($viejas.Count -eq 1 -and $firmaVieja -eq $firmaNueva) { return $false }

    foreach ($v in $viejas) { [void]$raiz.RemoveChild($v) }
    [void]$raiz.AppendChild($carpeta)
    return $true
}

# Documento nuevo (operador sin fichero de mRemoteNG todavia): clave por defecto.
Function New-DocumentoMrng {
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $false
    [void]$doc.AppendChild($doc.CreateXmlDeclaration('1.0', 'utf-8', $null))
    $ns = 'http://mremoteng.org'
    $r = $doc.CreateElement('mrng', 'Connections', $ns)
    $r.SetAttribute('Name', 'Connections')
    $r.SetAttribute('Export', 'false')
    $r.SetAttribute('EncryptionEngine', 'AES')
    $r.SetAttribute('BlockCipherMode', 'GCM')
    $r.SetAttribute('KdfIterations', '1000')
    $r.SetAttribute('FullFileEncryption', 'false')
    $r.SetAttribute('Protected', (Protect-MrngTexto -Texto 'ThisIsNotProtected' -Maestra $script:MrngClaveDefecto -Iter 1000))
    $r.SetAttribute('ConfVersion', $script:MrngVersionNueva)
    [void]$doc.AppendChild($r)
    return $doc
}

# Escritura atomica: temporal + reemplazo. UTF-8 sin BOM, como mRemoteNG.
Function Save-DocumentoMrng {
    param([System.Xml.XmlDocument]$Doc, [string]$Ruta)
    $dir = Split-Path -Parent $Ruta
    if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    $tmp = $Ruta + '.terminus.tmp'
    $cfg = New-Object System.Xml.XmlWriterSettings
    $cfg.Indent = $true
    $cfg.Encoding = New-Object System.Text.UTF8Encoding($false)
    $w = [System.Xml.XmlWriter]::Create($tmp, $cfg)
    try { $Doc.Save($w) } finally { $w.Close() }
    # -ErrorAction Stop: un fallo de disco o de fichero bloqueado NO debe acabar en "actualizada".
    if (Test-Path -LiteralPath $Ruta) {
        Copy-Item -LiteralPath $Ruta -Destination ($Ruta + '.terminus.bak') -Force -ErrorAction Stop   # una sola copia rotativa
        Move-Item -LiteralPath $tmp -Destination $Ruta -Force -ErrorAction Stop
    } else {
        Move-Item -LiteralPath $tmp -Destination $Ruta -ErrorAction Stop
    }
}

# ---------------------------------------------------------------------------------------------
# 4. KEY VAULT (REST, sin modulos)
# ---------------------------------------------------------------------------------------------

Function Get-KvToken {
    $ErrorActionPreference = 'Continue'   # PS 5.1: con Stop, el "2>$null" cortaria el script
    $t = & az account get-access-token --resource https://vault.azure.net --query accessToken -o tsv 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $t) { throw 'No hay sesion de Azure valida (az login).' }
    return ([string]$t).Trim()
}

Function Get-KvNombreSecreto {
    param([string]$Maquina)
    $n = 'cli-' + ($Maquina -replace '[^A-Za-z0-9-]', '-')
    if ($n.Length -gt 127) { $n = $n.Substring(0, 127) }
    return $n
}

# Lee todo el catalogo (lista + get en paralelo). Devuelve objetos {conexion,maquina,puerto,usuario,dominio,clave}.
Function Get-CatalogoKv {
    param([string]$Vault, [string]$Token)
    Add-Type -AssemblyName System.Net.Http -ErrorAction SilentlyContinue
    $base = "https://$Vault.vault.azure.net"
    $http = New-Object System.Net.Http.HttpClient
    $http.DefaultRequestHeaders.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue('Bearer', $Token)
    $http.Timeout = [TimeSpan]::FromSeconds(30)
    try {
        $urls = New-Object System.Collections.Generic.List[string]
        $next = "$base/secrets?api-version=$($script:KvApi)&maxresults=25"
        while ($next) {
            $r = $http.GetStringAsync($next).GetAwaiter().GetResult() | ConvertFrom-Json
            foreach ($s in $r.value) {
                if ($s.attributes.enabled -and $s.tags -and $s.tags.terminus -eq 'cliente') { $urls.Add($s.id + "?api-version=$($script:KvApi)") }
            }
            $next = $null
            if ($r.PSObject.Properties['nextLink'] -and $r.nextLink) { $next = $r.nextLink }
        }
        $tareas = @(); foreach ($u in $urls) { $tareas += $http.GetStringAsync($u) }
        if ($tareas.Count -gt 0) { [void][System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]$tareas) }
        $salida = @()
        foreach ($t in $tareas) {
            $sec = $t.Result | ConvertFrom-Json
            $o = $sec.value | ConvertFrom-Json
            if ($o.v -ne 1 -or -not $o.maquina -or -not $o.puerto) { continue }
            $salida += $o
        }
        return $salida   # el que llama lo envuelve en @() para tratarlo siempre como lista
    } finally { $http.Dispose() }
}

# Crea/actualiza un cliente. Se niega si el nombre de secreto ya existe con OTRA maquina.
Function Set-ClienteKv {
    param([string]$Vault, [string]$Token, $Cli)
    $nombre = Get-KvNombreSecreto $Cli.maquina
    $h = @{ Authorization = "Bearer $Token" }
    $url = "https://$Vault.vault.azure.net/secrets/$nombre"
    try {
        $ex = Invoke-RestMethod -Uri "${url}?api-version=$($script:KvApi)" -Headers $h -Method Get
        $o = $ex.value | ConvertFrom-Json
        if ($o.maquina -and $o.maquina -ne $Cli.maquina) { throw "El secreto $nombre ya existe para otra maquina ($($o.maquina))." }
    } catch {
        if ($_.Exception.Message -like 'El secreto*') { throw }
        # 404 = no existe: se crea
    }
    $json = ([ordered]@{ v = 1; conexion = $Cli.conexion; maquina = $Cli.maquina; puerto = [int]$Cli.puerto;
              usuario = $Cli.usuario; dominio = $Cli.dominio; clave = $Cli.clave } | ConvertTo-Json -Compress)
    $body = @{ value = $json; contentType = 'application/json'; tags = @{ terminus = 'cliente' } } | ConvertTo-Json -Compress
    # charset explicito: sin el, PowerShell 5.1 envia ISO-8859-1 y rompe acentos, enes y euros.
    [void](Invoke-RestMethod -Uri "${url}?api-version=$($script:KvApi)" -Headers $h -Method Put -Body $body -ContentType 'application/json; charset=utf-8')
    return $nombre
}

# Siguiente puerto libre del catalogo (rango 33500-49151).
Function Get-PuertoLibre {
    param($Catalogo, [int]$Minimo = 33500, [int]$Maximo = 49151)
    $max = $Minimo - 1
    foreach ($c in $Catalogo) { if ([int]$c.puerto -gt $max) { $max = [int]$c.puerto } }
    if ($max + 1 -gt $Maximo) { throw "No quedan puertos libres en el rango $Minimo-$Maximo." }
    return ($max + 1)
}

# Puertos repetidos en el catalogo (por altas simultaneas): devuelve texto descriptivo o $null.
Function Test-PuertosDuplicados {
    param($Catalogo)
    $dup = $Catalogo | Group-Object { [int]$_.puerto } | Where-Object { $_.Count -gt 1 }
    if (-not $dup) { return $null }
    return (($dup | ForEach-Object { "puerto $($_.Name): " + (($_.Group | ForEach-Object { $_.conexion }) -join ', ') }) -join '; ')
}
