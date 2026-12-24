# Terminus · operador (PÚBLIC)

Scripts del PC de l'operador de suport per connectar per RDP a servidors de clients via **Azure Arc** (túnel SSH), des de mRemoteNG o línia d'ordres. **Repo públic**: genèric. Part d'un trio amb `terminus_cliente` (públic) i `terminus_admin` (privat).

## Regla d'or
**Mai** IDs, tenant, subscripció, claus privades, usuaris ni noms de clients aquí (ni en exemples, ni en commits). Les dades i la clau privada s'entreguen a part (línia d'instal·lació a el gestor de contrasenyes) i es queden només al PC de l'operador.

## Mapa
- `Preparar-Operador.ps1` (CLI d'Azure + extensió ssh, permisos, clau només per a l'usuari, eines de mRemoteNG, login), `Actualizar-Operador.ps1`, `Comun.ps1`, `Configurar-mRemoteNG.ps1`.
- Ús diari: `Iniciar-Dia.ps1` (login + túnels), `Connect-Cliente.ps1`, `Habilitar-Acceso.ps1`, `Tunnel-Open.ps1`, `Tunnel-Close.ps1`.
- A mRemoteNG, per client: Host `127.0.0.1`, port propi del client, usuari = nom de l'equip a Azure, eines externes `Terminus-Abrir` / `Terminus-Cerrar`.
- Config local `Operador.config.local.ps1` (no es puja). Windows 10/11 + PowerShell 5.1.

## Estat (24-12-2026)
- A `main`: carpeta TERMINUS de mRemoteNG sincronitzada amb el catàleg (Key Vault), `Anadir-Cliente.ps1` i `Copia-Clientes.ps1` (test + aprovació a Azure).
- **Pendent de provar en Windows real** (PowerShell 5.1, mRemoteNG i Azure). Fins ara, només amb simuladors.
- Paranys de PowerShell 5.1 ja trobats: `@(... | ConvertFrom-Json)` no recorre la llista (cal un parèntesi més), `2>$null` amb `ErrorActionPreference = Stop` talla l'script, i `Invoke-RestMethod` necessita `charset=utf-8`.
- Idioma de docs i missatges: castellà. Detalls a `README.md`.

## Normes de treball (Àlex)
- Català, concís, sense farciment. Si fa una pregunta o un dubte, només respon: no toquis res fins que ho digui.
- Un canvi = una PR. S'ajunta amb *squash* quan el CI és verd (si n'hi ha). No facis deploys: els fa ell.
- Passos de terminal amb `vim` (no `nano`). Codi comentat per blocs.
- Mai contrasenyes, claus ni tokens en codi, notes ni README.
- En acabar una sessió: posa al dia l'**Estat** d'aquest fitxer i afegeix una entrada a `docs/historial.md`.
