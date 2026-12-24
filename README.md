# Terminus (operador)

Scripts para que un operador de soporte se conecte por RDP a servidores de clientes a traves de **Azure Arc** (tunel SSH), desde mRemoteNG o desde la linea de comandos.

Este repositorio es generico: no contiene datos de ningun entorno ni claves. Los datos del entorno y la clave privada se entregan aparte (gestor de contrasenas) y se quedan solo en el PC del operador.

## Requisitos

- Windows 10/11 con PowerShell 5.1.
- Cuenta de Entra ID dentro del grupo de operadores (la da de alta el propietario del grupo).
- mRemoteNG instalado (opcional: tambien se puede conectar con `Connect-Cliente.ps1`).

## Instalacion (5 minutos)

1. Cerrar mRemoteNG.
2. Abrir **PowerShell como Administrador** con el usuario de Windows del propio operador.
3. Pegar la **linea de instalacion de operador** que entrega el administrador (la guarda en su gestor de contrasenas) y pulsar Intro.

Esa linea descarga este repositorio en `C:\Terminus\operador`, escribe `Operador.config.local.ps1` (suscripcion, tenant y clave privada, codificados en base64 dentro de la propia linea) y lanza `Preparar-Operador.ps1`, que hace el resto: Azure CLI + extension ssh, permisos de la carpeta, guarda la clave solo para este usuario (y la borra de la configuracion y del historial de PowerShell), crea las herramientas externas de mRemoteNG e inicia sesion en Azure.

Formato de `Operador.config.local.ps1` (por si se crea a mano):

```powershell
$OperadorLocal = @{
    SubscriptionId = '<guid de la suscripcion>'
    Tenant         = '<dominio del tenant>'
    UsuarioDefecto = '<usuario del tunel si el equipo no tiene etiqueta>'
    ClavePrivada   = @'
-----BEGIN OPENSSH PRIVATE KEY-----
...
-----END OPENSSH PRIVATE KEY-----
'@
}
```

Actualizar los scripts mas adelante: `C:\Terminus\operador\Actualizar-Operador.ps1`.

## Uso diario

- Cada manana: acceso directo **Terminus - Iniciar dia** (login + carpeta TERMINUS de mRemoteNG al dia + tuneles abiertos a la vez), o `az login --tenant <tenant>`.
- Los clientes salen solos en mRemoteNG, en la carpeta **TERMINUS**, con su usuario y contrasena. No hay que configurar nada a mano.
  - Cada "Iniciar dia" borra y recrea esa carpeta con el catalogo de clientes (Azure Key Vault). **No guardes nada propio dentro de TERMINUS**: se pierde. Tus otras carpetas, conexiones y contrasenas no se tocan nunca.
  - Si mRemoteNG esta abierto al lanzar "Iniciar dia", la carpeta no se actualiza (avisa): cerrarlo y repetir.
  - Se guarda una copia del fichero antes de cada cambio: `%APPDATA%\mRemoteNG\confCons.xml.terminus.bak`.
- **Cliente nuevo**: `C:\Terminus\operador\Anadir-Cliente.ps1` (pregunta equipo, nombre de la conexion, usuario y contrasena; el puerto lo asigna solo). Poner tambien la contrasena en Odoo (respaldo).
- Puertos: los clientes del catalogo usan 33500-49151; `Connect-Cliente.ps1` usa desde el 33000.
- Sin mRemoteNG: `C:\Terminus\operador\Connect-Cliente.ps1` lista los equipos y conecta.

## Ficheros

| Fichero | Que hace |
|---|---|
| `Preparar-Operador.ps1` | Instalacion del PC (se puede repetir). |
| `Tunnel-Open.ps1` / `Tunnel-Close.ps1` | Abren y cierran el tunel (los llama mRemoteNG). |
| `Iniciar-Dia.ps1` | Inicio del dia: login, sincroniza la carpeta TERMINUS y abre a la vez los tuneles de los clientes elegidos (acceso directo en el escritorio). |
| `Sincronizar-mRemote.ps1` | Catalogo de clientes (Key Vault) -> carpeta TERMINUS de mRemoteNG. `-Simular`, `-AutoTest`. |
| `Anadir-Cliente.ps1` | Da de alta o actualiza un cliente en el catalogo. |
| `MRemote-Lib.ps1` | Funciones (cifrado de mRemoteNG, fichero, Key Vault). No se ejecuta solo. |
| `Connect-Cliente.ps1` | Tunel + RDP sin mRemoteNG. |
| `Habilitar-Acceso.ps1` | Tras instalar un cliente: activa su acceso SSH en Azure (una vez por equipo). |
| `Configurar-mRemoteNG.ps1` | Crea las herramientas externas Terminus-Abrir / Terminus-Cerrar. |
| `Actualizar-Operador.ps1` | Baja la ultima version de los scripts (no toca configuracion ni clave). |
| `Copia-Clientes.ps1` | Copia un fichero a todos los clientes o a varios, desde el Bastion. Test previo obligatorio y aprobacion en Azure (aprobador del grupo Aprobadores-Copias, distinto de quien pide) antes de la copia real (ver cabecera del script). |
| `Comun.ps1` | Configuracion comun; lee `Operador.config.local.ps1`. |

## Diagnostico

En `C:\Terminus\operador`:

- `tunnel.log`: cada intento de tunel, con el motivo si falla.
- `tunnel_ssh_<equipo>_<puerto>.log`: salida del ultimo tunel a ese equipo.

Errores tipicos: *No hay sesion de Azure* (hacer `az login --tenant ...` con la cuenta de la empresa), *Permission denied* (clave o usuario del servidor), *not found* (el equipo no esta habilitado todavia).

## Seguridad

- La clave privada solo la puede leer el usuario de Windows del operador. Nunca va en este repositorio.
- Para entrar hacen falta las dos cosas: la clave **y** una cuenta de la empresa con MFA dentro del grupo de operadores. Sacar a alguien del grupo le quita el acceso a todos los clientes.
- En el servidor, la clave solo vale para conexiones que llegan por Arc y el reenvio de puertos se limita al RDP. Permite tambien ejecutar comandos y copiar ficheros con el usuario del tunel, que es administrador.
- Los nombres de equipo y usuario que llegan de mRemoteNG o de Azure se validan antes de usarlos en una orden.
