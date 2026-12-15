# PublishToIIS

Pequeño módulo PowerShell para publicar proyectos .NET a IIS con un swap seguro y carga de configuración centralizada por entorno.

Uso rápido:

- Cargar el módulo (desde la raíz del repo):

  Import-Module .\PublishToIIS.psd1

- Obtener configuración para el entorno activo:

  $cfg = Get-PublishConfig -Environment 'dev'

- Publicar (uso simple):

  Publish -ProjectPath $cfg.origin -Destination $cfg.destination -Configuration Release

- web.config: por defecto se PRESERVA el del servidor (el del repo se descarta).
  Para publicar el web.config del repo (p. ej. cuando la release incluye cambios
  de configuracion como customErrors):

  Publish ... -OverrideWebconfig

  Con -OverrideWebconfig el web.config del servidor queda guardado al lado como
  `web.config.previous` para poder comparar o restaurar.

  Al preservar, lo que depende de los binarios del build viaja con el build: el
  `<runtime>` (redirecciones de ensamblados), los `system.web/compilation/assemblies`
  y los `mimeMap` de `system.webServer/staticContent` que le falten al del servidor
  (sin el del `.webp`, IIS daba 404 a las fotos que la app aceptaba). El resto (appSettings, conexiones, customErrors...)
  es del servidor. Sin esto, un build que cambia de version una DLL rompia el site
  hasta editar su web.config a mano (System.Memory de NPOI 2.7.6, 05 y 07/10/2026).

- Sello de versión: cada Publish escribe `deploy-info.json` (rama, commit, fechas,
  entorno, quién publica) en la raíz del site — consultable en `GET /deploy-info.json`.
  También invocable a mano: `New-DeployInfo -ProjectPath <workingCopy> -OutputDir <dir> -Environment <env>`

- Publish sin privilegios (tarea 'Publish Local'). El único paso que necesita
  elevación es registrar la tarea, UNA vez por máquina:

      Register-PublishTask              # equipo de desarrollo
      Register-PublishTask -Unattended  # servidor

  (`Register-PublishTask` es el envoltorio del script `tools\Register-PublishLocalTask.ps1`;
  localiza el repo solo, sin que haya que saber la ruta.)

  `-Unattended` registra la tarea con LogonType **S4U**: se ejecuta aunque nadie
  tenga sesión iniciada (imprescindible si la llamada llega de fuera) y sin
  guardar contraseña. Sin él, la tarea solo corre con la sesión del usuario
  abierta, que es lo que interesa en un portátil.

  A partir de ahí, cada publicación se pide desde una consola **normal**:

      Request-Publish -Environment devecoand1 -Branch main_deploy-20260730 -Execute

  `Request-Publish` es exactamente la llamada que hará el job de CI o el
  dashboard: escribe la orden, dispara la tarea y espera el resultado. Todo el
  trabajo con privilegios (checkout, restore de NuGet, MSBuild, parada del app pool y swap) lo hace
  la tarea. Opciones: `-NoWait` (dispara y vuelve), `-TimeoutSeconds`,
  `-OverrideWebconfig`, `-TaskName`.

  Mientras publica, `Request-Publish` va volcando el log de la tarea en tu
  consola (prefijado con `|`): la tarea corre en su propio proceso y su salida va
  al transcript, no a tu terminal, asi que sin esto la consola se queda muda
  durante todo el MSBuild y parece colgada. Con `-Quiet` se calla y solo devuelve
  el resultado.

- Disparo REMOTO (por HTTP, desde otra maquina). Un endpoint que corre en el
  servidor destino, escucha solo en loopback y se expone por un site de IIS con
  reverse proxy (hostname + TLS). Es la misma mitad sin privilegios del flujo:
  escribe la orden y dispara 'Publish Local'. Montaje completo del servidor en
  `docs/deploy-endpoint.md`. Alta (elevado, una vez):

      .\tools\Register-DeployEndpointTask.ps1 -Port 8770

  y desde el cliente:

      $env:PUBLISHTOIIS_API_TOKEN = '<token del servidor>'
      Request-RemotePublish -Url https://deployments-76.economitza.com `
          -Environment devecoesp1 -Branch main_deploy-20260901 -Execute

  Para publicar un commit concreto no hace falta rama: `-Commit <sha>` (o el
  SHA, de 7 a 40 caracteres hexadecimales, en `-Branch` o en el dashboard)
  hace checkout con HEAD desacoplado. Basta con que el commit esté en alguna
  rama de origin. En el `deploy-info.json`, `detached` es `true`; `branch` es
  la rama de origin que tiene ese commit en la punta, o va vacía, y entonces
  `containedIn` dice dónde está (`main~312`).

      Request-RemotePublish -Server deployments-76 -Environment devecoesp1 -Commit a7282e491 -Execute

  Si la build falla, el mensaje del resultado trae sus primeras líneas de
  error; la salida entera está en el transcript (`GET /api/log`).

  El cliente remoto funciona también desde Linux con pwsh 7 (clon del repo e
  `Import-Module <clon>/PublishToIIS.psd1`): `Set-DeployToken` guarda allí el
  token en `~/.local/share/PublishToIIS/tokens/` (o bajo `$XDG_DATA_HOME`).

  Piezas sueltas, por si se quiere disparar a mano o desde otro lenguaje:
  `Write-PublishOrder` deja `%ProgramData%\PublishToIIS\publish-order.json`
  (`{"environment":"...","branch":"...","execute":true}`), `schtasks /run /tn
  "Publish Local"` la dispara y `Wait-PublishResult` espera el desenlace. La
  tarea deja `publish-order.log` (transcript) y `publish-order.result.json`
  (`status` ok/error, mensaje, tiempos); la orden se consume (se renombra a
  `.consumed`) para que un /run accidental no re-publique. Sin `execute:true` la
  orden es dry-run.

  *Gotcha:* el `result.json` lo escribe la tarea **elevada** y, con la ACL por
  defecto de `%ProgramData%`, quien la dispara sin privilegios no puede borrarlo
  — se comía el resultado de la ejecución anterior. Por eso cada orden lleva un
  `runId` que la tarea devuelve en el resultado y `Wait-PublishResult` exige que
  coincida (`-RunId`). El registro además da permiso de Modify sobre la carpeta.

- Aprovisionamiento desde plantilla: si la entrada del entorno declara
  `templateSite` (un site IIS del mismo servidor), el primer publish crea lo que
  falte —carpeta, app pool y site llamados como el entorno, bindings 80/443 para
  el host de `siteUrl` con el certificado de la plantilla, `Web.config` y
  `connections.config` sembrados desde ella— y con `databaseMap`
  (`{"CCEspana": "CCEspana_esp3"}`) apunta las cadenas sembradas a su propia
  base de datos. Idempotente: en los siguientes publish no toca nada. Es
  `Initialize-IisSite`, la misma función que usa `tools\New-LocalIisSite.ps1`
  para los sites locales. Sin `templateSite`, un destino inexistente falla como
  siempre: aprovisionar es una decisión declarada, no un efecto de una ruta mal
  escrita.

- Tipo de proyecto: `kind` en la entrada del entorno. Por defecto `mvc` (el
  e-market: MSBuild, `Web.config` y `connections.config` del site). Con
  `aspnetcore` (la API) compila con `dotnet publish`, conserva `web.config` y los
  `appsettings*.json` del site (del `<aspNetCore>` solo el ejecutable y el
  alojamiento vienen del build) y mantiene `Logs\` entre publicaciones. Al
  aprovisionar siembra esos ficheros de la plantilla y escribe `seedAppSettings`
  en el `appsettings.<ASPNETCORE_ENVIRONMENT>.json`:

      "deveco-api-marc": {
        "server": "deployments-76", "kind": "aspnetcore",
        "origin": "E:\\git\\central-compres-api\\central-de-compres-integracio",
        "destination": "E:\\wwwrootDevecoApiMarc",
        "siteUrl": "https://deveco-api-marc.economitza.com",
        "templateSite": "devecoesp1api.economitza.com",
        "seedAppSettings": { "BackgroundServices": { "PriceImportEnabled": false } }
      }

  `templateSite` vale como nombre del site o como el host que sirve. El servidor
  necesita una vez el SDK de .NET, el clon del repo y la fuente NuGet privada:
  `tools\Install-AspNetCorePrereqs.ps1` (elevado, con el usuario de la tarea
  «Publish Local»; `-DryRun` enseña lo que haría).

- Portapapeles del escritorio remoto: si copiar en el equipo local y pegar en el
  servidor deja de funcionar, es `rdpclip.exe` colgado en la sesión del servidor.
  `tools\Install-RdpClipboardGuard.ps1` (elevado, una vez por servidor) lo reinicia
  solo al iniciar sesión y en cada reconexión, y deja el acceso directo
  «Reiniciar portapapeles» (Ctrl+Alt+V) en el escritorio para reiniciarlo a mano.

- Actualizar el publicador de un servidor SIN RDP: `Request-RemoteUpdate -Server
  deployments-76`. Encola una orden `kind=update` en la misma cola que los
  despliegues (nunca coincide con un publish), la tarea elevada hace `git pull`
  + reinstalación y reinicia el listener; el cliente espera el resultado y
  enseña el salto de versión (`Get-RemoteDeployVersion` lo consulta a secas).
  La primera vez que un servidor recibe una versión con `/api/update` hay que
  actualizarlo por RDP con `Update-PublishToIIS`; a partir de ahí, ya no.

- Reciclar el app pool de un entorno SIN publicar ni RDP: `Request-RemoteRecycle
  -Server deployments-76 -Environment devecoandapi1` (`POST /api/recycle`, orden
  `kind=recycle` por la misma cola). La tarea elevada busca el pool por la ruta
  física del `destination` (como el refresco de BD), lo recicla, o lo arranca si
  estaba parado, y deja en el resultado el pool y su estado antes y después. Es lo
  que hace falta tras editar a mano en el servidor el `appsettings.json` de una API
  o el `Web.config` de un e-market. Solo entornos de `environments.json`. En local,
  `Request-Recycle -Environment <entorno>`.

- Versionado por push: los push de este repo van por `tools\Push-Release.ps1`,
  que **sube el `ModuleVersion` en +1 el tercer dígito** (patch), commitea
  `chore(release): vX.Y.Z` y pushea en un paso. `-Minor`/`-Major` suben ese nivel
  reiniciando los de abajo; `-DryRun` solo muestra el salto. Commitea tu trabajo
  primero y luego lanza el helper (sube tu trabajo y el bump juntos).
  Al terminar llama a `tools\Sync-GitLab.ps1`, que lleva la versión a la rama
  `claude-mantaining` de la copia del GitLab de RC
  (`economitza/customeconomitza/publishtoiis`) con un commit de unión: el código de
  HEAD más el `.gitlab-ci.yml` propio de GitLab, que avanza sin forzar. A `main`,
  protegida, pasa por la MR abierta desde esa rama, que fusiona un Maintainer. Si la
  sincronización falla, GitHub ya está subido: se relanza `Sync-GitLab.ps1` (`-DryRun`
  dice qué haría). Las dos historias nacieron por separado y no tienen ancestro común.

- Alta de un entorno sin editar el JSON a mano: `tools\Add-PublishEnvironment.ps1`
  pregunta los campos por consola (Name obligatorio; Origin/Destination/AppPool/
  SiteUrl/ServerName/EndpointUrl opcionales), inserta la entrada preservando el
  formato del fichero y, al confirmar, **commitea y pushea** a origin para que el
  entorno quede disponible en todas las maquinas con un `git pull` /
  `Update-PublishToIIS`. Con `EndpointUrl` el entorno se publica en remoto por el
  endpoint; sin el, en local. Acepta los campos por parametro (`-NonInteractive`)
  para scripting, y `-NoPush` para solo modificar el fichero local.

- Nada de rutas: `Get-PublishToIISRepo` localiza la copia de trabajo git por
  `-RepoPath`, por la variable `PUBLISHTOIIS_REPO` que deja `Install.ps1` o, si el
  módulo se importó desde el propio repo, por su carpeta. `Update-PublishToIIS` y
  `Register-PublishTask` la usan. *Ojo al arranque en una máquina nueva:* hasta
  que no se ejecuta `Install.ps1` UNA vez desde el repo, `PUBLISHTOIIS_REPO` no
  existe y un `Import-Module PublishToIIS` a secas carga la copia instalada, que
  puede ser vieja — comprobable con `(Get-Module PublishToIIS).Path`.

- **Encoding: los `.ps1`/`.psm1` con acentos van en UTF-8 CON BOM.** Windows
  PowerShell 5.1 lee un fichero sin BOM como ANSI y los acentos salen como
  mojibake, tanto en pantalla como en cualquier texto que el script componga; y
  5.1 es quien ejecuta `Install.ps1` y el registro de la tarea. Hay dos pruebas
  en `tests/` que fallan si aparece un fichero sin BOM o con mojibake ya escrito.

## Sustituir, cancelar y vaciar la cola

La cola del endpoint publica de una en una, y en el 76 una publicación del e-market tarda unos 20 minutos. Para que
una orden que ya sobra no ocupe ese tiempo:

- **Una publicación sustituye a la que espera para el mismo entorno.** Al encolar una publicación de verdad
  (`-Execute`), las que esperaban turno para ese entorno salen de la cola; la que ya corre sigue, y un dry-run no
  sustituye a nada. La respuesta de `POST /api/publish` trae `superseded` con sus runId, y el cliente lo dice.
- **Cancelar una orden**: `Stop-RemotePublish -Server deployments-76 -RunId <runId>` (`POST /api/cancel` con
  `{"runId": …}`). En cola, la quita. En marcha, la aborta: deja la marca `cancel\<runId>` y para los procesos que
  lanzó la publicación (MSBuild, git, nuget, robocopy…), nunca la tarea. La publicación se detiene en lo que hacía o
  en el siguiente cambio de fase, con el site intacto, porque construye en `<site>_releasing`. Durante el cambio de
  versión del site (`publish-swap.lock`, del pool parado al pool arrancado) no se corta: responde 409 `swapping`. Un
  refresco de BD en marcha tampoco (`refused`): dejaría la base de datos a medias.
- **Vaciar la cola**: `Clear-RemoteQueue -Server deployments-76` cancela todo lo que espera, y con
  `-IncludeRunning` aborta también lo que corre (`POST /api/cancel` con `{"all": true, "includeRunning": true}`).
- **Cómo lo ve quien esperaba**: una orden sustituida o cancelada termina con `status: error` y
  `outcome: superseded|cancelled`. Así los clientes antiguos, que solo conocen `ok` y `error`, dejan de esperar; los
  nuevos la pintan en amarillo con su nombre (`RESULT: superseded …`), porque no es un fallo.
- **Las fases de cada publicación, con su duración**: el transcript escribe `[fase] <nombre>: mm:ss` al acabar cada
  una (preparación, checkout, nuget restore, msbuild, configuración del site, sello y manifiesto, cambio de versión,
  limpieza). Son también los puntos en los que se atiende una cancelación.
- En local, lo mismo con `Stop-DeployQueueItem -RunId` y `Clear-DeployQueue [-IncludeRunning]`.

## Refrescar la BD de un entorno de test

`Request-RemoteDbRefresh -Server deployments-76 -Environment devecoesp1`
(o `Request-DbRefresh` en la propia máquina) copia a la BD del entorno los datos
de la réplica de producción y la sanitiza: todo el correo de negocio pasa a
`-TestEmail` y las contraseñas a la de test. Sin `-Execute` es un **dry-run** que
inventaría réplica y destino (valida conexión y credenciales) y deja el plan de
tablas en el log; `-ShowLog` lo trae al terminar. Con `-Execute` lo aplica.

El publicador no refresca nada por sí mismo: orquesta el
`tools\db-refresh\Sync-TestDatabase.ps1` del propio repo del site, que es quien
sabe de esquema, exclusiones y sanitización (y se niega a refrescar sin ella).
Lo que resuelve el publicador (`Resolve-DbRefreshPlan`):

- **Destino**: la `centralcompresConnectionString` del `Web.config` del site
  publicado (siguiendo `configSource`). Nunca se escribe a mano.
- **Script**: el del checkout de origen del entorno (el que se publica).
- **Credenciales de la réplica**: `tools\db-refresh\replica.connection.json` del
  checkout o, si no está, `%ProgramData%\PublishToIIS\replica.connection.json`.
  Fuera de git: se copian una vez a mano en cada servidor.
- **Sites a parar**: el del entorno y cualquier otro del mismo servidor cuyo
  `Web.config` apunte a la misma BD, porque el refresco trunca tablas por debajo
  de todos ellos. Se vuelven a arrancar aunque el refresco falle, y se calientan.

**Dos carriles.** El refresco tiene su propia cola (`dbqueue\`), su drenador
(«Publish DbRefresh Drainer») y su tarea elevada («Publish DbRefresh», con dos horas
de límite): un refresco no frena ningún deploy, y los refrescos van de uno en uno
entre ellos. **El dry-run no pasa por ninguna cola**: no para pools ni escribe en la
BD, así que se ejecuta al momento (en remoto, en un proceso aparte que lanza el
endpoint; su log en `/api/log?runId=...`). `Install.ps1` registra esas dos tareas
con la misma identidad que sus parejas del carril de publicación, así que llegan con
cualquier `Update-PublishToIIS`; mientras no existan, los refrescos siguen yendo por
la cola de las publicaciones. `Get-DeployQueue` enseña los dos carriles y
`/api/log?lane=dbrefresh` el transcript del refresco.

Lo que coordina los dos carriles:

- **Candado por BD** (`%ProgramData%\PublishToIIS\dbrefresh-locks\`, vigente mientras
  viva el PID del refresco): no entran dos refrescos de la misma BD, y una publicación
  de un site cuya BD se está refrescando hace el swap pero **deja el pool parado**; lo
  arranca el refresco al terminar, que quita el candado antes de arrancar los pools.
- **Copia fija de las herramientas**: el refresco no ejecuta el checkout compartido
  (una publicación puede cambiarlo de rama a mitad), sino `tools\db-refresh` y los
  `.sql` de su `config.json` extraídos del commit de HEAD con `git archive`. Si ese
  commit no trae la sanitización, no hay refresco.
- **Fallar rápido**: si la tarea no recoge la orden en un minuto (schtasks ignora el
  disparo de una tarea que aún está en marcha), se vuelve a disparar una vez y, si
  tampoco, la orden termina en error en vez de esperar al timeout.

Solo entornos de la lista blanca (nunca `prod`/`staging` ni ad hoc) y,
además, las guardas del script: servidor de destino en `allowedTargetServers` y
jamás la propia réplica. El buzón de la copia es `-TestEmail` o, sin él, el
`testEmail` del entorno en `environments.json` o el de `tools/db-refresh/config.json`
del repo (`testing@economitza.com`, el común de pruebas).

## Hotfix en caliente (iterar sin republicar)

`Publish` reconstruye el site entero y lo activa con un swap de carpetas: es lo
correcto para una entrega, pero cuesta minutos y una parada del app pool por cada
vuelta. Para afinar una vista, un js o un cálculo en un entorno de test está
`Invoke-Hotfix`, que aplica sobre el site VIVO solo lo que ha cambiado:

    Invoke-Hotfix -Environment dev-joaquim-local              # plan (dry-run)
    Invoke-Hotfix -Environment dev-joaquim-local -Execute     # aplicar
    Undo-Hotfix   -Environment dev-joaquim-local -Execute     # deshacer

El delta se calcula contra el commit que el site declara en su `deploy-info.json`
y, por defecto, contra el **árbol de trabajo** del origen: no hace falta commitear
cada prueba. Con `-Committed` se compara solo hasta HEAD.

Qué cuesta cada clase de fichero:

| Qué cambia | Qué pasa en IIS |
|---|---|
| `Content`, `Scripts`, imágenes | nada: la siguiente petición ya lo sirve |
| `Views\**\*.cshtml` | Razor recompila esa vista a demanda |
| `bin\*.dll`, `Global.asax` | ASP.NET **recicla el AppDomain** |

El reciclado no para el pool ni reinicia IIS, pero pierde el `sessionState`
InProc y la primera petición paga el JIT: por eso el nivel que exige compilar es
opt-in y hay un warm-up que se come ese arranque y lo mide.

    Invoke-Hotfix -Environment dev-joaquim-local -IncludeBuild -Execute

`-IncludeBuild` compila con `msbuild /t:Build` (incremental, sobre el `bin` del
proyecto), restaura paquetes solo si el delta toca `packages.config` y lleva al
site únicamente los ensamblados cuyo contenido difiere. La compilación va antes
de tocar el site: si MSBuild falla, el site se queda como estaba.

Cuenta con que `numRecompilesBeforeAppRestart` vale 15: a la decimosexta vista
recompilada sin republicar, ASP.NET recicla igualmente. El hotfix lleva la cuenta
y avisa al acercarse.

Lo que el hotfix **no** hace, a propósito:

- no toca la configuración del entorno (`Web.config`, `connections.config`,
  `log4net.config`), igual que `Publish`;
- no borra del site lo que desaparece del origen salvo con `-IncludeRemovals`;
- no toca el árbol de trabajo del origen: ni checkout, ni fetch, ni pull;
- no eleva: escribe con la cuenta actual, y lo comprueba antes de empezar;
- no aplica nada si hay ficheros que no sabe clasificar, en vez de dar por
  aplicado un parche incompleto.

Cada aplicación deja copia de lo sustituido en `<site>_hotfixes\<sello>\` con su
manifiesto, y si algo falla a mitad repone lo ya copiado. El sello del site queda
marcado `dirty` con la lista de ficheros: `branch` y `commit` siguen diciendo qué
dejó el último swap, así que **un site parcheado se reconoce leyendo
`deploy-info.json`**. El siguiente `Publish` barre el parche, porque activa una
carpeta nueva.

Estructura relevante:

- `src/` : implementación del módulo
- `tools/` : runner y registrador de la tarea elevada 'Publish Local'
- `config/environments.json` : fichero central con `origin` y `destination` por entorno
- `config/config.ps1` : loader `Get-PublishConfig`
- `tests/` : pruebas Pester
- `build/pack.ps1` : empaquetador simple

Integración en solución .NET Framework:

- Opción simple: añadir la carpeta del repo (o `src`/`config`) como `Existing Item` en la solución y marcar scripts a copiar al output (`Copy to Output Directory`).
- Opción escalable: generar un `.nupkg` y referenciarlo desde la solución CI/CD.

## Notas para agentes

- The "publicador" (PowerShell module to publish .NET apps to IIS with safe swap, used on test environments and similar) lives at `C:\Users\joaquimms\Documents\git\PublishToIIS`. You maintain it occasionally on request: Pester tests in `tests/`, work on branch `claude-mantaining`, commit-push directly. Key behavior: by default it PRESERVES the server's web.config; `-OverrideWebconfig` publishes the repo's one (server copy kept as `web.config.previous`). **Gotcha: `Import-Module PublishToIIS` carga una copia VIEJA (mayo, v0.0, sin `-EnvironmentFile`) que hay en `Documents\PowerShell\Modules\PublishToIIS`; importar SIEMPRE el del repo por ruta: `Import-Module C:\Users\joaquimms\Documents\git\PublishToIIS\PublishToIIS.psd1 -Force` (la tarea «Publish Local» ya ejecuta el del repo vía `tools\Run-PublishOrder.ps1`). Y `deploy-info.json` llega con BOM: `Invoke-RestMethod` lo parsea a vacío; leer `Content` y `TrimStart([char]0xFEFF)` antes de `ConvertFrom-Json`. El entorno `dev-joaquim-local` (esp.emkt.test) tiene como `origin` el WORKTREE BASE de Joaquim y hace `git checkout <rama>` ahí: NUNCA publicar con él una rama que no sea la suya — para publicar una rama propia en esp.emkt.test se usa un entorno ad hoc con el mismo `destination`/`appPool`/`siteUrl` y `origin` = el worktree efímero (hecho el 03/09 con `rebranding-experimental-esp`).** **Entornos ad hoc para worktrees efímeros (v0.4.7): los worktrees efímeros NO se dan de alta en `config\environments.json`** (la config central es solo para entornos estables) — se publica con `Request-Publish -EnvironmentFile <worktree>\.publish-env.json -Branch X -Execute`, donde el json tiene la forma de una entrada de environments.json más su `name` y vive en la raíz del worktree; la definición viaja dentro de la orden y la tarea elevada la valida (sin colisión con la config central, nunca prod/staging). **v0.5.0 (03/09, diseño acordado con Joaquim): (a) aprovisionamiento desde plantilla** — una entrada de `environments.json` con `templateSite` (site IIS del mismo servidor) hace que el primer `Publish` cree carpeta, app pool y site (llamados como el entorno), bindings 80/443 para el host de `siteUrl` con el certificado de la plantilla, y siembre `Web.config` + `connections.config` desde ella; `databaseMap` (`{"CCEspana":"CCEspana_esp3"}`) apunta las cadenas sembradas a su BD. Sin `templateSite`, un destino inexistente falla como siempre (aprovisionar es intención declarada, no efecto de una ruta mal escrita). Es `Initialize-IisSite`, la misma función que usa `tools\New-LocalIisSite.ps1`. **(b) `connections.config` del site se preserva en el swap** como el web.config (está gitignored en central-de-compres: antes cada publish arrastraba el del origen del 76 a todos los deveco → misma BD para todos). **(c) update remoto**: `Request-RemoteUpdate -Server deployments-76` (`POST /api/update`, orden `kind=update` por la misma cola FIFO que los publish; la tarea elevada hace `Update-PublishToIIS` y reinicia «Publish Endpoint»; `GET /api/version` / `Get-RemoteDeployVersion` dicen qué versión corre). **Gotcha de arranque: el 76 aún corre una versión sin `/api/update` — la primera actualización a 0.5.0 es por RDP** (`Update-PublishToIIS` + reiniciar la tarea «Publish Endpoint»); desde entonces, sin RDP. **Pendiente para devecoesp3** (entrada ya en environments.json con `templateSite: devecoesp1`): confirmar que el site IIS de devecoesp1 en el 76 se llama así (si no, corregir el campo), decidir su BD (sin `databaseMap` hereda la de devecoesp1) y el DNS lo crea Joaquim en AWS. `Import-PowerShellDataFile` NO existe en el PS 5.1 de esta máquina: la versión del manifiesto se lee por regex. **v0.7.0: `Request-Publish` ENCOLA en la cola FIFO en vez de escribir `publish-order.json`**, que era una ranura ÚNICA donde dos sesiones publicando a la vez se pisaban la orden — una se perdía en silencio y su llamador se quedaba esperando el resultado de la otra (pasó publicando `si-2558-esp1` mientras otra sesión publicaba en `economitza_espana`). Se invoca igual que siempre: **en local NO hace falta HTTP**, la cola es un directorio y el endpoint (`127.0.0.1:8770`) queda como la puerta para quien llama desde fuera. `-Direct` conserva el camino viejo y es el que usa el drenador (que YA es la cola) y el respaldo si la máquina no tiene la tarea drenadora. Los entornos ad hoc de worktree efímero viajan ya por las tres vías (`Add-DeployQueueItem -EnvironmentFile/-EnvironmentDef`, `environmentDef` en `POST /api/publish`, `Request-RemotePublish -EnvironmentFile`). **Gotcha al actualizar el módulo**: «Publish Local» y el drenador lo importan en cada ejecución y se enteran solos, pero «Publish Endpoint» es un proceso largo y hay que **reiniciar su tarea** para que la puerta HTTP cargue el código nuevo.
- **Refrescar la BD de un deveco* (PublishToIIS 0.8.0, 28/09/2026)**:
  `Request-RemoteDbRefresh -Server deployments-76 -Environment <env>`
  es el dry-run (valida réplica y destino, `-ShowLog` trae el plan de tablas); `-Execute` lo aplica.
  Lo mismo desde el dashboard (0.13.5): botón **Refrescar BD** de cada entorno con endpoint que no
  sea una API; enseña el plan (BD, servidor y sites que la comparten) y pide confirmación antes del
  refresco de verdad. El destino sale del `Web.config` del site y la lógica es la de `tools\db-refresh` del repo:
  el publicador solo la orquesta. **Desde la 0.9.0 el refresco tiene carril propio** (cola
  `dbqueue\`, tareas «Publish DbRefresh» y su drenador, registradas por `Install.ps1`): no
  bloquea deploys; el dry-run no pasa por ninguna cola; un candado por BD deja parado el pool
  de un site que se publique mientras se refresca su BD; y una orden que la tarea no recoge
  falla al minuto en vez de bloquear la cola (lo que pasó el 28/09: dos horas). **Medido el 28/09**: los `devecoesp*` NO tienen BD propia —
  `devecoesp1`, `devecoesp`, `devecoesp2` y `devecoesp4` apuntan todos a `CCEspana` en
  `172.31.0.244`, así que refrescar uno refresca los cuatro (los de Marc y Joan incluidos) y el
  refresco los para a todos. Ese servidor no está en `allowedTargetServers` del `config.json` de
  `db-refresh`: declararlo servidor de test es decisión de Joaquim, no se añade por iniciativa propia.
- **Sustituir, cancelar y vaciar la cola (0.19.0)**: ver su sección. Gotchas: (a) la orden en marcha sigue en
  `queue\` hasta acabar, y la distingue su `results\<runId>.json` en `running` (`Test-DeployRunning`); (b) el aborto
  busca la tarea por la línea de órdenes (`Run-PublishOrder.ps1`, con `-Lane dbrefresh` el refresco) y para solo sus
  descendientes, sin su `conhost`; la tarea escribe el resultado como `cancelled` porque ve la marca
  `cancel\<runId>`; (c) la orden en curso la conoce la publicación por `PUBLISHTOIIS_RUNID`: fuera de una orden,
  `Start-PublishPhase` solo cronometra; (d) los clientes viejos ven una orden sustituida como `error` y paran: no
  se rompe nada al actualizar solo el servidor.
- **Hotfix en caliente (PublishToIIS 0.6.0, 19/09/2026)**: para ITERAR en un entorno de
  test no se republica — `Invoke-Hotfix -Environment <env> [-Execute]` copia sobre el site
  vivo solo el delta contra el commit de su `deploy-info.json` (dry-run por defecto; el
  delta sale del ÁRBOL DE TRABAJO, así que no obliga a commitear cada prueba). Vistas,
  CSS y JS no reciclan nada y tardan segundos; `-IncludeBuild` lleva también lo que exige
  compilar y eso SÍ recicla el AppDomain (sesiones InProc perdidas + warm-up, que el
  propio hotfix paga y mide). `Undo-Hotfix` repone la copia de `<site>_hotfixes\`.
  **Gotchas medidos el 19/09**: (a) el sello queda `dirty` con la lista de ficheros —
  antes de diagnosticar nada raro en un deveco, mirar si está parcheado; (b) un publish
  concurrente se lleva el parche por delante (el swap activa una carpeta nueva) y eso es
  lo correcto, no un fallo; (c) el warm-up de `esp.emkt.test` entra por **http**: ese site
  renegocia la conexión TLS y `HttpWebRequest` no lo soporta aunque `curl` sí.
- **Versión por push (para módulos versionados; estrenada en PublishToIIS):** cada push **incrementa en 1 el tercer dígito** (patch) de la versión — la versión es, de facto, un contador de push. Con salto de `-Minor`/`-Major` se sube ese nivel y se reinician los de abajo, y a partir de ahí se sigue sumando patch por push. En PublishToIIS lo hace `tools\Push-Release.ps1` (sube el `ModuleVersion` del `.psd1`, commitea `chore(release): vX.Y.Z` y pushea en un paso; `-Minor`/`-Major`/`-DryRun`): **los push de ese repo van por ese helper**. La versión vigente la dice el `ModuleVersion` del `.psd1` (0.4.6 el 02/09/2026). Gotcha tras un pull/push del módulo: «Publish Endpoint» (listener) y «Publish Dashboard» (pythonw) son procesos largos y siguen con el código viejo hasta reiniciar sus tareas (`Stop-/Start-ScheduledTask`); el drenador y «Publish Local» importan el módulo en cada ejecución y se actualizan solos. Lo mismo aplica al servidor 76 tras el pull.
- **Entornos `aspnetcore` (0.12.0)**: lo que cambia frente al e-market está en
  `Resolve-PublishKind`, `Get-SiteConfigFiles`, `Get-RuntimeFolders` y `Protect-SiteSettings`.
  `seedAppSettings` y `databaseMap` solo se aplican al **sembrar** (primer publish de un site
  nuevo): después la configuración es del servidor y se edita allí. Sin SDK en el servidor el
  publish falla al empezar con «no tiene ningún SDK» (el Hosting Bundle solo trae el runtime);
  si falla el restore de EconomitzaDB, falta `E:\git\NuGet.Config` o su token ha caducado
  (`tools\Install-AspNetCorePrereqs.ps1`). Un aspnetcore no se hotfixea: se republica.
  **El renombrado de la API (SI-2663, MR !126)** movió el proyecto a `CentralCompres.Api\`: el `origin` de
  cada API apunta a la carpeta de su rama, así que una API que pasa a ramas de después del renombrado cambia
  su `origin` (devecoandapi1 desde el 22/10/2026, devecoesp1api desde el 28/10/2026) y una rama de antes publicada ahí falla con «No .csproj
  found». El nombre nuevo de la DLL llega solo: `processPath` y `arguments` del `<aspNetCore>` salen del
  build (`Get-AspNetCoreWebConfigMerge`).
- **El clon de la API del 76 (`E:\git\central-compres-api`) va por SSH desde el 13/11/2026**, con la clave de `jmascarell` del usuario de la tarea. Antes iba por HTTPS con el token en `http.extraHeader` (lo que deja `tools\Install-AspNetCorePrereqs.ps1`), y al dejar de valer el token la publicación falló con `could not read Username for 'https://git.rcassociats.com'`. Si vuelve a fallar el `fetch`, comprobar en el 76 `ssh -T git@git.rcassociats.com` (tiene que saludar) y que no haya quedado una `http.extraHeader` en el clon. Pendiente: sustituir la clave personal por una deploy key de solo lectura de los proyectos.
- **`nuget restore` y checkout del servidor**: Desde la v0.5.3 del publicador (14/09/2026, `Restore-NuGetPackages`), `Publish` hace `nuget restore` del proyecto antes de MSBuild (nuget.exe del PATH, de `%ProgramData%\PublishToIIS` o descargado de dist.nuget.org), así que el 76 ya compila ramas que estrenan paquetes (MailKit de SI-2498). Y desde la v0.5.4 (mismo día) el checkout del servidor se REPONE a `origin/<rama>` con `git checkout -B`: antes un `pull --ff-only` fallaba con código 128 tras un rebase + push forzado de la rama (pasó con `main_SI-2504` el 14/09) y la publicación no arrancaba.
- **Subaplicaciones (0.15.0)**: un site mvc publica también las aplicaciones IIS que su repo declara en
  `tools/deploy/iis-subapps.json` (la `/cocina` .NET 10 del e-market), en la misma orden: `dotnet publish`
  en `<releasing>\<ruta>` antes del sello y del manifiesto, sus variables escritas en el `<aspNetCore>` de
  su `web.config` (`{appSetting:Clave}` sale del `web.config` final del site; `{dataDir}` es
  `<site>_data\<ruta>`, fuera del swap, con escritura para su grupo), su grupo `<pool del site>-<ruta>`
  parado antes del swap y arrancado después y, si faltan, el grupo (sin código administrado, perfil
  cargado) y la aplicación. Una rama sin el fichero se publica como siempre. Exige el AspNetCoreModuleV2
  del Hosting Bundle (si no, la publicación para antes de construir). El `web.config` del e-market se
  hereda en la subaplicación: lo que estorbe se quita en el de ella, no en el del site. `Invoke-Hotfix`
  no la lleva: un cambio de la subaplicación se republica.
- **`urlWeb` del e-market = host del site (mvc)**: al publicar, el `appSettings/urlWeb` del web.config
  conservado pasa a ser el host de `siteUrl`/`hostName` del entorno (`Set-WebConfigSiteHost`). Con él
  arma el e-market los enlaces de sus correos («Ver pedido», «Gestionar entregas»); los sites de prueba
  sembrados desde la plantilla se quedaban en `localhost:56006`. Solo cambia una clave que ya exista.
- **Diagnóstico de un site remoto sin RDP (0.14.0)**: `Get-RemoteSiteConfig -Server deployments-76 -Environment <env>`
  (`GET /api/config`: `appSettings`, cadenas de conexión y el texto de cada `*.config`/`appsettings*.json` de la
  raíz, con contraseñas, claves y tokens como `***`, más el `deploy-info.json`); `Get-RemoteSiteFiles [-Path bin]
  [-NoHash] [-All]` (`GET /api/files`: cada fichero con tamaño, fecha y sha256 calculado en el servidor);
  `Get-RemoteSiteFile -Path <ruta> [-OutFile]` (`GET /api/file`: un fichero de hasta 25 MB; la configuración llega
  como texto tapado, nunca tal cual), y `Test-RemoteSiteManifest`, que compara el `deploy-manifest.json` sellado al
  publicar con el site de ahora y lista lo `cambiado`, lo que `falta` y lo `nuevo` (hotfix, edición a mano, una DLL
  de menos). Leer no da nada que el token no diera ya (puede sobrescribir el site); los secretos se tapan para que no
  viajen al equipo que pregunta ni acaben en logs o en el contexto de un agente. Solo entornos de la lista blanca,
  solo dentro de su `destination`, sin `..` ni enlaces. Fuera del manifiesto y de la comparación queda lo que solo
  cambia en el site vivo: `Logs`, `Upload`, `App_Data`, `tmp`, `*.log` y los dos sellos. Un site publicado antes de
  la 0.14.0 no tiene manifiesto hasta que se republica.
- **`apiUrl`: la API que llama un e-market se declara en su entorno**: con `"apiUrl": "https://…"` en la
  entrada de `environments.json`, cada publicación fija `appSettings/UrlApiEconomitza` del web.config
  conservado (`Set-WebConfigApiUrl`). Sin el campo, el site sigue con la API que ya tuviera, que en un
  site sembrado es la de su plantilla el día que se sembró: devecoesp-audit llamaba así a una API
  anterior a la 2.1.0 mientras se auditaba una release. Solo cambia una clave que ya exista.
- **Entornos `kind: node` (0.17.0)**: una aplicación Node.js (escandallos en `deveco-rows`) detrás de IIS con el
  `AspNetCoreModuleV2` fuera de proceso, que arranca `node.exe` y le pasa el puerto en `ASPNETCORE_PORT`. El
  `origin` es la raíz del repo (no una carpeta de proyecto); se publica `git archive HEAD` de las rutas de
  `deploy\iis\publicar.txt` y el `web.config` del repo (`deploy\iis\web.config`) solo la primera vez: después se
  conserva el del site, con `processPath`, `arguments` y `hostingModel` del repo y la ruta de `node.exe`,
  `DATA_DIR` y `stdoutLogFile` puestos por el publicador en `<site>_data` (fuera del swap). Con `templateSite` el
  site se crea con su certificado, sin sembrar configuración de la plantilla. Lo propio del entorno (secretos)
  va en su parche XDT, sin `<location>`. Prerrequisitos, una vez por servidor y por RDP:
  `tools\Install-NodePrereqs.ps1` (Node.js LTS y el clon con un token fine-grained de GitHub de solo lectura). Un
  node no se hotfixea: se republica. Gotcha: `Join-Path` falla si la unidad no existe en la máquina que calcula
  la ruta (las pruebas con `E:\` en el 34); las rutas del servidor se arman con `[IO.Path]::Combine`.
- **Parches del web.config por entorno (0.16.0)**: lo que un entorno necesita en su web.config y el publicador no
  conoce va en un parche XDT: `config\webconfig\<entorno>.xdt` de este repo (se aplica sea cual sea la rama; para
  añadir una clave, el par `Remove` + `Insert` con `Match(key)`, que deja una sola aunque se repita) y, si la rama lo
  trae, `tools\deploy\webconfig\<entorno>.xdt` del repo publicado. Los valores secretos van como `{secreto:Nombre}` y
  salen del almacén del servidor: `ssh … 'cat secreto' | Set-RemotePublishSecret -Server deployments-76 -Environment
  <entorno> -Name <Nombre>` (el valor no pasa por la consola ni vuelve en la respuesta) y
  `Get-RemotePublishSecretNames` para ver los nombres. **Antes de subir un parche que pide un secreto, el secreto**:
  si falta, todas las publicaciones de ese entorno se paran con «Faltan secretos». El log de la publicación enseña las
  líneas que cambian, con los valores de claves secretas tapados. **En una API (`aspnetcore`) el parche se aplica
  igual**, al `web.config` conservado: como sus `appsettings*.json` también se conservan, una clave nueva que pida la
  rama (`Kitchen:ProductStructure` de SI-2729) va como `<environmentVariable>` del `<aspNetCore>`, dentro de
  `<location path="." xdt:Locator="Match(path)">` (ejemplo: `config\webconfig\deveco-experimental-and-api.xdt`).
- **Una carpeta de site con un fichero abierto por otro proceso no se puede renombrar (0.16.3)**: Windows lo
  impide aunque el fichero se haya abierto compartido, incluso para borrar, y el `Rename-Item` del swap falla con «Access to the path
  '<site>' is denied». Desde el 26/10/2026 el agente de CloudWatch del 76 lee
  `Logs\central-de-compres-integracio*.log` DENTRO de la carpeta de las API de test, así que en ellas el rename
  falla siempre; a la web no le pasa (su log4net escribe fuera del site). `Invoke-SiteSwap` reintenta el rename
  (5 × 2 s: cubre el w3wp que aún sale con el grupo ya `Stopped`) y, si no, hace el **cambiazo por espejo**: copia
  de la versión actual en `<site>_previous` sin las carpetas de ejecución; `robocopy /MIR /IS /IT /IM` de `_releasing`
  sin la configuración del site (`Get-SiteConfigFiles`) ni `Logs`/`Upload` (`Get-RuntimeFolders`), y la
  configuración la última, desde `_releasing`, que es la del site con lo que viaja con el build (si se dejara la
  del site, se quedarían el `processPath` y el `<runtime>` viejos). Queda lo mismo que con el rename y el rollback
  funciona en los dos caminos; el transcript dice «Swap por rename» o «Cambiazo por ESPEJO» y por qué. Gotchas
  de robocopy medidos: `/XD` y `/XF` con el nombre a secas excluyen a cualquier profundidad, y con solo la ruta del
  origen `/MIR` purga la del destino (van con la ruta completa en los dos lados, `Get-RobocopyRootExclusions`);
  y lo que robocopy da por igual no lo copia: con el mismo tamaño y la misma fecha de escritura hace falta `/IS`, y
  si además la fecha de cambio difiere (lo que deja `dotnet publish`, que conserva la de escritura) es «modificado»
  y hace falta `/IM`, que solo existe en los robocopy modernos (`Get-RobocopyIncludeAll` lo detecta).
- **Con el remoto caído, `"sinFetch": true` en la orden** publica la rama local tal como está: sin `git fetch` ni checkout, y solo si el repo ya está en esa rama (`Assert-SinFetchBranch`; si está en otra, falla sin tocar git). Sin la opción, una orden con el remoto caído falla en el fetch, y con el remoto de vuelta repondría la rama local a la punta de origin (abajo). Sirve para probar en el IIS local lo commiteado en local mientras GitLab no responde.
- **Publicar por rama desde un worktree de trabajo lo deja en la punta de origin**: el `checkout -B` también corre cuando el origen es un worktree local (entorno ad hoc o `environmentDef` de la orden), y los commits sin pushear salían del árbol a mitad de trabajo. Desde la v0.13.2 se guardan antes en `refs/publish-backup/<rama>/<fecha>` y el transcript lo avisa con el comando para recuperarlos; aun así, **se pushea antes de publicar**.
