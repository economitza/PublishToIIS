# Dot-source the config module
$configPath = Join-Path $PSScriptRoot '..\config\config.ps1'
if (Test-Path $configPath) {
    . $configPath
}

function Grant-RuntimeFolderWrite {
    <#
    .SYNOPSIS
        Crea las carpetas de ejecucion del site y les da escritura al proceso de IIS.
    .DESCRIPTION
        Se llama despues del swap. Sin esto, cada publicacion deja el site sin poder
        escribir en Upload\tmp y cualquier importacion falla con «Access to the path
        ... is denied», que es un sintoma que no apunta a la publicacion.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$SitePath,
        [string[]]$Folders = @('Upload', 'Upload\tmp')
    )

    foreach ($relativa in $Folders) {
        $ruta = Join-Path $SitePath $relativa
        if (-not (Test-Path $ruta)) {
            New-Item -ItemType Directory -Path $ruta -Force | Out-Null
        }
    }

    # IIS_IUSRS cubre a la identidad del grupo de aplicaciones sea cual sea su nombre.
    # El permiso se da en cada carpeta de primer nivel y lo heredan las de dentro.
    foreach ($primerNivel in @($Folders | ForEach-Object { ($_ -split '[\\/]')[0] } | Select-Object -Unique)) {
        $raiz = Join-Path $SitePath $primerNivel
        & icacls $raiz /grant 'IIS_IUSRS:(OI)(CI)M' /T | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "No se pudo dar escritura a IIS_IUSRS en $raiz (icacls $LASTEXITCODE): lo que la aplicacion escriba ahi fallara."
        } else {
            Write-Host "Runtime folder ready (write granted on $raiz)" -ForegroundColor Green
        }
    }
}

# ─── Tipos de proyecto ──────────────────────────────────────────────────────
# `kind` en la entrada del entorno: 'mvc' (por defecto: el e-market, MSBuild y la
# configuración del site en Web.config + connections.config) o 'aspnetcore' (la API:
# dotnet publish y la configuración del site en web.config + appsettings*.json) o 'node'
# (una aplicación Node.js, como escandallos: git archive de lo que pide el repo, IIS
# delante con el AspNetCoreModuleV2 fuera de proceso y la configuración en web.config).
# Todo lo que cambia entre los tipos se resuelve con estas funciones.

function Resolve-PublishKind {
    param($Kind)
    $k = if ($Kind) { ([string]$Kind).Trim().ToLowerInvariant() } else { 'mvc' }
    if ($k -notin @('mvc', 'aspnetcore', 'node')) { throw "kind '$Kind' no soportado: 'mvc' (por defecto), 'aspnetcore' o 'node'." }
    $k
}

function Get-SiteConfigFiles {
    <#
    .SYNOPSIS
        Ficheros de configuración que son del site y no del build: se siembran desde
        la plantilla al aprovisionar y se preservan en cada swap.
    .DESCRIPTION
        aspnetcore: web.config y los appsettings*.json de la raíz de -Path (los que
        tenga ese site; sin -Path, solo web.config). mvc: Web.config y connections.config.
        node: web.config (sus variables de entorno son la configuración de la aplicación).
    #>
    param([Parameter(Mandatory)][string]$Kind, [string]$Path)
    if ((Resolve-PublishKind $Kind) -eq 'node') { return @('web.config') }
    if ((Resolve-PublishKind $Kind) -eq 'aspnetcore') {
        $files = @('web.config')
        if ($Path -and (Test-Path $Path)) {
            $files += @(Get-ChildItem -Path $Path -Filter 'appsettings*.json' -File | Sort-Object Name | ForEach-Object { $_.Name })
        }
        return $files
    }
    @('Web.config', 'connections.config')
}

function Get-RuntimeFolders {
    # Carpetas donde escribe la aplicación en ejecución (IIS_IUSRS con modificación).
    # La API escribe el log de Serilog en Logs\ y el PDF de los pedidos en Upload\pdf
    # antes de subirlo a S3 (UploadsFiles de su appsettings).
    # Una aplicación node escribe fuera del site, en su carpeta de datos (Get-NodeDataDir).
    param([Parameter(Mandatory)][string]$Kind)
    $k = Resolve-PublishKind $Kind
    if ($k -eq 'node') { return @() }
    if ($k -eq 'aspnetcore') { return @('Logs', 'Upload', 'Upload\pdf', 'Upload\tmp') }
    @('Upload', 'Upload\tmp')
}

# ─── Subaplicaciones ────────────────────────────────────────────────────────
# Un site mvc puede llevar dentro aplicaciones IIS de .NET moderno (la /cocina de .NET 10 dentro
# del e-market). Las declara el repo que se publica en tools/deploy/iis-subapps.json, y viajan en la
# misma publicación: se compilan dentro de la carpeta del site, entran en su sello y en su manifiesto
# y se activan con el mismo swap. Cada una tiene su grupo de aplicaciones, sin código administrado:
# un proceso de IIS no puede cargar .NET Framework y .NET moderno a la vez.

function Get-SubApplications {
    <#
    .SYNOPSIS
        Las subaplicaciones que declara el repo (tools/deploy/iis-subapps.json); ninguna si no hay fichero.
    .DESCRIPTION
        Cada una: Path (la carpeta y la ruta en IIS, «cocina»), Project (el .csproj, resuelto desde la raíz
        del repo) y EnvironmentVariables (las del web.config de la subaplicación, con los marcadores de
        Resolve-SubAppValue sin resolver).
    #>
    param([Parameter(Mandatory)][string]$RepoRoot)
    $file = Join-Path $RepoRoot 'tools\deploy\iis-subapps.json'
    if (-not (Test-Path $file)) { return @() }
    try { $doc = [IO.File]::ReadAllText($file) | ConvertFrom-Json }
    catch { throw "No se puede leer $file como JSON: $($_.Exception.Message)" }
    @(foreach ($app in @($doc.subApplications)) {
        $path = ([string]$app.path).Trim('/', '\')
        if ($path -notmatch '^[A-Za-z0-9_-]+$') {
            throw "iis-subapps.json: la ruta '$($app.path)' tiene que ser una sola carpeta (letras, cifras, - y _)."
        }
        $project = Join-Path $RepoRoot ([string]$app.project)
        if (-not $app.project -or -not (Test-Path $project -PathType Leaf)) {
            throw "iis-subapps.json: /$path apunta a un proyecto que no existe en el repo: '$($app.project)'."
        }
        $vars = [ordered]@{}
        if ($app.environmentVariables) {
            foreach ($p in $app.environmentVariables.PSObject.Properties) { $vars[$p.Name] = [string]$p.Value }
        }
        [pscustomobject]@{ Path = $path; Project = $project; EnvironmentVariables = $vars }
    })
}

function Get-SubAppDataDir {
    # Carpeta de datos de una subaplicación (sus claves de Data Protection), al lado del site y fuera
    # del swap: si viviera dentro, cada publicación la estrenaría y las sesiones abiertas se perderían.
    param([Parameter(Mandatory)][string]$Destination, [Parameter(Mandatory)][string]$Path)
    # [IO.Path] y no Join-Path: en PowerShell 5.1 Join-Path exige que la unidad exista.
    $site = $Destination.TrimEnd('\')
    [IO.Path]::Combine([IO.Path]::GetDirectoryName($site), ("{0}_data" -f [IO.Path]::GetFileName($site)), $Path)
}

function Get-WebConfigAppSetting {
    param([Parameter(Mandatory)][string]$WebConfigPath, [Parameter(Mandatory)][string]$Key)
    if (-not (Test-Path $WebConfigPath)) { return $null }
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load($WebConfigPath)
    $nodo = $xml.SelectSingleNode("/configuration/appSettings/add[@key='$Key']")
    if ($nodo) { $nodo.GetAttribute('value') } else { $null }
}

function Resolve-SubAppValue {
    <#
    .SYNOPSIS
        El valor de una variable de una subaplicación, con sus marcadores resueltos.
    .DESCRIPTION
        {appSetting:Clave} es el appSetting del web.config del site que se publica (la API que llama el
        e-market, UrlApiEconomitza: la subaplicación sigue al site sin configuración propia en el
        servidor) y {dataDir} su carpeta de datos (Get-SubAppDataDir). Un appSetting que el site no
        tiene es un error: una subaplicación sin su API no arranca, y mejor que falle la publicación.
    #>
    param([Parameter(Mandatory)][string]$Value, [Parameter(Mandatory)][string]$SiteWebConfig, [Parameter(Mandatory)][string]$DataDir)
    $resolved = $Value.Replace('{dataDir}', $DataDir)
    foreach ($m in [regex]::Matches($resolved, '\{appSetting:([^}]+)\}')) {
        $setting = Get-WebConfigAppSetting -WebConfigPath $SiteWebConfig -Key $m.Groups[1].Value
        if ([string]::IsNullOrEmpty($setting)) {
            throw "La subaplicación necesita el appSetting '$($m.Groups[1].Value)' del web.config del site, y no lo tiene."
        }
        $resolved = $resolved.Replace($m.Value, $setting)
    }
    $resolved
}

function Set-AspNetCoreEnvironmentVariables {
    # Las variables de entorno de <aspNetCore> del web.config de una aplicación ASP.NET Core publicada:
    # las que ya tenga con ese nombre se sustituyen y el resto se conserva.
    param([Parameter(Mandatory)][string]$WebConfigPath, [Parameter(Mandatory)][System.Collections.IDictionary]$Variables)
    $xml = New-Object System.Xml.XmlDocument
    $xml.PreserveWhitespace = $true
    $xml.Load($WebConfigPath)
    $core = $xml.SelectSingleNode('//system.webServer/aspNetCore')
    if (-not $core) { throw "$WebConfigPath no tiene <aspNetCore>: no es el web.config de una aplicación ASP.NET Core publicada." }
    $vars = $core.SelectSingleNode('environmentVariables')
    if (-not $vars) { $vars = $core.AppendChild($xml.CreateElement('environmentVariables')) }
    foreach ($name in $Variables.Keys) {
        $node = @($vars.SelectNodes('environmentVariable') | Where-Object { $_.GetAttribute('name') -eq $name })[0]
        if (-not $node) {
            $node = $vars.AppendChild($xml.CreateElement('environmentVariable'))
            $node.SetAttribute('name', $name)
        }
        $node.SetAttribute('value', [string]$Variables[$name])
    }
    $xml.Save($WebConfigPath)
}

# ─── Aplicaciones node ──────────────────────────────────────────────────────
# IIS no aloja Node: el AspNetCoreModuleV2 (del Hosting Bundle que ya sirve la API) arranca
# node.exe fuera de proceso, le pasa el puerto en ASPNETCORE_PORT, le reenvía las peticiones y
# lo reinicia si cae. Sin módulos nuevos en IIS (HttpPlatformHandler, iisnode) ni servicios de
# Windows aparte. El repo trae su web.config en deploy\iis\web.config y, si quiere publicar
# solo una parte, la lista de rutas (pathspecs de git) en deploy\iis\publicar.txt.

function Get-NodeExe {
    # node.exe del PATH o de la instalación estándar; el web.config lleva la ruta absoluta
    # porque el proceso de IIS no tiene por qué ver el PATH del usuario que publica.
    $cmd = Get-Command node -ErrorAction SilentlyContinue
    $exe = if ($cmd) { $cmd.Source } else { Join-Path $env:ProgramFiles 'nodejs\node.exe' }
    if (-not (Test-Path $exe)) { throw 'node no encontrado: instala Node.js LTS en el servidor (C:\Program Files\nodejs) antes de publicar un entorno kind node.' }
    $exe
}

function Get-NodeDataDir {
    # Los datos de una aplicación node viven fuera del swap: <site>_data junto al site.
    param([Parameter(Mandatory)][string]$Destination)
    # [IO.Path] y no Join-Path, que exige que la unidad exista en la máquina que lo calcula
    $d = $Destination.TrimEnd('\')
    [IO.Path]::Combine([IO.Path]::GetDirectoryName($d), [IO.Path]::GetFileName($d) + '_data')
}

function Export-NodeApp {
    <#
    .SYNOPSIS
        node: lo commiteado del repo (HEAD) en -OutputDir, con su web.config en la raíz.
    .DESCRIPTION
        git archive, no una copia de la carpeta: nunca viajan .env, node_modules ni lo que no
        esté en git. Con deploy\iis\publicar.txt (una pathspec por línea, # comenta), solo eso;
        sin él, todo HEAD. Si package.json declara dependencies, npm ci --omit=dev.
    #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$OutputDir)
    $lista = Join-Path $RepoRoot 'deploy\iis\publicar.txt'
    $rutas = @()
    if (Test-Path $lista) {
        $rutas = @(Get-Content $lista -Encoding UTF8 | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') })
    }
    $zip = Join-Path ([IO.Path]::GetTempPath()) ('publish-node-' + [guid]::NewGuid().ToString('N') + '.zip')
    try {
        & git -C $RepoRoot archive --format=zip -o $zip HEAD @rutas
        if ($LASTEXITCODE) { throw "git archive falló (código $LASTEXITCODE) en $RepoRoot." }
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        if (-not (Test-Path $OutputDir)) { New-Item -ItemType Directory -Path $OutputDir | Out-Null }
        [IO.Compression.ZipFile]::ExtractToDirectory($zip, $OutputDir)
    }
    finally { Remove-Item $zip -Force -ErrorAction SilentlyContinue }

    $webConfigRepo = Join-Path $OutputDir 'deploy\iis\web.config'
    if (-not (Test-Path $webConfigRepo)) { throw "El repo no trae deploy\iis\web.config (o publicar.txt no lo incluye): es el que dice a IIS cómo arrancar la aplicación." }
    Copy-Item $webConfigRepo (Join-Path $OutputDir 'web.config') -Force

    $pkg = Join-Path $OutputDir 'package.json'
    if (Test-Path $pkg) {
        $deps = (Get-Content $pkg -Raw -Encoding UTF8 | ConvertFrom-Json).dependencies
        if ($deps -and @($deps.PSObject.Properties).Count) {
            $npm = Join-Path (Split-Path (Get-NodeExe) -Parent) 'npm.cmd'
            Push-Location $OutputDir
            try {
                & $npm ci --omit=dev --no-audit --no-fund
                if ($LASTEXITCODE) { throw "npm ci falló (código $LASTEXITCODE)." }
            }
            finally { Pop-Location }
        }
    }
}

function Set-NodeWebConfig {
    <#
    .SYNOPSIS
        node: el <aspNetCore> del web.config publicado arranca el node.exe de este servidor,
        con DATA_DIR y el log de consola en la carpeta de datos (fuera del swap).
    #>
    param(
        [Parameter(Mandatory)][string]$WebConfigPath,
        [Parameter(Mandatory)][string]$NodeExe,
        [Parameter(Mandatory)][string]$DataDir
    )
    $xml = New-Object System.Xml.XmlDocument
    $xml.PreserveWhitespace = $true
    $xml.Load($WebConfigPath)
    $core = $xml.SelectSingleNode('//system.webServer/aspNetCore')
    if (-not $core) { throw "$WebConfigPath no tiene <aspNetCore>: el web.config de una aplicación node lo necesita para que IIS la arranque." }
    $core.SetAttribute('processPath', $NodeExe)
    $core.SetAttribute('hostingModel', 'OutOfProcess')
    $core.SetAttribute('stdoutLogFile', [IO.Path]::Combine($DataDir, 'logs\node'))
    $xml.Save($WebConfigPath)
    Set-AspNetCoreEnvironmentVariables -WebConfigPath $WebConfigPath -Variables ([ordered]@{ DATA_DIR = $DataDir })
}

function Get-SubAppPoolName {
    # El grupo de una subaplicación: el del site con su ruta («devecoesp1-cocina»).
    param([Parameter(Mandatory)][string]$SitePoolName, [Parameter(Mandatory)][string]$Path)
    "$SitePoolName-$Path"
}

function Assert-AspNetCoreModule {
    # IIS sirve .NET moderno con el AspNetCoreModuleV2 del Hosting Bundle. Sin él, la aplicación
    # existiría en IIS y respondería 500.19 a todo: se para antes de tocar nada.
    $dll = Join-Path $env:ProgramFiles 'IIS\Asp.Net Core Module\V2\aspnetcorev2.dll'
    if (-not (Test-Path $dll)) {
        throw "Este servidor no tiene el módulo AspNetCoreModuleV2 de IIS: instala el Hosting Bundle de .NET antes de publicar un site con subaplicaciones."
    }
}

function Get-IisSiteNameByPath {
    # El nombre del site de IIS que sirve $Destination (por su ruta física, como Get-SiteAppPool).
    param([Parameter(Mandatory)][string]$Destination)
    Import-Module WebAdministration -ErrorAction Stop -WarningAction SilentlyContinue
    $ruta = [IO.Path]::GetFullPath($Destination).TrimEnd('\')
    $site = Get-ChildItem IIS:\Sites | Where-Object {
        $_.physicalPath -and ([IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables([string]$_.physicalPath)).TrimEnd('\') -ieq $ruta)
    } | Select-Object -First 1
    if (-not $site) { throw "Ningún site de IIS tiene la ruta física ${Destination}: una subaplicación necesita su site." }
    $site.Name
}

function Initialize-IisSubApplication {
    <#
    .SYNOPSIS
        Crea, si faltan, el grupo y la aplicación IIS de una subaplicación, y los deja como deben estar.
    .DESCRIPTION
        El grupo, sin código administrado y con el perfil de usuario cargado. La aplicación, en
        /<Path> del site, con la ruta física de su carpeta dentro de la del site (la misma en cada
        swap) y ese grupo. Devuelve lo que ha tenido que crear o corregir.
    #>
    param(
        [Parameter(Mandatory)][string]$SiteName,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$PhysicalPath,
        [Parameter(Mandatory)][string]$AppPoolName
    )
    Import-Module WebAdministration -ErrorAction Stop -WarningAction SilentlyContinue
    $actions = @()
    $poolPath = "IIS:\AppPools\$AppPoolName"
    if (-not (Test-Path $poolPath)) {
        New-WebAppPool -Name $AppPoolName | Out-Null
        $actions += "grupo $AppPoolName"
    }
    if ((Get-ItemProperty $poolPath -Name managedRuntimeVersion).Value -ne '') {
        Set-ItemProperty $poolPath -Name managedRuntimeVersion -Value ''
        $actions += "$AppPoolName sin código administrado"
    }
    if (-not (Get-ItemProperty $poolPath -Name processModel.loadUserProfile).Value) {
        Set-ItemProperty $poolPath -Name processModel.loadUserProfile -Value $true
        $actions += "$AppPoolName con perfil de usuario"
    }
    $app = Get-WebApplication -Site $SiteName -Name $Path
    if (-not $app) {
        New-WebApplication -Site $SiteName -Name $Path -PhysicalPath $PhysicalPath -ApplicationPool $AppPoolName | Out-Null
        $actions += "aplicación /$Path"
    }
    else {
        if ($app.applicationPool -ne $AppPoolName) {
            Set-ItemProperty "IIS:\Sites\$SiteName\$Path" -Name applicationPool -Value $AppPoolName
            $actions += "/$Path en $AppPoolName"
        }
        if ([IO.Path]::GetFullPath([string]$app.PhysicalPath).TrimEnd('\') -ine [IO.Path]::GetFullPath($PhysicalPath).TrimEnd('\')) {
            Set-ItemProperty "IIS:\Sites\$SiteName\$Path" -Name physicalPath -Value $PhysicalPath
            $actions += "/$Path en $PhysicalPath"
        }
    }
    $actions
}

function Get-DotNet {
    <#
    .SYNOPSIS
        Localiza dotnet y comprueba que tiene SDK: el Hosting Bundle de IIS solo trae
        el runtime, que sirve la API pero no la compila.
    #>
    $cmd = Get-Command dotnet -ErrorAction SilentlyContinue
    $exe = if ($cmd) { $cmd.Source } else { Join-Path $env:ProgramFiles 'dotnet\dotnet.exe' }
    if (-not (Test-Path $exe)) { throw 'dotnet no encontrado: instala el SDK de .NET que pida el proyecto.' }
    $sdks = @(& $exe --list-sdks 2>$null)
    if (-not $sdks) { throw "dotnet ($exe) no tiene ningún SDK instalado: el Hosting Bundle solo trae el runtime. Instala el SDK de .NET que pida el proyecto." }
    $exe
}

function Get-AspNetCoreWebConfigMerge {
    <#
    .SYNOPSIS
        aspnetcore: el web.config del servidor con lo que depende del build.
    .DESCRIPTION
        Del elemento <aspNetCore> son del build processPath, arguments y hostingModel
        (el ejecutable y cómo se aloja cambian con la versión de .NET o el nombre del
        ensamblado); el resto, incluidas las variables de entorno, es del servidor.
        También es del build lo que retira de IIS (<remove> en modules y handlers): sin
        quitar WebDAV, IIS responde 405 a PUT y DELETE antes de llegar a la aplicación.
        Se añade al del servidor si no lo tiene.
        Devuelve $null si alguno de los dos no tiene <aspNetCore>: entonces se copia
        el del servidor tal cual.
    #>
    param(
        [Parameter(Mandatory)][string]$ServerWebConfig,
        [Parameter(Mandatory)][string]$BuildWebConfig
    )
    $server = New-Object System.Xml.XmlDocument
    $build = New-Object System.Xml.XmlDocument
    $server.PreserveWhitespace = $true
    try {
        $server.Load($ServerWebConfig)
        $build.Load($BuildWebConfig)
    }
    catch { return $null }
    $serverNode = $server.SelectSingleNode('//system.webServer/aspNetCore')
    $buildNode = $build.SelectSingleNode('//system.webServer/aspNetCore')
    if (-not $serverNode -or -not $buildNode) { return $null }

    $changes = @()
    foreach ($attr in 'processPath', 'arguments', 'hostingModel') {
        $valor = $buildNode.GetAttribute($attr)
        if (-not $buildNode.HasAttribute($attr)) {
            if ($serverNode.HasAttribute($attr)) { $serverNode.RemoveAttribute($attr); $changes += $attr }
            continue
        }
        if ($serverNode.GetAttribute($attr) -ne $valor) {
            $serverNode.SetAttribute($attr, $valor)
            $changes += $attr
        }
    }

    $webServer = $serverNode.ParentNode
    foreach ($section in 'modules', 'handlers') {
        foreach ($remove in $build.SelectNodes("//system.webServer/$section/remove")) {
            $name = $remove.GetAttribute('name')
            if ($webServer.SelectSingleNode("$section/remove[@name='$name']")) { continue }
            $parent = $webServer.SelectSingleNode($section)
            if (-not $parent) { $parent = $webServer.PrependChild($server.CreateElement($section)) }
            $node = $server.CreateElement('remove')
            $node.SetAttribute('name', $name)
            [void]$parent.PrependChild($node)
            $changes += "$section/remove $name"
        }
    }
    [pscustomobject]@{ Document = $server; Changes = $changes }
}

function Protect-SiteSettings {
    <#
    .SYNOPSIS
        aspnetcore: la configuración del site (web.config y appsettings*.json de su raíz)
        gana a la del build.
    .DESCRIPTION
        Lo que el site no tiene se queda como venga del build. Del web.config, lo ligado
        al build viaja con el build (Get-AspNetCoreWebConfigMerge). Con -Override se
        publica la configuración del build y la del site queda al lado como
        <fichero>.previous. Devuelve los ficheros preservados.
    #>
    param(
        [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][string]$ReleasingDir,
        [switch]$Override,
        [string]$Kind = 'aspnetcore'
    )
    $preserved = @()
    foreach ($name in Get-SiteConfigFiles -Kind $Kind -Path $Destination) {
        $site = Join-Path $Destination $name
        if (-not (Test-Path $site)) { continue }
        $rel = Join-Path $ReleasingDir $name
        if ($Override) {
            Copy-Item $site "$rel.previous" -Force
            continue
        }
        $merge = if ($name -eq 'web.config' -and (Test-Path $rel)) { Get-AspNetCoreWebConfigMerge -ServerWebConfig $site -BuildWebConfig $rel }
        if ($merge) {
            $merge.Document.Save($rel)
            if ($merge.Changes) { Write-Host "web.config del servidor conservado; del build: $($merge.Changes -join ', ')" }
        }
        else { Copy-Item $site $rel -Force }
        $preserved += $name
    }
    $preserved
}

function Add-DeployInfoStaticRoute {
    <#
    .SYNOPSIS
        aspnetcore: que IIS sirva /deploy-info.json como fichero estático, sin pasar por la aplicación.
    .DESCRIPTION
        En el e-market el sello lo sirve IIS por ser un fichero del site; en una API todo va al
        ASP.NET Core Module, y solo las ramas que traen su DeployInfoController (el de main desde
        octubre de 2026) lo enseñaban. Con una <location> que deja a deploy-info.json en manos del
        StaticFileModule, cualquier rama publicada dice qué build sirve. Idempotente: devuelve
        $true solo si ha añadido la ruta.
    #>
    param([Parameter(Mandatory)][string]$WebConfigPath)
    if (-not (Test-Path $WebConfigPath)) { return $false }
    $xml = New-Object System.Xml.XmlDocument
    $xml.PreserveWhitespace = $true
    $xml.Load($WebConfigPath)
    if (-not $xml.DocumentElement -or $xml.DocumentElement.Name -ne 'configuration') { return $false }
    if ($xml.SelectSingleNode("/configuration/location[@path='deploy-info.json']")) { return $false }
    $fragmento = $xml.CreateDocumentFragment()
    $fragmento.InnerXml = '<location path="deploy-info.json"><system.webServer><handlers><clear />' +
        '<add name="StaticFile" path="*" verb="GET,HEAD" modules="StaticFileModule" resourceType="File" requireAccess="Read" />' +
        '</handlers></system.webServer></location>'
    [void]$xml.DocumentElement.AppendChild($fragmento)
    $xml.Save($WebConfigPath)
    $true
}

function Set-WebConfigSiteHost {
    <#
    .SYNOPSIS
        mvc: el appSetting urlWeb del web.config publicado pasa a ser el host del site.
    .DESCRIPTION
        El e-market arma con urlWeb los enlaces absolutos de sus correos («Ver pedido», «Gestionar
        entregas» del pedido al proveedor) y el logo de respaldo. En producción vale el host público;
        en los sites de prueba, sembrados desde una plantilla, se quedaba en localhost:56006 y los
        correos llevaban enlaces que solo abrían en el equipo que los mandaba, así que el flujo entero
        no se podía probar en un deveco. Solo toca una clave que ya exista; devuelve $true si la cambia.
    #>
    param(
        [Parameter(Mandatory)][string]$WebConfigPath,
        [Parameter(Mandatory)][string]$HostName
    )
    if (-not (Test-Path $WebConfigPath)) { return $false }
    $xml = New-Object System.Xml.XmlDocument
    $xml.PreserveWhitespace = $true
    $xml.Load($WebConfigPath)
    $nodo = $xml.SelectSingleNode("/configuration/appSettings/add[@key='urlWeb']")
    if (-not $nodo -or $nodo.GetAttribute('value') -eq $HostName) { return $false }
    $nodo.SetAttribute('value', $HostName)
    $xml.Save($WebConfigPath)
    $true
}

function Set-WebConfigApiUrl {
    <#
    .SYNOPSIS
        mvc: el appSetting UrlApiEconomitza del web.config publicado pasa a ser la API del entorno.
    .DESCRIPTION
        Qué API llama un site queda declarado en su entrada de environments.json (`apiUrl`) en vez de
        vivir solo en el web.config del servidor, que se conserva de publicación en publicación. Un
        site sembrado desde una plantilla heredaba su API para siempre: devecoesp-audit, clonado de
        devecoesp1 antes de que existiera devecoesp1api, seguía llamando a una API anterior a la 2.1.0
        mientras se auditaba la release. Solo toca una clave que ya exista; devuelve $true si la cambia.
    #>
    param(
        [Parameter(Mandatory)][string]$WebConfigPath,
        [Parameter(Mandatory)][ValidatePattern('^https?://')][string]$ApiUrl
    )
    if (-not (Test-Path $WebConfigPath)) { return $false }
    $xml = New-Object System.Xml.XmlDocument
    $xml.PreserveWhitespace = $true
    $xml.Load($WebConfigPath)
    $nodo = $xml.SelectSingleNode("/configuration/appSettings/add[@key='UrlApiEconomitza']")
    if (-not $nodo -or $nodo.GetAttribute('value') -eq $ApiUrl) { return $false }
    $nodo.SetAttribute('value', $ApiUrl)
    $xml.Save($WebConfigPath)
    $true
}

# ---------------------------------------------------------------------------------------------------------
# Parches del web.config por entorno (XDT) y secretos del servidor
# El web.config de un site se conserva de publicación en publicación; lo que un entorno necesita en él y el
# publicador no conoce (claves nuevas de una funcionalidad, por ejemplo) va en un parche XDT versionado en el
# repo que se publica: tools/deploy/webconfig/<entorno>.xdt. Los valores secretos no van en el parche: se
# escriben como {secreto:Nombre} y salen del almacén del servidor (ProgramData\PublishToIIS\secretos\<entorno>.json,
# cifrado con DPAPI de máquina), donde se guardan con Set-PublishSecret o, desde fuera, Set-RemotePublishSecret.
# ---------------------------------------------------------------------------------------------------------

function Get-XdtAssemblyPath {
    <#
    .SYNOPSIS
        Ruta de Microsoft.Web.XmlTransform.dll, el motor de las transformaciones XDT de Visual Studio.
    .DESCRIPTION
        Viene con las herramientas de compilación web del MSBuild de Visual Studio, las mismas con las que se
        publican los sites (<VS>\MSBuild\Microsoft\VisualStudio\v<NN>\Web\): se busca junto al MSBuild de Publish y,
        si no, en cualquier instalación de Visual Studio.
    #>
    $raices = New-Object System.Collections.Generic.List[string]
    try { $raices.Add((Split-Path (Split-Path (Split-Path (Get-MSBuild) -Parent) -Parent) -Parent)) } catch { }
    foreach ($pf in @($env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ }) {
        foreach ($version in @(Get-ChildItem (Join-Path $pf 'Microsoft Visual Studio') -Directory -ErrorAction SilentlyContinue)) {
            foreach ($edicion in @(Get-ChildItem $version.FullName -Directory -ErrorAction SilentlyContinue)) {
                $raices.Add((Join-Path $edicion.FullName 'MSBuild'))
            }
        }
    }
    foreach ($raiz in $raices) {
        $dll = Get-ChildItem (Join-Path $raiz 'Microsoft\VisualStudio') -Filter 'Microsoft.Web.XmlTransform.dll' -Recurse -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending | Select-Object -First 1
        if ($dll) { return $dll.FullName }
    }
    throw 'No encuentro Microsoft.Web.XmlTransform.dll: hacen falta las herramientas de compilación web de Visual Studio.'
}

function Get-PublishSecretsFile {
    param([Parameter(Mandatory)][string]$Environment, [string]$DataDir)
    if ($Environment -notmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$') { throw "Nombre de entorno no válido: '$Environment'" }
    Join-Path (Join-Path (Get-PublishDataDir -DataDir $DataDir) 'secretos') "$Environment.json"
}

function Read-PublishSecretsRaw {
    # nombre -> valor cifrado (base64 de DPAPI), tal como está en el fichero
    param([Parameter(Mandatory)][string]$File)
    $secretos = @{}
    if (Test-Path $File) {
        $json = (Get-Content $File -Raw -Encoding UTF8) | ConvertFrom-Json
        foreach ($p in $json.PSObject.Properties) { $secretos[$p.Name] = [string]$p.Value }
    }
    $secretos
}

function Initialize-DpapiType {
    if (-not ('System.Security.Cryptography.ProtectedData' -as [type])) { Add-Type -AssemblyName System.Security }
}

function Set-PublishSecret {
    <#
    .SYNOPSIS
        Guarda un secreto de un entorno en el almacén del servidor, cifrado con DPAPI de máquina.
    .DESCRIPTION
        Para los valores que el parche del web.config de un entorno pide como {secreto:Nombre}: no van en git ni en
        environments.json, y solo se descifran en este servidor. Solo entornos de la lista blanca (nunca prod ni
        staging). El valor no se devuelve ni se escribe en ningún log.
    .EXAMPLE
        $secreto | Set-PublishSecret -Environment devecoand1 -Name RowsTraspasoSecreto
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Environment,
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z][A-Za-z0-9_.-]{0,99}$')][string]$Name,
        [Parameter(Mandatory, ValueFromPipeline)][AllowEmptyString()][string]$Value,
        [string[]]$AllowedEnvironments,
        [string]$DataDir
    )
    process {
        if ($Environment -notin @(Get-AllowedEnvironments -AllowedEnvironments $AllowedEnvironments)) {
            throw "Entorno no permitido para secretos: '$Environment'"
        }
        $Value = $Value.Trim()
        if (-not $Value) { throw "El secreto '$Name' de '$Environment' llega vacío" }
        Initialize-DpapiType
        $fichero = Get-PublishSecretsFile -Environment $Environment -DataDir $DataDir
        $carpeta = Split-Path $fichero -Parent
        if (-not (Test-Path $carpeta)) {
            New-Item -ItemType Directory -Path $carpeta -Force | Out-Null
            # En el almacén del servidor (bajo ProgramData), la carpeta solo para SYSTEM, Administradores y la cuenta
            # que la crea (la del endpoint), sin heredar la lectura de Usuarios de ProgramData.
            if ($env:ProgramData -and $carpeta.StartsWith($env:ProgramData, [StringComparison]::OrdinalIgnoreCase)) {
                $yo = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
                & icacls $carpeta /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' "*${yo}:(OI)(CI)F" | Out-Null
            }
        }
        $secretos = Read-PublishSecretsRaw -File $fichero
        $cifrado = [System.Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($Value), $null,
            [System.Security.Cryptography.DataProtectionScope]::LocalMachine)
        $secretos[$Name] = [Convert]::ToBase64String($cifrado)
        ConvertTo-Json $secretos | Set-Content -Path $fichero -Encoding UTF8
        [pscustomobject]@{ environment = $Environment; name = $Name; stored = $true }
    }
}

function Get-PublishSecretNames {
    # Los nombres de los secretos guardados de un entorno (nunca los valores).
    param([Parameter(Mandatory)][string]$Environment, [string]$DataDir)
    @((Read-PublishSecretsRaw -File (Get-PublishSecretsFile -Environment $Environment -DataDir $DataDir)).Keys | Sort-Object)
}

function Resolve-PublishSecrets {
    <#
    .SYNOPSIS
        Sustituye cada {secreto:Nombre} del texto por el secreto guardado del entorno, escapado para XML.
    .DESCRIPTION
        Si falta alguno, para con el nombre y el comando para darlo de alta: un web.config con el marcador literal
        dejaría la funcionalidad rota sin avisar.
    #>
    param([Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][string]$Environment, [string]$DataDir)
    # Los comentarios XML se dejan tal cual: el de cabecera de un parche explica la sintaxis con un {secreto:Nombre}.
    $patron = '(<!--[\s\S]*?-->)|\{secreto:([A-Za-z][A-Za-z0-9_.-]{0,99})\}'
    if ($Text -notmatch '\{secreto:') { return $Text }
    Initialize-DpapiType
    $cifrados = Read-PublishSecretsRaw -File (Get-PublishSecretsFile -Environment $Environment -DataDir $DataDir)
    $faltan = New-Object System.Collections.Generic.List[string]
    $resuelto = [regex]::Replace($Text, $patron, {
        param($m)
        if ($m.Groups[1].Success) { return $m.Value }
        $nombre = $m.Groups[2].Value
        if (-not $cifrados.ContainsKey($nombre)) { $faltan.Add($nombre); return $m.Value }
        $claro = [Text.Encoding]::UTF8.GetString([System.Security.Cryptography.ProtectedData]::Unprotect(
            [Convert]::FromBase64String($cifrados[$nombre]), $null, [System.Security.Cryptography.DataProtectionScope]::LocalMachine))
        [System.Security.SecurityElement]::Escape($claro)
    })
    if ($faltan.Count) {
        throw ("Faltan secretos de '$Environment' para su parche del web.config: $(($faltan | Sort-Object -Unique) -join ', '). " +
            "Se dan de alta con Set-RemotePublishSecret -Server <servidor> -Environment $Environment -Name <nombre> (el valor por la tubería).")
    }
    $resuelto
}

function Get-WebConfigPatch {
    <#
    .SYNOPSIS
        Los parches XDT que tocan al web.config de un entorno, en el orden en que se aplican.
    .DESCRIPTION
        Primero el del propio entorno (config\webconfig\<entorno>.xdt de este repo): lo que el entorno lleva sea cual sea
        la rama que se publique, como el emisor del traspaso a rows. Después el de la rama (tools\deploy\webconfig\
        <entorno>.xdt del repo publicado), para lo que necesite una funcionalidad concreta.
    #>
    param([string]$RepoRoot, [string]$Environment, [string]$ConfigDir = (Join-Path $PSScriptRoot '..\config\webconfig'))
    if (-not $Environment) { return @() }
    $candidatos = @((Join-Path $ConfigDir "$Environment.xdt"))
    if ($RepoRoot) { $candidatos += Join-Path $RepoRoot "tools\deploy\webconfig\$Environment.xdt" }
    @($candidatos | Where-Object { Test-Path $_ } | ForEach-Object { (Resolve-Path $_).Path })
}

function Invoke-EnvironmentWebConfigPatch {
    <#
    .SYNOPSIS
        Aplica al web.config final del site, en orden, todos los parches XDT del entorno y lo dice en el log.
    .DESCRIPTION
        Los de config\webconfig\ de este repo y tools\deploy\webconfig\ del publicado, con los secretos del almacén del
        servidor: lo que su web.config tiene que llevar y el publicador no conoce. Vale para el e-market (appSettings) y
        para la API (variables de entorno del <aspNetCore>).
    #>
    param([Parameter(Mandatory)][string]$WebConfigPath, [string]$RepoRoot, [string]$Environment)
    foreach ($parche in @(Get-WebConfigPatch -RepoRoot $RepoRoot -Environment $Environment)) {
        $cambios = @(Invoke-WebConfigPatch -WebConfigPath $WebConfigPath -PatchPath $parche -Environment $Environment)
        Write-Host "web.config: parche $parche, $($cambios.Count) líneas cambiadas" -ForegroundColor Green
        foreach ($c in $cambios) { Write-Host "    $c" }
    }
}

function Invoke-WebConfigPatch {
    <#
    .SYNOPSIS
        Aplica al web.config final del site el parche XDT del entorno, con sus secretos, y devuelve lo que cambia.
    .DESCRIPTION
        Las líneas que entran (+) y salen (-), con el valor tapado en las claves que parecen secretas, para el log
        de la publicación. Si el parche no se puede aplicar, para: la publicación no llega al swap.
    #>
    param(
        [Parameter(Mandatory)][string]$WebConfigPath,
        [Parameter(Mandatory)][string]$PatchPath,
        [Parameter(Mandatory)][string]$Environment,
        [string]$DataDir
    )
    Add-Type -Path (Get-XdtAssemblyPath)
    $xdt = Resolve-PublishSecrets -Text ([IO.File]::ReadAllText($PatchPath)) -Environment $Environment -DataDir $DataDir
    $antes = [IO.File]::ReadAllLines($WebConfigPath)
    $doc = New-Object Microsoft.Web.XmlTransform.XmlTransformableDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($WebConfigPath)
    $transformacion = New-Object Microsoft.Web.XmlTransform.XmlTransformation($xdt, $false, $null)
    try {
        if (-not $transformacion.Apply($doc)) { throw "El parche $(Split-Path $PatchPath -Leaf) no se ha podido aplicar al web.config" }
        $doc.Save($WebConfigPath)
    }
    finally {
        $transformacion.Dispose()
        if ($doc -is [IDisposable]) { $doc.Dispose() }
    }
    $despues = [IO.File]::ReadAllLines($WebConfigPath)
    @(Compare-Object $antes $despues | ForEach-Object {
        $linea = $_.InputObject.Trim() -replace '(?i)(key="[^"]*(secret|pass|pwd|token|clave)[^"]*"\s+value=")[^"]*"', '$1***"'
        '{0} {1}' -f $(if ($_.SideIndicator -eq '=>') { '+' } else { '-' }), $linea
    })
}

function Merge-JsonSettings {
    <#
    .SYNOPSIS
        Fusiona -Settings sobre el JSON de -Path (lo crea si no existe): los objetos se
        mezclan clave a clave y el resto se sustituye. Las claves no distinguen
        mayúsculas, como en la configuración de ASP.NET Core.
    .DESCRIPTION
        Es lo que deja a un site aspnetcore recién aprovisionado con lo propio de su
        entorno (seedAppSettings) sobre la configuración copiada de la plantilla.
        Devuelve las rutas de las claves escritas (p. ej. 'Queues:Environment').
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$Settings
    )
    $over = $Settings | ConvertTo-Json -Depth 20 | ConvertFrom-Json
    $base = [pscustomobject]@{}
    if (Test-Path $Path) {
        $raw = [IO.File]::ReadAllText($Path)
        if ($raw.Trim()) {
            try { $base = $raw | ConvertFrom-Json }
            catch { throw "No se puede leer '$Path' como JSON (¿comentarios?): $($_.Exception.Message)" }
        }
    }
    $written = New-Object System.Collections.Generic.List[string]
    $merge = {
        param($Target, $Source, $Prefix)
        foreach ($p in $Source.PSObject.Properties) {
            $clave = if ($Prefix) { "${Prefix}:$($p.Name)" } else { $p.Name }
            $actual = $Target.PSObject.Properties[$p.Name]
            if ($actual -and $actual.Value -is [pscustomobject] -and $p.Value -is [pscustomobject]) {
                & $merge $actual.Value $p.Value $clave
            }
            elseif ($actual) { $actual.Value = $p.Value; $written.Add($clave) }
            else { $Target | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value; $written.Add($clave) }
        }
    }
    & $merge $base $over ''
    [IO.File]::WriteAllText($Path, ($base | ConvertTo-Json -Depth 20), (New-Object System.Text.UTF8Encoding($false)))
    @($written)
}

function Get-AspNetCoreEnvironmentName {
    # ASPNETCORE_ENVIRONMENT de las variables de entorno del web.config: es lo que decide
    # qué appsettings.<entorno>.json lee la API. Sin ella, ASP.NET Core usa Production.
    param([Parameter(Mandatory)][string]$WebConfigPath)
    if (Test-Path $WebConfigPath) {
        try {
            $xml = New-Object System.Xml.XmlDocument
            $xml.Load($WebConfigPath)
            $var = $xml.SelectSingleNode("//aspNetCore/environmentVariables/environmentVariable[@name='ASPNETCORE_ENVIRONMENT']")
            if ($var -and $var.GetAttribute('value')) { return $var.GetAttribute('value') }
        }
        catch { }
    }
    'Production'
}
function Get-MSBuild {
    $cmd = Get-Command msbuild -ErrorAction SilentlyContinue
    if ($cmd) {
        return $cmd.Source
    }

    $candidates = @(
        "C:\\Program Files\\Microsoft Visual Studio\\2022\\BuildTools\\MSBuild\\Current\\Bin\\MSBuild.exe",
        "C:\\Program Files\\Microsoft Visual Studio\\2022\\Community\\MSBuild\\Current\\Bin\\MSBuild.exe",
        "C:\\Program Files\\Microsoft Visual Studio\\2022\\Professional\\MSBuild\\Current\\Bin\\MSBuild.exe",
        "C:\\Program Files (x86)\\Microsoft Visual Studio\\2019\\BuildTools\\MSBuild\\Current\\Bin\\MSBuild.exe",
        "C:\\Program Files (x86)\\Microsoft Visual Studio\\2019\\Community\\MSBuild\\Current\\Bin\\MSBuild.exe"
    )

    foreach ($path in $candidates) {
        if (Test-Path $path) {
            return $path
        }
    }

    throw "MSBuild not found. Install Visual Studio Build Tools or add MSBuild to PATH."
}

function Stop-IISAppPool {
    param([Parameter(Mandatory)][string]$Name)

    Import-Module WebAdministration -ErrorAction Stop

    if (-not (Test-Path "IIS:\AppPools\$Name")) {
        throw "Application pool '$Name' not found in IIS."
    }

    if ((Get-WebAppPoolState -Name $Name).Value -ne 'Stopped') {
        Stop-WebAppPool -Name $Name
    }

    # Wait until fully stopped so the worker process releases file locks
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-WebAppPoolState -Name $Name).Value -ne 'Stopped') {
        if ((Get-Date) -gt $deadline) { throw "Timed out waiting for app pool '$Name' to stop." }
        Start-Sleep -Milliseconds 250
    }
}

function Start-IISAppPool {
    param([Parameter(Mandatory)][string]$Name)

    Import-Module WebAdministration -ErrorAction Stop

    if (-not (Test-Path "IIS:\AppPools\$Name")) {
        throw "Application pool '$Name' not found in IIS."
    }

    if ((Get-WebAppPoolState -Name $Name).Value -ne 'Started') {
        Start-WebAppPool -Name $Name
    }

    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-WebAppPoolState -Name $Name).Value -ne 'Started') {
        if ((Get-Date) -gt $deadline) { throw "Timed out waiting for app pool '$Name' to start." }
        Start-Sleep -Milliseconds 250
    }
}

function Protect-ProductionWebConfig {
    <#
    .SYNOPSIS
        Gestiona el web.config al publicar: por defecto preserva el de producción.

    .DESCRIPTION
        Comportamiento por defecto: copia el web.config del destino (producción)
        sobre el recién publicado, manteniendo la configuración del servidor.
        Con -Override se publica el web.config del repo y el de producción se
        guarda al lado como 'web.config.previous' para poder comparar/restaurar.

    .OUTPUTS
        'preserved' | 'overridden' | 'no-production-webconfig'
    #>
    param(
        [Parameter(Mandatory)][string]$TargetWebConfig,
        [Parameter(Mandatory)][string]$ReleasingWebConfig,
        [switch]$Override
    )

    if (-not (Test-Path $TargetWebConfig)) {
        return 'no-production-webconfig'
    }

    if ($Override) {
        Copy-Item $TargetWebConfig "$ReleasingWebConfig.previous" -Force
        return 'overridden'
    }

    $buildBound = Get-BuildBoundWebConfigMerge -ServerWebConfig $TargetWebConfig -BuildWebConfig $ReleasingWebConfig
    if ($buildBound) {
        $buildBound.Document.Save($ReleasingWebConfig)
        if ($buildBound.Changes) { Write-Host "web.config del servidor conservado; del build: $($buildBound.Changes -join ', ')" }
        return 'preserved'
    }

    Copy-Item $TargetWebConfig $ReleasingWebConfig -Force
    return 'preserved'
}

function Get-BuildBoundWebConfigMerge {
    <#
    .SYNOPSIS
        El web.config del servidor con lo que depende de los binarios del build.

    .DESCRIPTION
        Las redirecciones de ensamblados (<runtime>) y los ensamblados con los que se compilan las
        vistas (system.web/compilation/assemblies) van ligados a las DLL que trae el build, no al
        entorno. Conservarlos del servidor rompia el site en cuanto el build cambiaba la version de
        una DLL (System.Memory de NPOI 2.7.6: FileLoadException al exportar a Excel). Se toma el
        web.config del servidor y se le pone el <runtime> del build (si lo trae) y los ensamblados de
        compilacion que le falten. Devuelve $null si alguno de los dos no es un <configuration>
        (connections.config, ficheros vacios): entonces se copia el del servidor tal cual.
    #>
    param(
        [Parameter(Mandatory)][string]$ServerWebConfig,
        [Parameter(Mandatory)][string]$BuildWebConfig
    )

    $server = New-Object System.Xml.XmlDocument
    $build = New-Object System.Xml.XmlDocument
    $server.PreserveWhitespace = $true
    try {
        $server.Load($ServerWebConfig)
        $build.Load($BuildWebConfig)
    }
    catch { return $null }
    if (-not $server.DocumentElement -or $server.DocumentElement.Name -ne 'configuration' -or
        -not $build.DocumentElement -or $build.DocumentElement.Name -ne 'configuration') { return $null }

    $changes = @()

    $buildRuntime = $build.SelectSingleNode('/configuration/runtime')
    if ($buildRuntime) {
        $imported = $server.ImportNode($buildRuntime, $true)
        $serverRuntime = $server.SelectSingleNode('/configuration/runtime')
        if ($serverRuntime) {
            if ($serverRuntime.OuterXml -ne $imported.OuterXml) { $changes += '<runtime>' }
            $null = $server.DocumentElement.ReplaceChild($imported, $serverRuntime)
        }
        else {
            $null = $server.DocumentElement.AppendChild($imported)
            $changes += '<runtime>'
        }
    }

    $buildAssemblies = $build.SelectNodes('/configuration/system.web/compilation/assemblies/add')
    $serverAssemblies = $server.SelectSingleNode('/configuration/system.web/compilation/assemblies')
    if ($buildAssemblies.Count -and $serverAssemblies) {
        $present = @{}
        foreach ($add in $serverAssemblies.SelectNodes('add')) { $present[$add.GetAttribute('assembly')] = $true }
        foreach ($add in $buildAssemblies) {
            $name = $add.GetAttribute('assembly')
            if ($present.ContainsKey($name)) { continue }
            $null = $serverAssemblies.AppendChild($server.ImportNode($add, $true))
            $changes += "compilation: $(($name -split ',')[0])"
        }
    }

    # Los tipos MIME que declara el build (system.webServer/staticContent/mimeMap) van con lo que la app
    # guarda y sirve, no con el entorno: sin el del .webp, IIS respondía 404 a las fotos que la app ya
    # aceptaba (SI-2695). Se añaden los que le falten al servidor, con un <remove> delante para no chocar
    # con los que ya traiga el IIS; los del servidor se respetan.
    $buildMimes = $build.SelectNodes('/configuration/system.webServer/staticContent/mimeMap')
    if ($buildMimes.Count) {
        $webServer = $server.SelectSingleNode('/configuration/system.webServer')
        if (-not $webServer) { $webServer = $server.DocumentElement.AppendChild($server.CreateElement('system.webServer')) }
        $static = $webServer.SelectSingleNode('staticContent')
        if (-not $static) { $static = $webServer.AppendChild($server.CreateElement('staticContent')) }
        $present = @{}
        foreach ($m in $static.SelectNodes('mimeMap')) { $present[$m.GetAttribute('fileExtension').ToLowerInvariant()] = $true }
        foreach ($m in $buildMimes) {
            $ext = $m.GetAttribute('fileExtension')
            if (-not $ext -or $present.ContainsKey($ext.ToLowerInvariant())) { continue }
            $remove = $server.CreateElement('remove')
            $remove.SetAttribute('fileExtension', $ext)
            $null = $static.AppendChild($remove)
            $null = $static.AppendChild($server.ImportNode($m, $true))
            $present[$ext.ToLowerInvariant()] = $true
            $changes += "mimeMap $ext"
        }
    }

    [pscustomobject]@{ Document = $server; Changes = $changes }
}

# ─── Aprovisionamiento de sites IIS desde una plantilla ─────────────────────
# Lo que hacía tools\New-LocalIisSite.ps1 en su fase elevada, ahora en el módulo
# para que Publish pueda crear el site la primera vez que publica en un entorno
# nuevo (entrada con `templateSite` en environments.json). Idempotente: lo que ya
# existe se respeta y solo se crea lo que falta.

function Test-CertCoversHost {
    # ¿Alguno de los nombres DNS del certificado (con soporte wildcard de un
    # solo nivel, como hacen los navegadores) cubre el hostname?
    param([string[]]$DnsNames, [string]$Target)
    foreach ($n in $DnsNames) {
        if ($n -ieq $Target) { return $true }
        if ($n.StartsWith('*.')) {
            $suffix = $n.Substring(1) # ".emkt.test"
            if ($Target.EndsWith($suffix, [StringComparison]::OrdinalIgnoreCase) -and
                $Target.Split('.').Count -eq $n.Split('.').Count) { return $true }
        }
    }
    return $false
}

function Find-SiteCertificate {
    # Certificado para el binding https: primero el del site plantilla si cubre
    # el hostname; si no, el primero de LocalMachine\My vigente que lo cubra.
    param($TemplateHttpsBinding, [string]$Target)

    if ($TemplateHttpsBinding -and $TemplateHttpsBinding.certificateHash) {
        $store = if ($TemplateHttpsBinding.certificateStoreName) { $TemplateHttpsBinding.certificateStoreName } else { 'My' }
        $cert = Get-ChildItem "Cert:\LocalMachine\$store" |
            Where-Object Thumbprint -eq $TemplateHttpsBinding.certificateHash | Select-Object -First 1
        if ($cert -and (Test-CertCoversHost -DnsNames @($cert.DnsNameList | ForEach-Object Unicode) -Target $Target)) {
            return [pscustomobject]@{ cert = $cert; store = $store; source = 'site plantilla' }
        }
    }

    $cert = Get-ChildItem Cert:\LocalMachine\My |
        Where-Object { $_.NotAfter -gt (Get-Date) -and (Test-CertCoversHost -DnsNames @($_.DnsNameList | ForEach-Object Unicode) -Target $Target) } |
        Sort-Object NotAfter -Descending | Select-Object -First 1
    if ($cert) { return [pscustomobject]@{ cert = $cert; store = 'My'; source = 'LocalMachine\My' } }

    throw ("No hay ningún certificado en LocalMachine\My que cubra '$Target'. " +
           "Genera uno (p.ej. mkcert '*.$(($Target -split '\.', 2)[1])') e impórtalo, o indica otro site plantilla.")
}

function Get-ConnectionStringNodes {
    # Nodos <add> de connectionStrings de un Web.config, siguiendo configSource
    # si la sección vive en otro fichero (connections.config). Devuelve pares
    # (fichero, nodo) para poder guardar cada documento tocado.
    param([string]$WebConfigPath)
    if (-not (Test-Path $WebConfigPath)) { return @() }
    $xml = New-Object Xml.XmlDocument
    $xml.PreserveWhitespace = $true
    $xml.Load($WebConfigPath)
    $section = $xml.SelectSingleNode('/configuration/connectionStrings')
    if (-not $section) { return @() }
    $source = $section.GetAttribute('configSource')
    if ($source) {
        $ext = Join-Path (Split-Path $WebConfigPath -Parent) $source
        if (-not (Test-Path $ext)) { return @() }
        $xml = New-Object Xml.XmlDocument
        $xml.PreserveWhitespace = $true
        $xml.Load($ext)
        $section = $xml.SelectSingleNode('/connectionStrings')
        if (-not $section) { return @() }
        return @($section.SelectNodes('add') | ForEach-Object { [pscustomobject]@{ path = $ext; doc = $xml; node = $_ } })
    }
    @($section.SelectNodes('add') | ForEach-Object { [pscustomobject]@{ path = $WebConfigPath; doc = $xml; node = $_ } })
}

function Set-ConnectionStringCatalog {
    <#
    .SYNOPSIS
        Cambia la base de datos (Initial Catalog / Database) de las cadenas de conexión de un config.

    .DESCRIPTION
        Recorre los <add> de connectionStrings del Web.config indicado (o del
        connections.config al que apunte por configSource) y, para cada cadena
        cuyo catálogo aparezca como clave del mapa, lo sustituye por el valor. Las
        demás cadenas no se tocan. Es lo que permite que un site aprovisionado
        desde una plantilla nazca apuntando a SU base de datos y no a la de la
        plantilla. Devuelve el número de cadenas modificadas.

    .EXAMPLE
        Set-ConnectionStringCatalog -WebConfigPath E:\wwwrootDevecoEsp3\Web.config -DatabaseMap @{ CCEspana = 'CCEspana_esp3' }
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WebConfigPath,
        [Parameter(Mandatory)][hashtable]$DatabaseMap
    )
    $entries = Get-ConnectionStringNodes -WebConfigPath $WebConfigPath
    $changed = 0
    $docs = @{}
    foreach ($e in $entries) {
        $cs = $e.node.GetAttribute('connectionString')
        $new = Set-CatalogInConnectionString -ConnectionString $cs -DatabaseMap $DatabaseMap
        if ($new -ne $cs) {
            $e.node.SetAttribute('connectionString', $new)
            $docs[$e.path] = $e.doc
            $changed++
        }
    }
    foreach ($p in $docs.Keys) { $docs[$p].Save($p) }
    $changed
}

function Set-CatalogInConnectionString {
    # Sustituye el catálogo (Initial Catalog / Database) de UNA cadena si es clave del mapa.
    param([string]$ConnectionString, [Parameter(Mandatory)][hashtable]$DatabaseMap)
    [regex]::Replace($ConnectionString, '(?i)(Initial Catalog|Database)\s*=\s*([^;]+)', {
        param($m)
        $db = $m.Groups[2].Value.Trim()
        if ($DatabaseMap.ContainsKey($db)) { "$($m.Groups[1].Value)=$($DatabaseMap[$db])" } else { $m.Value }
    }.GetNewClosure())
}

function Set-JsonConnectionStringCatalog {
    <#
    .SYNOPSIS
        aspnetcore: Set-ConnectionStringCatalog sobre la sección ConnectionStrings de un
        appsettings*.json. Devuelve el número de cadenas modificadas.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][hashtable]$DatabaseMap
    )
    if (-not (Test-Path $Path)) { return 0 }
    $json = [IO.File]::ReadAllText($Path) | ConvertFrom-Json
    if (-not $json.ConnectionStrings) { return 0 }
    $changed = 0
    foreach ($p in $json.ConnectionStrings.PSObject.Properties) {
        $new = Set-CatalogInConnectionString -ConnectionString ([string]$p.Value) -DatabaseMap $DatabaseMap
        if ($new -ne $p.Value) { $p.Value = $new; $changed++ }
    }
    if ($changed) { [IO.File]::WriteAllText($Path, ($json | ConvertTo-Json -Depth 20), (New-Object System.Text.UTF8Encoding($false))) }
    $changed
}

function Get-LocalIntegratedSqlServers {
    # Data Sources del Web.config que apuntan a la instancia LOCAL con
    # Integrated Security: son los que autentican con la identidad del app pool.
    param([string]$WebConfigPath)
    $servers = @()
    foreach ($e in (Get-ConnectionStringNodes -WebConfigPath $WebConfigPath)) {
        $cs = [string]$e.node.GetAttribute('connectionString')
        if ($cs -match '(?i)Integrated Security\s*=\s*(True|SSPI)' -and $cs -match '(?i)Data Source\s*=\s*([^;]+)') {
            $ds = $Matches[1].Trim()
            $machine = ($ds -split '[\\,]')[0].Trim()
            if ($machine -in @('localhost', '.', '(local)', '127.0.0.1', $env:COMPUTERNAME)) { $servers += $ds }
        }
    }
    return @($servers | Select-Object -Unique)
}

function Copy-AppPoolSqlAccess {
    # Replica en $Server el acceso del login del pool plantilla al del pool
    # nuevo: crea el login de Windows si falta y, en cada BD donde la plantilla
    # tiene usuario, crea el usuario y lo mete en los mismos roles. Idempotente.
    param([string]$Server, [string]$TemplateLogin, [string]$NewLogin)

    function Escape-SqlName([string]$n) { '[' + ($n -replace '\]', ']]') + ']' }

    Add-Type -AssemblyName System.Data
    $cn = New-Object System.Data.SqlClient.SqlConnection("Data Source=$Server;Initial Catalog=master;Integrated Security=True;Encrypt=False")
    $cn.Open()
    try {
        $cmd = $cn.CreateCommand()
        $cmd.CommandText = 'SELECT COUNT(*) FROM sys.server_principals WHERE name = @n'
        [void]$cmd.Parameters.AddWithValue('@n', $TemplateLogin)
        if ([int]$cmd.ExecuteScalar() -eq 0) { return "el pool plantilla no tiene login '$TemplateLogin' en $Server; nada que replicar" }

        $cmd.Parameters['@n'].Value = $NewLogin
        if ([int]$cmd.ExecuteScalar() -eq 0) {
            $cmd.Parameters.Clear()
            $cmd.CommandText = "CREATE LOGIN $(Escape-SqlName $NewLogin) FROM WINDOWS"
            [void]$cmd.ExecuteNonQuery()
        }

        $cmd.Parameters.Clear()
        $cmd.CommandText = "SELECT name FROM sys.databases WHERE state = 0 AND name NOT IN ('master','tempdb','model','msdb')"
        $rd = $cmd.ExecuteReader()
        $dbs = @(); while ($rd.Read()) { $dbs += $rd[0] }
        $rd.Close()

        $replicated = @()
        foreach ($db in $dbs) {
            $dbCmd = $cn.CreateCommand()
            $dbCmd.CommandText = "USE $(Escape-SqlName $db); SELECT r.name FROM sys.database_role_members m JOIN sys.database_principals r ON r.principal_id = m.role_principal_id JOIN sys.database_principals u ON u.principal_id = m.member_principal_id WHERE u.name = @t; "
            [void]$dbCmd.Parameters.AddWithValue('@t', $TemplateLogin)
            $roles = @(); $rd = $dbCmd.ExecuteReader(); while ($rd.Read()) { $roles += $rd[0] }; $rd.Close()

            $dbCmd.CommandText = "USE $(Escape-SqlName $db); SELECT COUNT(*) FROM sys.database_principals WHERE name = @t"
            if ([int]$dbCmd.ExecuteScalar() -eq 0) { continue } # la plantilla no tiene usuario aquí

            $apply = $cn.CreateCommand()
            $apply.CommandText = "USE $(Escape-SqlName $db); IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = '$($NewLogin -replace "'", "''")') CREATE USER $(Escape-SqlName $NewLogin) FOR LOGIN $(Escape-SqlName $NewLogin); " +
                (($roles | ForEach-Object { "ALTER ROLE $(Escape-SqlName $_) ADD MEMBER $(Escape-SqlName $NewLogin); " }) -join '')
            [void]$apply.ExecuteNonQuery()
            $replicated += "$db ($($roles -join ','))"
        }
        if ($replicated) { return "acceso replicado en $Server -> " + ($replicated -join '; ') }
        return "login creado en $Server (la plantilla no tenía usuario en ninguna BD)"
    }
    finally { $cn.Close() }
}

function ConvertTo-DatabaseMap {
    # El mapa llega como hashtable (código) o como PSCustomObject (JSON de
    # environments.json / orden ad hoc). Siempre hashtable, sin distinguir mayúsculas.
    param($Map)
    if ($null -eq $Map) { return $null }
    if ($Map -is [hashtable]) { return $Map }
    $h = @{}
    foreach ($p in $Map.PSObject.Properties) { $h[$p.Name] = [string]$p.Value }
    if ($h.Count) { $h } else { $null }
}

function Initialize-IisSite {
    <#
    .SYNOPSIS
        Deja listo un site de IIS (carpeta, app pool, site, bindings http/https con
        certificado y configuración sembrada) clonando un site plantilla. Idempotente.

    .DESCRIPTION
        Es el aprovisionamiento que Publish ejecuta antes del primer despliegue en
        un entorno cuya entrada declara `templateSite`. Pasos (lo que ya existe se
        respeta, solo se crea lo que falta):
          1) carpeta de destino
          2) app pool -AppPoolName (por defecto -Name), clonando runtime/pipeline
             del pool de la plantilla
          3) site -Name con bindings *:80 y *:443 (SNI) para -HostName, con el
             certificado de la plantilla si cubre el host (wildcard) o el primero
             válido de LocalMachine\My. Si ya hay un site con ese host header bajo
             OTRO nombre, se usa ese (no se crea un segundo).
          4) siembra de la configuración del site desde la carpeta de la
             plantilla (Publish la preserva en cada swap, como en los servidores):
             Web.config y connections.config, o en un aspnetcore web.config y sus
             appsettings*.json. Con -DatabaseMap, cambio del catálogo de las cadenas
             de conexión sembradas para que el site nazca con SU base de datos; con
             -SeedAppSettings (aspnetcore), lo propio del entorno fusionado en el
             appsettings.<ASPNETCORE_ENVIRONMENT>.json sembrado
          5) si la plantilla conecta a SQL local con Integrated Security, réplica
             del acceso del pool plantilla al nuevo (login + usuarios + roles)
          6) con -HostsIp, entrada "<ip> <hostname>" en el archivo hosts (solo
             tiene sentido en el portátil; en un servidor con DNS no se pasa)

        -TemplateSite es el nombre del site plantilla o el host que sirve (p. ej.
        devecoesp1api.economitza.com), para no depender de cómo se llamó al crearlo.
        Con -Kind aspnetcore el pool se crea sin código administrado si no hay
        plantilla, siempre en AlwaysRunning y sin apagado por inactividad, y el site
        con precarga: sin eso la API no arranca hasta la primera petición y se apaga
        a los 20 minutos, y con ella el consumidor de la cola de importaciones.

        Requiere privilegios de administrador (IIS). Devuelve un objeto con lo
        que se ha hecho (`actions`) y el app pool efectivo del site.

    .EXAMPLE
        Initialize-IisSite -Name devecoesp3 -Destination E:\wwwrootDevecoEsp3 -HostName devecoesp3.economitza.com -TemplateSite devecoesp1 -DatabaseMap @{ CCEspana = 'CCEspana_esp3' }
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9._-]*$')][string]$Name,
        [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9.-]*$')][string]$HostName,
        [string]$AppPoolName,
        [string]$TemplateSite,
        $DatabaseMap,
        [string]$HostsIp,
        [switch]$SkipSqlAccess,
        [string]$Kind = 'mvc',
        $SeedAppSettings
    )
    $ErrorActionPreference = 'Stop'
    $Kind = Resolve-PublishKind $Kind
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) { throw 'Initialize-IisSite requiere privilegios de administrador (IIS).' }
    Import-Module WebAdministration -ErrorAction Stop

    if (-not $AppPoolName) { $AppPoolName = $Name }
    $DatabaseMap = ConvertTo-DatabaseMap $DatabaseMap
    $actions = New-Object System.Collections.Generic.List[string]

    $template = $null
    $templatePath = $null
    if ($TemplateSite) {
        $template = Get-Website -Name $TemplateSite -ErrorAction SilentlyContinue
        if (-not $template) {
            $porHost = Get-WebBinding | Where-Object bindingInformation -match ":$([regex]::Escape($TemplateSite))$" | Select-Object -First 1
            if ($porHost -and $porHost.ItemXPath -match "@name='([^']+)'") { $template = Get-Website -Name $Matches[1] -ErrorAction SilentlyContinue }
        }
        if (-not $template) { throw "El site plantilla '$TemplateSite' no existe en este IIS (ni como nombre de site ni como host de un binding)." }
        $templatePath = [Environment]::ExpandEnvironmentVariables([string]$template.physicalPath)
        Write-Host "Plantilla: site '$($template.name)' ($templatePath)" -ForegroundColor Gray
    }
    $templateHttps = if ($template) {
        $template.bindings.Collection | Where-Object protocol -eq 'https' | Select-Object -First 1
    }

    # 1) carpeta
    if (Test-Path $Destination) {
        Write-Host "[1/6] Carpeta ya existe: $Destination" -ForegroundColor Gray
    } else {
        New-Item -ItemType Directory -Path $Destination -Force | Out-Null
        $actions.Add("carpeta $Destination")
        Write-Host "[1/6] Carpeta creada: $Destination" -ForegroundColor Green
    }

    # 3, antes que 2) ¿ya hay un site sirviendo este host? Entonces su pool manda.
    $site = Get-Website -Name $Name -ErrorAction SilentlyContinue
    if (-not $site) {
        $clash = Get-WebBinding | Where-Object bindingInformation -match ":$([regex]::Escape($HostName))$" | Select-Object -First 1
        if ($clash -and $clash.ItemXPath -match "@name='([^']+)'") {
            $site = Get-Website -Name $Matches[1] -ErrorAction SilentlyContinue
            if ($site) {
                Write-Warning "El host '$HostName' ya lo sirve el site '$($site.name)' (pool '$($site.applicationPool)'); se usa ese en vez de crear '$Name'."
                $AppPoolName = $site.applicationPool
            }
        }
    }

    # 2) app pool
    if (Test-Path "IIS:\AppPools\$AppPoolName") {
        Write-Host "[2/6] App pool ya existe: $AppPoolName" -ForegroundColor Gray
    } else {
        New-WebAppPool -Name $AppPoolName | Out-Null
        # aspnetcore sin plantilla: sin código administrado (lo aloja el ASP.NET Core Module)
        $runtime = if ($Kind -in 'aspnetcore', 'node') { '' } else { 'v4.0' }
        $pipeline = 'Integrated'
        if ($template) {
            $tp = Get-Item "IIS:\AppPools\$($template.applicationPool)" -ErrorAction SilentlyContinue
            if ($tp) { $runtime = $tp.managedRuntimeVersion; $pipeline = [string]$tp.managedPipelineMode }
        }
        # node: la plantilla solo presta el certificado; el proceso es node.exe, nunca .NET Framework
        if ($Kind -eq 'node') { $runtime = '' }
        Set-ItemProperty "IIS:\AppPools\$AppPoolName" managedRuntimeVersion $runtime
        Set-ItemProperty "IIS:\AppPools\$AppPoolName" managedPipelineMode $pipeline
        $extra = ''
        if ($Kind -in 'aspnetcore', 'node') {
            Set-ItemProperty "IIS:\AppPools\$AppPoolName" startMode 'AlwaysRunning'
            Set-ItemProperty "IIS:\AppPools\$AppPoolName" processModel.idleTimeout ([TimeSpan]::Zero)
            $extra = ', AlwaysRunning, sin apagado por inactividad'
        }
        $actions.Add("app pool $AppPoolName")
        Write-Host "[2/6] App pool creado: $AppPoolName ($(if ($runtime) { $runtime } else { 'sin código administrado' }), $pipeline$extra)" -ForegroundColor Green
    }

    # 3) site + bindings + certificado
    if ($site) {
        $sitePath = [Environment]::ExpandEnvironmentVariables([string]$site.physicalPath)
        if ($sitePath -ne $Destination.TrimEnd('\')) {
            throw "El site '$($site.name)' ya existe pero apunta a '$sitePath', no a '$Destination'. Corrige la entrada del entorno o el site."
        }
        Write-Host "[3/6] Site ya existe: $($site.name)" -ForegroundColor Gray
    } else {
        New-Website -Name $Name -PhysicalPath $Destination -ApplicationPool $AppPoolName `
            -HostHeader $HostName -Port 80 | Out-Null
        New-WebBinding -Name $Name -Protocol https -Port 443 -HostHeader $HostName -SslFlags 1

        $found = Find-SiteCertificate -TemplateHttpsBinding $templateHttps -Target $HostName
        $httpsBinding = Get-WebBinding -Name $Name -Protocol https -Port 443 -HostHeader $HostName
        $httpsBinding.AddSslCertificate($found.cert.Thumbprint, $found.store)
        if ($Kind -in 'aspnetcore', 'node') { Set-ItemProperty "IIS:\Sites\$Name" -Name applicationDefaults.preloadEnabled -Value $true }
        $site = Get-Website -Name $Name
        $actions.Add("site $Name ($HostName, cert $($found.source))")
        Write-Host ("[3/6] Site creado: {0} -> {1} (http+https SNI, cert '{2}' de {3}, caduca {4:yyyy-MM-dd})" -f `
            $Name, $HostName, $found.cert.Subject.Split(',')[0], $found.source, $found.cert.NotAfter) -ForegroundColor Green
    }

    # 4) siembra de la configuración de la plantilla (Publish la preserva en el swap)
    $seeded = @()
    # node: la configuración de la plantilla (otra aplicación) no le sirve; la primera vez publica la del repo
    $seedFiles = if ($Kind -eq 'node') { @() } else { Get-SiteConfigFiles -Kind $Kind -Path $templatePath }
    foreach ($file in $seedFiles) {
        $dest = Join-Path $Destination $file
        if (Test-Path $dest) { continue }
        if (-not $templatePath) { continue }
        $src = Join-Path $templatePath $file
        if (Test-Path $src) {
            Copy-Item $src $dest
            $seeded += $file
        }
    }
    if ($seeded) {
        $actions.Add("config sembrada desde '$TemplateSite': $($seeded -join ', ')")
        Write-Host "[4/6] Sembrado desde '$TemplateSite': $($seeded -join ', ')" -ForegroundColor Green
        if ($DatabaseMap) {
            $n = if ($Kind -eq 'aspnetcore') {
                ($seeded | Where-Object { $_ -like 'appsettings*.json' } |
                    ForEach-Object { Set-JsonConnectionStringCatalog -Path (Join-Path $Destination $_) -DatabaseMap $DatabaseMap } |
                    Measure-Object -Sum).Sum
            } else {
                Set-ConnectionStringCatalog -WebConfigPath (Join-Path $Destination 'Web.config') -DatabaseMap $DatabaseMap
            }
            $desc = ($DatabaseMap.Keys | ForEach-Object { "$_ -> $($DatabaseMap[$_])" }) -join ', '
            if ($n -gt 0) {
                $actions.Add("catálogo de BD cambiado en $n cadena(s): $desc")
                Write-Host "[4/6] Base de datos: $n cadena(s) apuntadas a su catálogo ($desc)" -ForegroundColor Green
            } else {
                Write-Warning "[4/6] databaseMap ($desc) no casó con ninguna cadena de conexión sembrada."
            }
        }
        if ($Kind -eq 'aspnetcore' -and $SeedAppSettings) {
            $aspEnv = Get-AspNetCoreEnvironmentName -WebConfigPath (Join-Path $Destination 'web.config')
            $settingsFile = "appsettings.$aspEnv.json"
            $claves = Merge-JsonSettings -Path (Join-Path $Destination $settingsFile) -Settings $SeedAppSettings
            $actions.Add("$settingsFile del entorno: $($claves -join ', ')")
            Write-Host "[4/6] $settingsFile con lo propio del entorno: $($claves -join ', ')" -ForegroundColor Green
        }
    } elseif ($Kind -eq 'node') {
        Write-Host "[4/6] node: sin siembra; el primer publish usa el web.config del repo" -ForegroundColor Gray
    } elseif ($templatePath) {
        Write-Host "[4/6] Configuración ya presente en el destino (se preservará)" -ForegroundColor Gray
    } else {
        Write-Host "[4/6] Sin plantilla: el publish usará la configuración del repo" -ForegroundColor Yellow
    }

    # 5) acceso SQL del app pool (Integrated Security contra la instancia local; las
    #    cadenas de un aspnetcore viven en appsettings y usan usuario SQL)
    if ($template -and -not $SkipSqlAccess -and $Kind -eq 'mvc') {
        $sqlServers = Get-LocalIntegratedSqlServers -WebConfigPath (Join-Path $Destination 'Web.config')
        if (-not $sqlServers) {
            Write-Host "[5/6] La configuración no conecta a SQL local con Integrated Security: nada que replicar" -ForegroundColor Gray
        }
        foreach ($srv in $sqlServers) {
            try {
                $msg = Copy-AppPoolSqlAccess -Server $srv `
                    -TemplateLogin "IIS APPPOOL\$($template.applicationPool)" -NewLogin "IIS APPPOOL\$AppPoolName"
                $actions.Add("SQL: $msg")
                Write-Host "[5/6] SQL: $msg" -ForegroundColor Green
            } catch {
                Write-Warning "[5/6] SQL: no se pudo replicar el acceso en '$srv': $($_.Exception.Message)"
            }
        }
    } else {
        Write-Host "[5/6] Acceso SQL del pool: no se toca" -ForegroundColor Gray
    }

    # 6) hosts (solo si se pide: en un servidor con DNS sobra)
    if ($HostsIp) {
        $hostsFile = Join-Path $env:windir 'System32\drivers\etc\hosts'
        $hasEntry = Select-String -Path $hostsFile -Pattern "^\s*[^#\s]\S*\s+.*\b$([regex]::Escape($HostName))\b" -Quiet
        if ($hasEntry) {
            Write-Host "[6/6] hosts ya contiene $HostName" -ForegroundColor Gray
        } else {
            $rawHosts = [IO.File]::ReadAllText($hostsFile)
            $newline = if ($rawHosts.EndsWith("`n")) { '' } else { "`r`n" }
            [IO.File]::AppendAllText($hostsFile, "$newline$HostsIp`t$HostName`r`n")
            $actions.Add("hosts: $HostsIp $HostName")
            Write-Host "[6/6] hosts: añadido $HostsIp $HostName" -ForegroundColor Green
        }
    } else {
        Write-Host "[6/6] hosts: no se toca (resolución por DNS)" -ForegroundColor Gray
    }

    [pscustomobject]@{
        site        = $site.name
        appPool     = $AppPoolName
        destination = $Destination
        hostName    = $HostName
        template    = $TemplateSite
        actions     = @($actions)
    }
}

function New-DeployInfo {
    <#
    .SYNOPSIS
        Escribe deploy-info.json (rama, commit, fechas, entorno, quién lo pidió) en el directorio publicado.

    .DESCRIPTION
        Sello de versión del despliegue (Fase 1 del dashboard de publicación): toma
        rama/commit de la copia de trabajo git de ProjectPath y lo escribe como
        deploy-info.json en OutputDir. Pensado para ejecutarse tras el MSBuild y antes
        del swap, de modo que el sello viaje atómicamente con el site y quede
        consultable en GET /deploy-info.json.

        Si ProjectPath no es una copia de trabajo git, avisa y escribe el sello con
        branch/commit nulos: el sello nunca debe abortar una publicación.

    .OUTPUTS
        PSCustomObject con el contenido escrito.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectPath,
        [Parameter(Mandatory)][string]$OutputDir,
        [string]$Environment,
        # EQUIPO\usuario que pidió la publicación (viene de la orden). Sin él, el
        # del proceso actual: en una publicación a mano pide y ejecuta el mismo.
        [string]$RequestedBy
    )

    $branch = $null; $commit = $null; $commitFull = $null; $commitDate = $null
    $detached = $false; $containedIn = $null

    $git = Get-Command git -ErrorAction SilentlyContinue
    if ($git) {
        $insideRepo = (& git -C $ProjectPath rev-parse --is-inside-work-tree 2>$null)
        if ($LASTEXITCODE -eq 0 -and "$insideRepo".Trim() -eq 'true') {
            $branch = ("$(& git -C $ProjectPath rev-parse --abbrev-ref HEAD 2>$null)").Trim()
            # Convención de git: las abreviaturas son PREFIJOS del SHA completo.
            # Se guarda el SHA completo (comparable con cualquier herramienta) y
            # un corto de longitud FIJA (9) para mostrar — --short a secas varía
            # de longitud según el repo y provoca "discrepancias" aparentes.
            $commitFull = ("$(& git -C $ProjectPath rev-parse HEAD 2>$null)").Trim()
            $commit = ("$(& git -C $ProjectPath rev-parse --short=9 HEAD 2>$null)").Trim()
            $commitDate = ("$(& git -C $ProjectPath show -s --format=%cI HEAD 2>$null)").Trim()
            if ($branch -eq 'HEAD') {
                # Publicado por commit (HEAD desacoplado). La rama solo se anota si alguna de
                # origin tiene ESE commit en la punta: «la última rama que lo contiene» sería,
                # para un commit viejo, la -next de hoy, y el sello diría que sirve la -next.
                # Dónde está el commit lo dice containedIn: rama más cercana y distancia (main~312).
                $detached = $true
                $puntas = @(& git -C $ProjectPath for-each-ref --points-at HEAD --format='%(refname:short)' refs/remotes/origin |
                    Where-Object { $_ -and $_ -notin @('origin', 'origin/HEAD') })
                $branch = if ($puntas.Count) { $puntas[0] -replace '^origin/', '' } else { '' }
                $cercana = "$(& git -C $ProjectPath name-rev --name-only --refs='refs/remotes/origin/*' --exclude='refs/remotes/origin/HEAD' HEAD)".Trim()
                if ($cercana -and $cercana -ne 'undefined') { $containedIn = $cercana -replace '^(remotes/)?origin/', '' }
            }
        }
    }

    if (-not $commit) {
        Write-Warning "New-DeployInfo: '$ProjectPath' no es una copia de trabajo git (o git no está disponible); se escribe el sello sin rama/commit."
        $branch = $null; $commit = $null; $commitFull = $null; $commitDate = $null
    }

    $info = [pscustomobject]@{
        branch      = $branch
        detached    = [bool]$detached
        containedIn = $containedIn
        commit      = $commit
        commitFull  = $commitFull
        commitDate  = $commitDate
        publishDate = (Get-Date).ToString('o')
        environment = $Environment
        # publishedBy = cuenta que ejecutó el swap; requestedBy = quien lo pidió.
        # En un despliegue por endpoint son distintos (listener vs. quien hizo clic).
        publishedBy = "$env:USERNAME@$env:COMPUTERNAME"
        requestedBy = if ($RequestedBy) { $RequestedBy } else { Get-RequesterIdentity }
    }

    $file = Join-Path $OutputDir 'deploy-info.json'
    $info | ConvertTo-Json | Set-Content -Path $file -Encoding UTF8
    return $info
}

function Get-NuGetExe {
    <#
    .SYNOPSIS
        Localiza nuget.exe: PATH, la cache del modulo (ProgramData\PublishToIIS) o, si no
        esta, lo descarga de dist.nuget.org. Devuelve $null si no hay forma de tenerlo.
    #>
    $cmd = Get-Command nuget.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $cacheDir = Join-Path $env:ProgramData 'PublishToIIS'
    $cached = Join-Path $cacheDir 'nuget.exe'
    if (Test-Path $cached) { return $cached }
    try {
        New-Item -ItemType Directory -Force -Path $cacheDir | Out-Null
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri 'https://dist.nuget.org/win-x86-commandline/latest/nuget.exe' -OutFile $cached -UseBasicParsing
        return $cached
    }
    catch {
        Write-Warning "No se pudo obtener nuget.exe: $($_.Exception.Message)"
        return $null
    }
}

function Restore-NuGetPackages {
    <#
    .SYNOPSIS
        Restaura los paquetes (packages.config) del proyecto antes de compilar.
    .DESCRIPTION
        La carpeta packages es por clon y no viaja en git: en un origen recien clonado o cuando
        una rama anade un paquete (MailKit en SI-2498), MSBuild solo avisa (MSB3245) o falla con
        CS0246 y la DLL no llega al site. Restaura contra la carpeta packages de la solucion
        (HintPath ..\packages\...); sin packages.config no hace nada y sin nuget.exe avisa y sigue.
    #>
    param([Parameter(Mandatory)][string]$ProjectFile)
    $projectDir = Split-Path $ProjectFile -Parent
    if (-not (Test-Path (Join-Path $projectDir 'packages.config'))) { return }
    $dir = $projectDir
    $solutionDir = $null
    while ($dir -and -not $solutionDir) {
        if (Get-ChildItem -Path $dir -Filter *.sln -File -ErrorAction SilentlyContinue | Select-Object -First 1) { $solutionDir = $dir }
        else { $dir = Split-Path $dir -Parent }
    }
    if (-not $solutionDir) { $solutionDir = Split-Path $projectDir -Parent }
    $nuget = Get-NuGetExe
    if (-not $nuget) { Write-Warning 'nuget restore omitido: no hay nuget.exe; si falta algun paquete MSBuild fallara con CS0246.'; return }
    Write-Host "Restoring NuGet packages of $ProjectFile into $solutionDir\packages..." -ForegroundColor Yellow
    & $nuget restore $ProjectFile -SolutionDirectory $solutionDir -NonInteractive
    if ($LASTEXITCODE -ne 0) { throw "nuget restore failed with exit code $LASTEXITCODE." }
}

function Clear-PriorBuildWrites {
    <#
    .SYNOPSIS
        Olvida lo que escribió la build anterior del proyecto (obj\*\*.FileListAbsolute.txt).
    .DESCRIPTION
        El origen del servidor es un clon compartido por todos los entornos y conserva obj\
        entre publicaciones. El IncrementalClean de MSBuild borra de bin\ lo que escribió la
        build anterior y la actual ya no escribe: al publicar un commit viejo después de main,
        borraba DLL que ese commit lleva versionadas en bin\ (MvcCheckBoxList.dll) y las vistas
        dejaban de compilar. Sin la lista, no borra nada; lo compilado en obj\ sigue sirviendo.
    #>
    param([Parameter(Mandatory)][string]$ProjectFile)
    $obj = Join-Path (Split-Path $ProjectFile -Parent) 'obj'
    if (-not (Test-Path $obj)) { return }
    Get-ChildItem -Path $obj -Recurse -File -Filter *.FileListAbsolute.txt -ErrorAction SilentlyContinue |
        Remove-Item -Force -ErrorAction SilentlyContinue
}

function Write-BuildOutput {
    <#
    .SYNOPSIS
        Pasa la salida de MSBuild/dotnet al host y guarda las primeras líneas de error.
    .DESCRIPTION
        Con «MSBuild failed with exit code 1» a secas, quien publica en remoto no sabe por qué
        ha fallado. Las líneas de error viajan en el mensaje del resultado (Format-BuildErrors).
        Escribir con Write-Host deja además la salida en el transcript (GET /api/log).
    #>
    param(
        [Parameter(ValueFromPipeline)]$Line,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Errors,
        [int]$Max = 5
    )
    process {
        $texto = "$Line"
        Write-Host $texto
        if ($Errors.Count -lt $Max -and $texto -match ':\s*error\s*[A-Z]{0,4}\d*\s*:') {
            $limpio = ($texto -replace '\s*\[[^\]]+proj\]\s*$', '').Trim()
            if ($limpio.Length -gt 400) { $limpio = $limpio.Substring(0, 400) + '...' }
            if (-not $Errors.Contains($limpio)) { $Errors.Add($limpio) }
        }
    }
}

function Format-BuildErrors {
    # Sufijo del mensaje de fallo de la build: ' Errores: a | b', o vacío si no se capturó ninguno.
    param([System.Collections.Generic.List[string]]$Errors)
    if (-not $Errors -or $Errors.Count -eq 0) { return '' }
    return ' Errores: ' + ($Errors -join ' | ')
}

function Test-CommitRef {
    # Un SHA de commit, abreviado (7+) o completo: se publica con HEAD desacoplado.
    param([string]$Ref)
    return [bool]($Ref -match '^[0-9a-fA-F]{7,40}$')
}

function Assert-SinFetchBranch {
    <#
    .SYNOPSIS
        Para publicar sin fetch (orden con sinFetch): comprueba que el repo ya está en
        la rama pedida y devuelve su punta («hash fecha»). Sin fetch no se cambia de
        rama: el repo puede ser el worktree de trabajo de alguien.
    #>
    param(
        [Parameter(Mandatory)][string]$Repo,
        [Parameter(Mandatory)][string]$Branch
    )
    $actual = "$(& git -C $Repo branch --show-current)".Trim()
    if ($actual -ne $Branch) {
        throw "sinFetch: $Repo está en '$actual', no en '$Branch'. Sin fetch no se cambia de rama: se publica solo la rama que ya tiene el repo."
    }
    return "$(& git -C $Repo log -1 --format='%h %ci')".Trim()
}

function Invoke-RefCheckout {
    <#
    .SYNOPSIS
        Deja la copia de despliegue en la referencia pedida (hecho ya el fetch).

    .DESCRIPTION
        Una rama de origin se crea o se REPONE a su punta (checkout -B): la copia del
        servidor es de despliegue, no un sitio de trabajo, y con checkout + pull --ff-only
        una rama reescrita en origin (rebase + push forzado) fallaba con código 128.

        Un SHA (Test-CommitRef) que no sea el nombre de una rama de origin se publica
        tal cual, con HEAD desacoplado: publicar un commit no obliga a crear una rama.
        Tiene que estar en alguna rama de origin, que es lo que trae el fetch.

        Si la rama local lleva commits que su punta de origin no tiene (un worktree de
        trabajo con commits sin pushear), checkout -B los dejaría solo en el reflog: antes
        se guardan en refs/publish-backup/<rama>/<fecha> y se avisa. No se bloquea, porque
        en la copia de despliegue eso mismo es lo que deja una rama reescrita en origin.

        Después repone los ficheros versionados que falten en el árbol: un checkout a la
        misma punta no los recupera, y una build anterior pudo borrarlos de bin\.

    .OUTPUTS
        'branch' o 'commit'.
    #>
    param(
        [Parameter(Mandatory)][string]$Repo,
        [Parameter(Mandatory)][string]$Ref
    )
    $local = "$(& git -C $Repo rev-parse --verify --quiet "refs/heads/$Ref")".Trim()
    if ($local) {
        $sinPushear = @(& git -C $Repo rev-list "origin/$Ref..$local" 2>$null | Where-Object { $_ })
        if ($sinPushear.Count) {
            $copia = "refs/publish-backup/$Ref/$(Get-Date -Format 'yyyyMMdd-HHmmss')"
            & git -C $Repo update-ref $copia $local
            Write-Warning ("La rama local '$Ref' de $Repo lleva $($sinPushear.Count) commit(s) que origin no tiene; " +
                "se publica la punta de origin y quedan en $copia (git -C `"$Repo`" reset --hard $copia para recuperarlos). " +
                "Para publicarlos, pushéalos antes.")
        }
    }
    $esRama = [bool]("$(& git -C $Repo rev-parse --verify --quiet "refs/remotes/origin/$Ref")".Trim())
    if (-not $esRama -and (Test-CommitRef $Ref)) {
        $sha = "$(& git -C $Repo rev-parse --verify --quiet "${Ref}^{commit}")".Trim()
        if (-not $sha) {
            throw "El commit '$Ref' no está en $Repo tras el fetch: ¿está pusheado a alguna rama de origin?"
        }
        & git -C $Repo -c advice.detachedHead=false checkout --detach $sha | Write-Host
        if ($LASTEXITCODE) { throw "git checkout --detach $sha falló (código $LASTEXITCODE)." }
        $modo = 'commit'
    }
    else {
        & git -C $Repo checkout -B $Ref "origin/$Ref" | Write-Host
        if ($LASTEXITCODE) { throw "git checkout -B $Ref origin/$Ref falló (código $LASTEXITCODE): ¿existe la rama en origin?" }
        $modo = 'branch'
    }
    $borrados = @(& git -C $Repo -c core.quotepath=off ls-files --deleted | Where-Object { $_ })
    if ($borrados.Count) {
        Write-Host "Reponiendo $($borrados.Count) fichero(s) versionado(s) que faltaban: $(($borrados | Select-Object -First 5) -join ', ')" -ForegroundColor Yellow
        for ($i = 0; $i -lt $borrados.Count; $i += 100) {
            $lote = $borrados[$i..([Math]::Min($i + 99, $borrados.Count - 1))]
            & git -C $Repo checkout -- @lote | Write-Host
            if ($LASTEXITCODE) { throw "No se pudieron reponer los ficheros versionados borrados (código $LASTEXITCODE)." }
        }
    }
    return $modo
}

# ─── Cambiazo de carpetas (swap) ────────────────────────────────────────────
# El swap normal renombra: <site> -> <site>_previous y <site>_releasing -> <site>. Windows no deja
# renombrar una carpeta mientras otro proceso tenga abierto un fichero de dentro, aunque lo comparta
# para borrar: «Access to the path '<site>' is denied». Le pasa a las API de test, cuyo Logs\ lee el
# agente de CloudWatch, y al w3wp que aún sale aunque su grupo ya diga Stopped. Para eso hay
# reintentos y, si no bastan, el cambiazo por espejo (Invoke-SiteSwap).

function Test-FileInUseError {
    # Lo que da Windows al renombrar o escribir algo que otro proceso tiene abierto: IOException
    # («Access to the path ... is denied», «being used by another process») o
    # UnauthorizedAccessException. Una ruta que no existe no lo es.
    param([Parameter(Mandatory)]$ErrorRecord)
    $e = if ($ErrorRecord -is [System.Management.Automation.ErrorRecord]) { $ErrorRecord.Exception } else { $ErrorRecord }
    while ($e) {
        if ($e -is [System.IO.FileNotFoundException] -or $e -is [System.IO.DirectoryNotFoundException]) { return $false }
        if ($e -is [System.IO.IOException] -or $e -is [System.UnauthorizedAccessException]) { return $true }
        $e = $e.InnerException
    }
    $false
}

function Rename-ItemWithRetry {
    <#
    .SYNOPSIS
        Rename-Item con reintentos mientras la ruta esté en uso. Devuelve Renamed, Attempts y Error.
    .DESCRIPTION
        Solo reintenta los errores de fichero en uso o acceso denegado (Test-FileInUseError); cualquier
        otro se lanza al momento. Agotados los intentos no lanza: devuelve Renamed = $false con el último
        error, y decide quien llama.
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$NewName,
        [int]$Attempts = 5,
        [double]$DelaySeconds = 2
    )
    $Attempts = [Math]::Max(1, $Attempts)
    $ultimo = $null
    for ($i = 1; $i -le $Attempts; $i++) {
        try {
            Rename-Item -LiteralPath $Path -NewName $NewName -ErrorAction Stop
            return [pscustomobject]@{ Renamed = $true; Attempts = $i; Error = $null }
        }
        catch {
            if (-not (Test-FileInUseError $_)) { throw }
            $ultimo = $_.Exception.Message
            Write-Host "No se puede renombrar '$Path' (intento $i de $Attempts): $ultimo" -ForegroundColor Yellow
            if ($i -lt $Attempts -and $DelaySeconds -gt 0) { Start-Sleep -Milliseconds ([int]($DelaySeconds * 1000)) }
        }
    }
    [pscustomobject]@{ Renamed = $false; Attempts = $Attempts; Error = $ultimo }
}

function Invoke-Robocopy {
    <#
    .SYNOPSIS
        robocopy con su salida en el log. Códigos de salida: de 0 a 7 es éxito (copiado, extras, nada
        que hacer); 8 o más es que algo no se ha podido copiar o borrar, y lanza.
    #>
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][string]$What,
        [string[]]$Options = @()
    )
    $PSNativeCommandUseErrorActionPreference = $false
    # Sin barra final: dentro de comillas, «E:\site\"» escapa la comilla.
    $salida = & robocopy $Source.TrimEnd('\') $Destination.TrimEnd('\') @Options /NP /NJH /NFL /NDL
    $code = $LASTEXITCODE
    foreach ($linea in @($salida)) {
        $t = "$linea".Trim()
        if ($t) { Write-Host "    $t" -ForegroundColor DarkGray }
    }
    if ($code -ge 8) { throw "robocopy ($What) devolvió el código $code ($Source -> $Destination)." }
    $code
}

function Get-RobocopyRootExclusions {
    # /XF y /XD SOLO en la raíz: con el nombre a secas excluyen a cualquier profundidad («Web.config» se
    # saltaría Views\Web.config). Van con la ruta completa en el origen Y en el destino: con solo la del
    # origen, /MIR purga la del destino como «extra» (medido: se llevaba el Logs\ del site).
    param([string[]]$Roots, [string[]]$Files = @(), [string[]]$Folders = @())
    $o = @()
    if (@($Files).Count) { $o += '/XF'; foreach ($r in $Roots) { foreach ($f in $Files) { $o += [IO.Path]::Combine($r.TrimEnd('\'), $f) } } }
    if (@($Folders).Count) { $o += '/XD'; foreach ($r in $Roots) { foreach ($d in $Folders) { $o += [IO.Path]::Combine($r.TrimEnd('\'), $d) } } }
    $o
}

function Get-RobocopyIncludeAll {
    # Para un espejo exacto, que robocopy copie también lo que da por igual: /IS (mismo tamaño y misma
    # fecha), /IT (además, mismos atributos) y /IM («modificado»: misma fecha de escritura y distinta
    # fecha de cambio). Los «modificados» no se copian por defecto y son justo los que deja dotnet
    # publish, que conserva la fecha de escritura: un fichero distinto con el mismo tamaño y la misma
    # fecha se quedaría con la versión vieja. /IM solo existe en los robocopy que tienen esa clase
    # (Windows 10 / Server 2016 en adelante): se pasa si su ayuda lo menciona.
    if ($null -eq $script:RobocopyHasIM) {
        $PSNativeCommandUseErrorActionPreference = $false
        $script:RobocopyHasIM = ((& robocopy /?) -join "`n") -match '(?m)^\s*/IM\s+::'
    }
    if ($script:RobocopyHasIM) { @('/IS', '/IT', '/IM') } else { @('/IS', '/IT') }
}

function Get-SwapRuntimeFolders {
    # Las carpetas de ejecución de primer nivel (Logs, Upload): las que el espejo no toca.
    param([Parameter(Mandatory)][string]$Kind)
    @(Get-RuntimeFolders -Kind $Kind | ForEach-Object { ($_ -split '[\\/]')[0] } | Select-Object -Unique)
}

function Undo-SiteSwap {
    <#
    .SYNOPSIS
        Deja el site como estaba antes de un swap que ha fallado. No lanza: devuelve $true si lo ha
        dejado como estaba y, si no, dice en el log cómo hacerlo a mano.
    .DESCRIPTION
        rename: si el site no existe, <site>_previous vuelve a llamarse <site>.
        espejo: robocopy /MIR de <site>_previous sobre el site, configuración incluida, sin tocar las
        carpetas de ejecución (que no se copiaron a previous y el espejo tampoco tocó). Sin /IS /IT /IM,
        a propósito: lo que el espejo no pudo escribir (una DLL retenida) sigue igual que en previous y
        se salta, en vez de volver a fallar al intentar reescribirlo.
    #>
    param(
        [Parameter(Mandatory)][ValidateSet('rename', 'espejo')][string]$Mode,
        [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][string]$PreviousDir,
        [Parameter(Mandatory)][string]$Kind,
        [int]$RenameAttempts = 5,
        [double]$RenameDelaySeconds = 2,
        [int]$RobocopyRetries = 3,
        [int]$RobocopyWaitSeconds = 2
    )
    Write-Host "Attempting rollback ($Mode)..." -ForegroundColor Yellow
    $runtime = Get-SwapRuntimeFolders -Kind $Kind
    try {
        if ($Mode -eq 'rename') {
            if (Test-Path -LiteralPath $Destination) { Write-Host "Rollback: '$Destination' sigue en su sitio; nada que deshacer." -ForegroundColor Gray; return $true }
            if (-not (Test-Path -LiteralPath $PreviousDir)) { throw "no existe '$PreviousDir'" }
            $r = Rename-ItemWithRetry -Path $PreviousDir -NewName (Split-Path $Destination -Leaf) -Attempts $RenameAttempts -DelaySeconds $RenameDelaySeconds
            if (-not $r.Renamed) { throw $r.Error }
        }
        else {
            [void](Invoke-Robocopy -Source $PreviousDir -Destination $Destination -What 'vuelta atrás del espejo' `
                -Options (@('/MIR', "/R:$RobocopyRetries", "/W:$RobocopyWaitSeconds", '/MT:8') +
                    (Get-RobocopyRootExclusions -Roots @($PreviousDir, $Destination) -Folders $runtime)))
        }
        Write-Host "Rollback completed: '$Destination' vuelve a tener la versión anterior" -ForegroundColor Green
        return $true
    }
    catch {
        $manual = if ($Mode -eq 'rename') { "Rename-Item '$PreviousDir' '$(Split-Path $Destination -Leaf)'" }
        else { "robocopy `"$PreviousDir`" `"$Destination`" /MIR " + ((Get-RobocopyRootExclusions -Roots @($PreviousDir, $Destination) -Folders $runtime | ForEach-Object { if ($_ -like '/*') { $_ } else { "`"$_`"" } }) -join ' ') }
        Write-Host "ROLLBACK FALLIDO ($Mode): $($_.Exception.Message). A mano, con el grupo parado: $manual" -ForegroundColor Red
        return $false
    }
}

function Invoke-SiteSwap {
    <#
    .SYNOPSIS
        Activa <site>_releasing como el site: renombrando las carpetas o, si la del site no se deja,
        por espejo. Va con el grupo de aplicaciones ya parado.
    .DESCRIPTION
        Lo normal es el cambiazo por nombre: <site> -> <site>_previous y <site>_releasing -> <site>.
        Si la carpeta del site no se deja renombrar por un fichero en uso, se reintenta unas veces con
        espera corta (el w3wp que todavía sale) y, si sigue sin dejarse (el agente de CloudWatch con
        Logs\ abierto), se hace el cambiazo por espejo, como Deploy-CC-Share.ps1 del e-market:
          1. copia de la versión actual en <site>_previous, sin las carpetas de ejecución. Si algo no se
             puede leer, para aquí, con el site sin tocar: una copia incompleta no serviría para volver;
          2. robocopy /MIR de _releasing sobre el site, sin la configuración del site (Get-SiteConfigFiles)
             ni las carpetas de ejecución (Get-RuntimeFolders, Logs incluida);
          3. lo que el build traiga dentro de las carpetas de ejecución, sin borrar lo que ya hubiera;
          4. la configuración, la última, desde _releasing: es la del site con lo que viaja con el build
             (el <runtime>, el processPath del <aspNetCore>, los parches XDT), la misma que dejaría el
             rename. Un fichero de configuración que _releasing no trae se quita, como con el rename
             (solo pasa con -OverrideWebconfig, que deja su copia como .previous);
          5. se borra _releasing.
        Queda lo mismo que con el rename: el site idéntico a lo publicado, con su configuración y sus
        carpetas de ejecución (aquí, además, con su contenido). Si algo falla, el site vuelve a como
        estaba (Undo-SiteSwap) y se lanza el error. El log dice qué camino se ha tomado y por qué.
    .OUTPUTS
        Mode ('rename' | 'espejo' | 'nuevo'), Attempts (intentos de renombrar el site) y Reason (por qué
        no se ha podido renombrar, en el espejo).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][string]$ReleasingDir,
        [Parameter(Mandatory)][string]$PreviousDir,
        [Parameter(Mandatory)][string]$Kind,
        [int]$RenameAttempts = 5,
        [double]$RenameDelaySeconds = 2,
        [int]$RobocopyRetries = 3,
        [int]$RobocopyWaitSeconds = 2
    )
    $siteName = Split-Path $Destination -Leaf
    $retry = @{ RenameAttempts = $RenameAttempts; RenameDelaySeconds = $RenameDelaySeconds; RobocopyRetries = $RobocopyRetries; RobocopyWaitSeconds = $RobocopyWaitSeconds }

    # Primer publish: no hay site que apartar.
    if (-not (Test-Path -LiteralPath $Destination)) {
        $r = Rename-ItemWithRetry -Path $ReleasingDir -NewName $siteName -Attempts $RenameAttempts -DelaySeconds $RenameDelaySeconds
        if (-not $r.Renamed) { throw "No se puede activar '$ReleasingDir' como '$Destination': $($r.Error)" }
        Write-Host "Swap: '$Destination' no existía; activada la carpeta nueva" -ForegroundColor Green
        return [pscustomobject]@{ Mode = 'nuevo'; Attempts = $r.Attempts; Reason = $null }
    }

    $r = Rename-ItemWithRetry -Path $Destination -NewName (Split-Path $PreviousDir -Leaf) -Attempts $RenameAttempts -DelaySeconds $RenameDelaySeconds
    if ($r.Renamed) {
        try {
            $activo = Rename-ItemWithRetry -Path $ReleasingDir -NewName $siteName -Attempts $RenameAttempts -DelaySeconds $RenameDelaySeconds
            if (-not $activo.Renamed) { throw "No se puede activar '$ReleasingDir' como '$Destination': $($activo.Error)" }
        }
        catch {
            Write-Host "Swap por rename fallido: $($_.Exception.Message)" -ForegroundColor Red
            [void](Undo-SiteSwap -Mode rename -Destination $Destination -PreviousDir $PreviousDir -Kind $Kind @retry)
            throw
        }
        Write-Host "Swap por rename (intento $($r.Attempts) de $RenameAttempts): la versión anterior queda en '$PreviousDir'" -ForegroundColor Green
        return [pscustomobject]@{ Mode = 'rename'; Attempts = $r.Attempts; Reason = $null }
    }

    $motivo = $r.Error
    Write-Host ("No se puede renombrar '$Destination' tras $($r.Attempts) intentos ($motivo). Cambiazo por ESPEJO " +
        "desde '$ReleasingDir'. Lo habitual: un fichero del site abierto por otro proceso (el agente de CloudWatch " +
        "lee Logs\ de las API de test) o el w3wp del grupo todavía saliendo.") -ForegroundColor Yellow

    $runtime = Get-SwapRuntimeFolders -Kind $Kind
    $config = @(@(Get-SiteConfigFiles -Kind $Kind -Path $Destination) + @(Get-SiteConfigFiles -Kind $Kind -Path $ReleasingDir) | Sort-Object -Unique)
    $reintentos = @("/R:$RobocopyRetries", "/W:$RobocopyWaitSeconds", '/MT:8')

    # 1. Copia de la versión actual, para poder volver. Si falla, el site no se ha tocado.
    if (Test-Path -LiteralPath $PreviousDir) { Remove-Item -LiteralPath $PreviousDir -Recurse -Force }
    Write-Host "Espejo 1/3: copia de la versión actual en '$PreviousDir' (sin $($runtime -join ', '))..." -ForegroundColor Yellow
    try {
        [void](Invoke-Robocopy -Source $Destination -Destination $PreviousDir -What 'copia de la versión actual' `
            -Options (@('/E') + $reintentos + (Get-RobocopyRootExclusions -Roots @($Destination, $PreviousDir) -Folders $runtime)))
    }
    catch {
        Remove-Item -LiteralPath $PreviousDir -Recurse -Force -ErrorAction SilentlyContinue
        throw "No se ha podido guardar la versión actual en '$PreviousDir'; el site no se ha tocado: $($_.Exception.Message)"
    }

    try {
        # 2. Espejo exacto de lo publicado, sin la configuración ni las carpetas de ejecución. Reescribe
        # también lo que robocopy daría por igual (Get-RobocopyIncludeAll).
        $todo = Get-RobocopyIncludeAll
        Write-Host ("Espejo 2/3: robocopy /MIR $($todo -join ' ') de '$ReleasingDir' sobre '$Destination' (sin " +
            "$($config -join ', ') ni $($runtime -join ', '))...") -ForegroundColor Yellow
        [void](Invoke-Robocopy -Source $ReleasingDir -Destination $Destination -What 'espejo de la versión nueva' `
            -Options (@('/MIR') + $todo + $reintentos + (Get-RobocopyRootExclusions -Roots @($ReleasingDir, $Destination) -Files $config -Folders $runtime)))
        # 3. Lo que traiga el build dentro de las carpetas de ejecución, sin purgar.
        foreach ($d in $runtime) {
            $src = Join-Path $ReleasingDir $d
            if (Test-Path -LiteralPath $src) {
                [void](Invoke-Robocopy -Source $src -Destination (Join-Path $Destination $d) -What "$d del build" -Options (@('/E') + $todo + $reintentos))
            }
        }
        # 4. La configuración, la última: la de _releasing, la que dejaría el rename.
        Write-Host "Espejo 3/3: configuración del site desde _releasing (la del site con lo que viaja con el build)" -ForegroundColor Yellow
        foreach ($name in $config) {
            $src = Join-Path $ReleasingDir $name
            $dst = Join-Path $Destination $name
            if (Test-Path -LiteralPath $src) { Copy-Item -LiteralPath $src -Destination $dst -Force }
            elseif (Test-Path -LiteralPath $dst) {
                Remove-Item -LiteralPath $dst -Force
                Write-Host "    ${name}: no viaja en la publicación; se quita, como con el rename" -ForegroundColor Yellow
            }
        }
    }
    catch {
        Write-Host "Swap por espejo fallido: $($_.Exception.Message)" -ForegroundColor Red
        [void](Undo-SiteSwap -Mode espejo -Destination $Destination -PreviousDir $PreviousDir -Kind $Kind @retry)
        throw
    }

    # 5. La carpeta nueva ya está volcada en el site.
    try { Remove-Item -LiteralPath $ReleasingDir -Recurse -Force }
    catch { Write-Warning "No se ha podido borrar '$ReleasingDir' ($($_.Exception.Message)); lo hará la próxima publicación." }
    Write-Host "Swap por espejo: '$Destination' tiene la versión nueva; la anterior queda en '$PreviousDir'" -ForegroundColor Green
    [pscustomobject]@{ Mode = 'espejo'; Attempts = $r.Attempts; Reason = $motivo }
}

function Publish {
    param(
        [string]$ProjectPath,
        [string]$Destination,
        [string]$Environment,
        [string]$AppPoolName,
        [string]$Configuration = "Release",
        [hashtable]$MSBuildProperties = @{},
        [switch]$KeepPrevious,
        [switch]$OverrideWebconfig,
        [string]$RequestedBy,
        # Aprovisionamiento (ver Initialize-IisSite): si el entorno declara un site
        # plantilla, el site se crea la primera vez y se respeta las siguientes.
        # Se resuelven de la entrada del entorno (templateSite, hostName/siteUrl,
        # databaseMap) cuando no se pasan explícitos.
        [string]$TemplateSite,
        [string]$HostName,
        # mvc: la API que llama el site (UrlApiEconomitza). Sale del campo `apiUrl` del entorno.
        [string]$ApiUrl,
        $DatabaseMap,
        # Tipo de proyecto (ver Resolve-PublishKind): 'mvc' por defecto, 'aspnetcore'
        # para la API. Sale del campo `kind` del entorno si no se pasa.
        [string]$Kind,
        # aspnetcore: lo propio del entorno que se escribe al aprovisionar en su
        # appsettings.<entorno>.json (campo `seedAppSettings` del entorno).
        $SeedAppSettings
    )

    # Check for admin privileges
    $isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) {
        throw "This script requires administrator privileges. Please run PowerShell as Administrator."
    }

    $ErrorActionPreference = "Stop"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $swapLock = $null

    Write-Host "ENTER Publish function" -ForegroundColor Cyan
    Start-PublishPhase -Name 'preparación'

    # Rutas, pool y aprovisionamiento no indicados: se toman de la config central.
    # Con las rutas explícitas (entorno ad hoc) un entorno desconocido no es error.
    $cfg = $null
    if ($Environment -or -not $ProjectPath -or -not $Destination -or -not $AppPoolName) {
        if (-not (Get-Command Get-PublishConfig -ErrorAction SilentlyContinue)) {
            # try to dot-source config if available relative to module
            $maybeCfg = Join-Path $PSScriptRoot '..\config\config.ps1'
            if (Test-Path $maybeCfg) { . $maybeCfg }
        }

        if (Get-Command Get-PublishConfig -ErrorAction SilentlyContinue) {
            try { $cfg = Get-PublishConfig -Environment $Environment }
            catch { if (-not $ProjectPath -or -not $Destination) { throw } }
        }
    }
    if ($cfg) {
        if (-not $ProjectPath -and $cfg.origin) { $ProjectPath = $cfg.origin }
        if (-not $Destination -and $cfg.destination) { $Destination = $cfg.destination }
        if (-not $AppPoolName -and $cfg.appPool) { $AppPoolName = $cfg.appPool }
        # By convention the app pool matches the environment name; use it when not set explicitly
        if (-not $AppPoolName -and $cfg._environment) { $AppPoolName = $cfg._environment }
        if (-not $TemplateSite -and $cfg.templateSite) { $TemplateSite = [string]$cfg.templateSite }
        if (-not $HostName -and $cfg.hostName) { $HostName = [string]$cfg.hostName }
        if (-not $HostName -and $cfg.siteUrl) { $HostName = ([Uri][string]$cfg.siteUrl).Host }
        if (-not $ApiUrl -and $cfg.apiUrl) { $ApiUrl = [string]$cfg.apiUrl }
        if (-not $DatabaseMap -and $cfg.databaseMap) { $DatabaseMap = $cfg.databaseMap }
        if (-not $Kind -and $cfg.kind) { $Kind = [string]$cfg.kind }
        if (-not $SeedAppSettings -and $cfg.seedAppSettings) { $SeedAppSettings = $cfg.seedAppSettings }
    }
    if (-not $ProjectPath -or -not $Destination) {
        throw "Publish necesita ProjectPath y Destination (explícitos o por -Environment en environments.json)."
    }
    $Kind = Resolve-PublishKind $Kind

    if ($Kind -eq 'node') {
        # node.exe lo arranca el AspNetCoreModuleV2: sin él, el site respondería 500.19 a todo
        Assert-AspNetCoreModule
        $node = Get-NodeExe
        Write-Host "Using node: $node ($((& $node --version).Trim()))" -ForegroundColor Yellow
    }
    elseif ($Kind -eq 'aspnetcore') {
        $dotnet = Get-DotNet
        Write-Host "Using dotnet: $dotnet (SDK $((& $dotnet --version).Trim()))" -ForegroundColor Yellow
    }
    else {
        $msbuild = Get-MSBuild
        Write-Host "Using MSBuild: $msbuild" -ForegroundColor Yellow
    }

    $parentDir = Split-Path $Destination -Parent
    $siteName = Split-Path $Destination -Leaf

    # Default the app pool to the site (destination) name when not configured
    if (-not $AppPoolName) { $AppPoolName = $siteName }

    # Aprovisionamiento: con site plantilla declarado, el site/pool/carpeta se
    # crean si faltan (y se respetan si existen) ANTES de construir nada. El
    # nombre del site en IIS es el del entorno, como el del pool.
    if ($TemplateSite) {
        if (-not $HostName) {
            throw "El entorno declara templateSite '$TemplateSite' pero no hay hostname (campo hostName o siteUrl)."
        }
        $iisSiteName = if ($Environment) { $Environment } else { $siteName }
        Write-Host "Aprovisionando site '$iisSiteName' ($HostName) desde la plantilla '$TemplateSite'..." -ForegroundColor Yellow
        $prov = Initialize-IisSite -Name $iisSiteName -AppPoolName $AppPoolName -Destination $Destination `
            -HostName $HostName -TemplateSite $TemplateSite -DatabaseMap $DatabaseMap -Kind $Kind -SeedAppSettings $SeedAppSettings
        $AppPoolName = $prov.appPool
        if ($prov.actions.Count) { Write-Host ("Aprovisionado: " + ($prov.actions -join '; ')) -ForegroundColor Green }
        else { Write-Host "Site ya aprovisionado; nada que crear." -ForegroundColor Gray }
    }

    $releasingDir = Join-Path $parentDir "${siteName}_releasing"
    $previousDir = Join-Path $parentDir "${siteName}_previous"

    $targetWebConfig = Join-Path $Destination "web.config"
    $releasingWebConfig = Join-Path $releasingDir "web.config"

    $poolStopped = $false
    $swapCompleted = $false
    # Subaplicaciones del repo (mvc): se compilan dentro de releasing y sus grupos se paran y
    # arrancan con el del site, porque su proceso bloquea los ficheros de su carpeta.
    $subApps = @()
    $subPoolsStopped = New-Object System.Collections.Generic.List[string]
    $subPoolsStarted = $false

    try {
        Write-Host "Destination:  $Destination" -ForegroundColor Gray
        Write-Host "Releasing:    $releasingDir" -ForegroundColor Gray
        Write-Host "Previous:     $previousDir" -ForegroundColor Gray

        # Limpiar publicación temporal anterior
        if (Test-Path $releasingDir) {
            Write-Host "Removing stale releasing directory..." -ForegroundColor Yellow
            Remove-Item $releasingDir -Recurse -Force
        }

        New-Item -ItemType Directory -Path $releasingDir | Out-Null

        # Resolve ProjectPath: if it's a folder, find a .csproj inside (node: la carpeta es el repo)
        if ($Kind -eq 'node') { $projectToBuild = Join-Path $ProjectPath 'package.json' }
        elseif (Test-Path $ProjectPath -PathType Container) {
            $csproj = Get-ChildItem -Path $ProjectPath -Filter *.csproj -Recurse -File | Select-Object -First 1
            if ($csproj) { $projectToBuild = $csproj.FullName } else { throw "No .csproj found under $ProjectPath" }
        }
        else { $projectToBuild = $ProjectPath }

        # Build extra MSBuild properties passed by the caller (e.g. @{ MvcBuildViews = 'true' })
        $extraProps = @()
        foreach ($key in $MSBuildProperties.Keys) {
            $extraProps += "/p:$key=$($MSBuildProperties[$key])"
        }
        if ($extraProps.Count) {
            Write-Host "Extra MSBuild properties: $($extraProps -join ' ')" -ForegroundColor Gray
        }

        # En PowerShell 5.1, con Stop, lo que git escriba en stderr lanza: fuera de un repo, sin parche ni subaplicaciones.
        $repoRoot = $null
        try { $repoRoot = (& git -C (Split-Path $projectToBuild -Parent) rev-parse --show-toplevel 2>$null) } catch { $repoRoot = $null }
        if ($repoRoot) { $repoRoot = ([string]$repoRoot).Trim() -replace '/', '\' }

        if ($Kind -eq 'node') {
            if (-not $repoRoot) { throw "kind node: '$ProjectPath' no es una copia de trabajo git; se publica lo commiteado." }
            Start-PublishPhase -Name 'git archive'
            Write-Host "git archive into releasing directory..." -ForegroundColor Yellow
            Export-NodeApp -RepoRoot $repoRoot -OutputDir $releasingDir
            Write-Host "git archive completed" -ForegroundColor Green
            # El web.config del site gana al del repo (sus variables de entorno son la configuración);
            # del repo, cómo se arranca (processPath, arguments, hostingModel).
            $preserved = Protect-SiteSettings -Destination $Destination -ReleasingDir $releasingDir -Override:$OverrideWebconfig -Kind node
            if ($preserved) { Write-Host "Site configuration preserved: $($preserved -join ', ')" -ForegroundColor Green }
            else { Write-Host "No site configuration found; publishing the repo one (deploy\iis\web.config)" -ForegroundColor Yellow }
            $nodeDataDir = Get-NodeDataDir -Destination $Destination
            Set-NodeWebConfig -WebConfigPath $releasingWebConfig -NodeExe $node -DataDir $nodeDataDir
            Write-Host "web.config: $node, DATA_DIR $nodeDataDir" -ForegroundColor Green
            if (Add-DeployInfoStaticRoute -WebConfigPath $releasingWebConfig) {
                Write-Host "web.config: deploy-info.json served by IIS as a static file" -ForegroundColor Green
            }
            # Los secretos (clave del traspaso, cuenta de la API) llegan por el parche del entorno ({secreto:…})
            Invoke-EnvironmentWebConfigPatch -WebConfigPath $releasingWebConfig -RepoRoot $repoRoot -Environment $Environment
        }
        elseif ($Kind -eq 'aspnetcore') {
            # dotnet publish restaura los paquetes (PackageReference) de las fuentes NuGet
            # de la máquina: una privada (EconomitzaDB en el registro de GitLab) tiene que
            # estar dada de alta en un NuGet.Config que vea quien ejecuta la tarea.
            Start-PublishPhase -Name 'dotnet publish'
            Write-Host "Running dotnet publish into releasing directory..." -ForegroundColor Yellow
            $erroresBuild = New-Object System.Collections.Generic.List[string]
            & $dotnet publish $projectToBuild -c $Configuration -o $releasingDir --nologo -v minimal @extraProps |
                Write-BuildOutput -Errors $erroresBuild
            if ($LASTEXITCODE -ne 0) {
                throw "dotnet publish failed with exit code $LASTEXITCODE.$(Format-BuildErrors $erroresBuild)"
            }
            Write-Host "dotnet publish completed" -ForegroundColor Green

            # La configuración del site (web.config y appsettings*.json) gana a la del
            # build; con -OverrideWebconfig se publica la del build y la del site queda
            # como <fichero>.previous.
            $preserved = Protect-SiteSettings -Destination $Destination -ReleasingDir $releasingDir -Override:$OverrideWebconfig
            if ($OverrideWebconfig) { Write-Host "BUILD configuration PUBLISHED (-OverrideWebconfig); site copies saved as *.previous" -ForegroundColor Yellow }
            elseif ($preserved) { Write-Host "Site configuration preserved: $($preserved -join ', ')" -ForegroundColor Green }
            else { Write-Host "No site configuration found; publishing the build one" -ForegroundColor Yellow }
            if (Add-DeployInfoStaticRoute -WebConfigPath $releasingWebConfig) {
                Write-Host "web.config: deploy-info.json served by IIS as a static file" -ForegroundColor Green
            }
            # Los appsettings*.json del site se conservan: lo que una rama nueva pide en su configuración (una clave de
            # appsettings.json que el site no tiene) llega como variable de entorno del <aspNetCore>, por el parche.
            Invoke-EnvironmentWebConfigPatch -WebConfigPath $releasingWebConfig -RepoRoot $repoRoot -Environment $Environment
        }
        else {
            Write-Host "Running MSBuild publish into releasing directory..." -ForegroundColor Yellow
            Start-PublishPhase -Name 'nuget restore'
            Restore-NuGetPackages -ProjectFile $projectToBuild
            Clear-PriorBuildWrites -ProjectFile $projectToBuild

            Start-PublishPhase -Name 'msbuild'
            $erroresBuild = New-Object System.Collections.Generic.List[string]
            & $msbuild $projectToBuild `
                /p:Configuration=$Configuration `
                /p:DeployOnBuild=true `
                /p:PublishUrl="$releasingDir" `
                /p:WebPublishMethod=FileSystem `
                /p:DeployTarget=WebPublish `
                @extraProps `
                /v:minimal | Write-BuildOutput -Errors $erroresBuild

            if ($LASTEXITCODE -ne 0) {
                throw "MSBuild failed with exit code $LASTEXITCODE.$(Format-BuildErrors $erroresBuild)"
            }

            Write-Host "MSBuild publish completed" -ForegroundColor Green
            Start-PublishPhase -Name 'configuración del site'

            # web.config: por defecto se preserva el de producción; con -OverrideWebconfig
            # se publica el del repo y el de producción queda como web.config.previous.
            $webConfigResult = Protect-ProductionWebConfig -TargetWebConfig $targetWebConfig `
                -ReleasingWebConfig $releasingWebConfig -Override:$OverrideWebconfig
            switch ($webConfigResult) {
                'preserved'  { Write-Host "Production web.config preserved (repo one discarded)" -ForegroundColor Green }
                'overridden' { Write-Host "REPO web.config PUBLISHED (-OverrideWebconfig); production copy saved as web.config.previous" -ForegroundColor Yellow }
                default      { Write-Host "No production web.config found; publishing the repo one" -ForegroundColor Yellow }
            }
            # connections.config va aparte del Web.config (configSource) y en el repo
            # está gitignored: sin esto cada publish arrastraba el del ORIGEN a todos
            # los sites construidos desde él (misma BD para todos). Misma política que
            # el web.config: el del site se preserva; -OverrideWebconfig publica el del build.
            $connResult = Protect-ProductionWebConfig -TargetWebConfig (Join-Path $Destination 'connections.config') `
                -ReleasingWebConfig (Join-Path $releasingDir 'connections.config') -Override:$OverrideWebconfig
            switch ($connResult) {
                'preserved'  { Write-Host "Site connections.config preserved" -ForegroundColor Green }
                'overridden' { Write-Host "BUILD connections.config PUBLISHED (-OverrideWebconfig); site copy saved as connections.config.previous" -ForegroundColor Yellow }
            }
            # urlWeb = el host del site: los enlaces de los correos de un entorno de prueba
            # apuntan a ese entorno, como en producción, y no al localhost de la plantilla.
            if ($HostName -and (Set-WebConfigSiteHost -WebConfigPath $releasingWebConfig -HostName $HostName)) {
                Write-Host "urlWeb del web.config: $HostName" -ForegroundColor Green
            }
            if ($ApiUrl -and (Set-WebConfigApiUrl -WebConfigPath $releasingWebConfig -ApiUrl $ApiUrl)) {
                Write-Host "UrlApiEconomitza del web.config: $ApiUrl" -ForegroundColor Green
            }

            Invoke-EnvironmentWebConfigPatch -WebConfigPath $releasingWebConfig -RepoRoot $repoRoot -Environment $Environment

            # Subaplicaciones: con el web.config final del site, para que sus variables sigan a lo
            # que sirve (la misma API), y antes del sello y del manifiesto, que las incluyen.
            if ($repoRoot) { $subApps = @(Get-SubApplications -RepoRoot $repoRoot) }
            if ($subApps.Count) {
                Assert-AspNetCoreModule
                $dotnet = Get-DotNet
                foreach ($sub in $subApps) {
                    $subOut = Join-Path $releasingDir $sub.Path
                    Write-Host "Subaplicación /$($sub.Path): dotnet publish $($sub.Project)" -ForegroundColor Yellow
                    $erroresSub = New-Object System.Collections.Generic.List[string]
                    & $dotnet publish $sub.Project -c $Configuration -o $subOut --nologo -v minimal | Write-BuildOutput -Errors $erroresSub
                    if ($LASTEXITCODE -ne 0) {
                        throw "dotnet publish de la subaplicación /$($sub.Path) falló con código $LASTEXITCODE.$(Format-BuildErrors $erroresSub)"
                    }
                    if ($sub.EnvironmentVariables.Count) {
                        $dataDir = Get-SubAppDataDir -Destination $Destination -Path $sub.Path
                        $vars = [ordered]@{}
                        foreach ($name in $sub.EnvironmentVariables.Keys) {
                            $vars[$name] = Resolve-SubAppValue -Value $sub.EnvironmentVariables[$name] -SiteWebConfig $releasingWebConfig -DataDir $dataDir
                        }
                        Set-AspNetCoreEnvironmentVariables -WebConfigPath (Join-Path $subOut 'web.config') -Variables $vars
                        Write-Host "Subaplicación /$($sub.Path): $(@($vars.Keys) -join ', ')" -ForegroundColor Green
                    }
                }
            }
        }

        # Sello de versión del despliegue: viaja dentro de releasing/ y por tanto con el swap
        Start-PublishPhase -Name 'sello y manifiesto'
        $deployInfoEnv = if ($Environment) { $Environment } else { $siteName }
        $deployInfo = New-DeployInfo -ProjectPath $ProjectPath -OutputDir $releasingDir -Environment $deployInfoEnv -RequestedBy $RequestedBy
        if ($deployInfo.commit) {
            Write-Host "deploy-info.json stamped: $($deployInfo.branch)@$($deployInfo.commit) -> $deployInfoEnv" -ForegroundColor Green
        }
        # Lo publicado, fichero a fichero: Test-RemoteSiteManifest lo compara después con el site vivo.
        try { Write-Host "deploy-manifest.json stamped: $(New-DeployManifest -Dir $releasingDir) ficheros" -ForegroundColor Green }
        catch { Write-Warning "deploy-manifest.json no se ha podido sellar: $($_.Exception.Message)" }

        # Último punto en el que se atiende una cancelación: desde aquí hasta arrancar el pool, el cambio de versión
        # no se corta (Stop-DeployQueueItem lo respeta mientras exista publish-swap.lock).
        Start-PublishPhase -Name 'cambio de versión'
        $swapLock = Get-DeploySwapLockPath
        try {
            New-Item -ItemType Directory -Path (Split-Path $swapLock -Parent) -Force | Out-Null
            "$env:PUBLISHTOIIS_RUNID $((Get-Date).ToString('o'))" | Set-Content $swapLock -Encoding UTF8
        }
        catch { Write-Warning "No se ha podido marcar el cambio de versión ($swapLock): $($_.Exception.Message)" }

        # Si había un previous viejo, eliminarlo antes del swap
        if (Test-Path $previousDir) {
            Write-Host "Removing old previous directory..." -ForegroundColor Yellow
            Remove-Item $previousDir -Recurse -Force
        }

        foreach ($sub in $subApps) {
            $subPool = Get-SubAppPoolName -SitePoolName $AppPoolName -Path $sub.Path
            if (Test-IISAppPoolExists $subPool) {
                Write-Host "Stopping app pool '$subPool' (/$($sub.Path)) for final swap..." -ForegroundColor Yellow
                Stop-IISAppPool -Name $subPool
                $subPoolsStopped.Add($subPool)
            }
        }

        Write-Host "Stopping app pool '$AppPoolName' for final swap..." -ForegroundColor Yellow
        Stop-IISAppPool -Name $AppPoolName
        $poolStopped = $true

        # Destino actual a previous y la release nueva en su sitio. Si la carpeta del site no se deja
        # renombrar (un fichero abierto dentro: el agente de CloudWatch en Logs\, el w3wp que sale),
        # reintenta y, si no, cambiazo por espejo. Si falla, deja el site como estaba y lanza.
        $swap = Invoke-SiteSwap -Destination $Destination -ReleasingDir $releasingDir -PreviousDir $previousDir -Kind $Kind

        $swapCompleted = $true
        Write-Host "Directory swap completed ($($swap.Mode))" -ForegroundColor Green

        # El log de la API vive en el site: el swap estrena carpeta y, sin moverlo, cada
        # publicación borraría el de las anteriores con la carpeta previous. (En el espejo
        # Logs\ no se ha movido ni copiado a previous: no hay nada que traer.)
        if ($Kind -eq 'aspnetcore') {
            $logsPrevios = Join-Path $previousDir 'Logs'
            if ((Test-Path $logsPrevios) -and -not (Test-Path (Join-Path $Destination 'Logs'))) {
                Move-Item $logsPrevios (Join-Path $Destination 'Logs')
                Write-Host "Logs kept from the previous release" -ForegroundColor Green
            }
        }

        # La aplicacion escribe en Upload\tmp (ficheros que sube el usuario, excels
        # temporales). Esa carpeta es contenido de ejecucion: no viaja en la publicacion y el
        # swap estrena carpeta, asi que se recrea vacia y hereda los permisos del padre. Si el
        # padre no da escritura al proceso de IIS, la aplicacion crea la carpeta pero no puede
        # escribir en ella y las importaciones mueren con «Access to the path ... is denied».
        # La API escribe ademas su log en Logs\ (Serilog no avisa si no puede).
        if ($Kind -eq 'node') {
            # La carpeta de datos (espacio de trabajo, historial, log de consola) no viaja en el swap:
            # se crea una vez y su grupo escribe en ella.
            foreach ($d in @($nodeDataDir, (Join-Path $nodeDataDir 'logs'))) {
                if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
            }
            & icacls $nodeDataDir /grant "IIS AppPool\${AppPoolName}:(OI)(CI)M" | Out-Null
            if ($LASTEXITCODE -ne 0) { Write-Warning "No se pudo dar escritura a IIS AppPool\$AppPoolName en $nodeDataDir (icacls $LASTEXITCODE)." }
        }
        else { Grant-RuntimeFolderWrite -SitePath $Destination -Folders (Get-RuntimeFolders -Kind $Kind) }

        # Subaplicaciones: su grupo y su aplicación en IIS (la primera vez se crean), su carpeta de
        # datos fuera del swap con escritura para su grupo, y en marcha.
        if ($subApps.Count) {
            $iisSite = Get-IisSiteNameByPath -Destination $Destination
            foreach ($sub in $subApps) {
                $subPool = Get-SubAppPoolName -SitePoolName $AppPoolName -Path $sub.Path
                $acciones = @(Initialize-IisSubApplication -SiteName $iisSite -Path $sub.Path -PhysicalPath (Join-Path $Destination $sub.Path) -AppPoolName $subPool)
                if ($acciones.Count) { Write-Host "Subaplicación /$($sub.Path): $($acciones -join '; ')" -ForegroundColor Green }
                $dataDir = Get-SubAppDataDir -Destination $Destination -Path $sub.Path
                if (-not (Test-Path $dataDir)) { New-Item -ItemType Directory -Path $dataDir -Force | Out-Null }
                & icacls $dataDir /grant "IIS AppPool\${subPool}:(OI)(CI)M" | Out-Null
                if ($LASTEXITCODE -ne 0) { Write-Warning "No se pudo dar escritura a IIS AppPool\$subPool en $dataDir (icacls $LASTEXITCODE): /$($sub.Path) perderá las sesiones al reciclar." }
                Start-IISAppPool -Name $subPool
                Write-Host "Subaplicación /$($sub.Path) publicada en '$iisSite' con el grupo '$subPool'" -ForegroundColor Green
            }
            $subPoolsStarted = $true
        }
    }
    catch {
        Write-Host "Publish failed: $($_.Exception.Message)" -ForegroundColor Red

        # Invoke-SiteSwap ya deshace lo suyo. Red de seguridad: si aun así el site no existe y la
        # versión anterior sí, vuelve a su sitio.
        if ($poolStopped -and -not $swapCompleted -and -not (Test-Path $Destination) -and (Test-Path $previousDir)) {
            [void](Undo-SiteSwap -Mode rename -Destination $Destination -PreviousDir $previousDir -Kind $Kind)
        }

        throw
    }
    finally {
        if ($poolStopped) {
            Write-Host "Starting app pool '$AppPoolName'..." -ForegroundColor Yellow
            [void](Start-SitePoolUnlessRefreshing -Destination $Destination -AppPoolName $AppPoolName)
        }
        # Una publicación que falla a medias no deja paradas las subaplicaciones que ya estaban.
        if ($subPoolsStopped.Count -and -not $subPoolsStarted) {
            foreach ($subPool in $subPoolsStopped) {
                try { Start-IISAppPool -Name $subPool }
                catch { Write-Warning "No se pudo arrancar el grupo '$subPool': $($_.Exception.Message)" }
            }
        }

        if ($swapLock) { Remove-Item $swapLock -Force -ErrorAction SilentlyContinue }

        if ($swapCompleted -and -not $KeepPrevious) {
            if (Test-Path $previousDir) {
                Start-PublishPhase -Name 'limpieza' -NoCancelCheck
                Write-Host "Removing previous directory..." -ForegroundColor Yellow
                Remove-Item $previousDir -Recurse -Force
            }
        }

        Start-PublishPhase -Name 'fin'
        $sw.Stop()
        Write-Host ("Total execution time: {0:hh\:mm\:ss\.fff}" -f $sw.Elapsed) -ForegroundColor Cyan
    }
}

function Invoke-DeployOrder {
    <#
    .SYNOPSIS
        Ejecuta una "orden de despliegue": valida entorno/rama, hace checkout y publica.

    .DESCRIPTION
        Cuerpo compartido por el job de deploy de GitLab CI (Fase 3 del dashboard) y
        el ensayo local, para que ambos ejecuten EXACTAMENTE el mismo código.

        Por defecto es DRY-RUN: valida el entorno contra una lista blanca, valida el
        formato de la rama y resuelve el plan (repo, destino, argumentos de Publish)
        SIN tocar el repo ni publicar. Con -Execute hace fetch/checkout/pull de la
        rama en la copia de trabajo del entorno y llama a Publish (requiere admin).

        Seguridad: prod/staging quedan fuera de la lista blanca por defecto; hay que
        pasarlos explícitamente en -AllowedEnvironments para poder desplegarlos.

    .OUTPUTS
        PSCustomObject con el plan resuelto.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Environment,
        [string]$Branch = 'main',
        [string[]]$AllowedEnvironments,
        [switch]$OverrideWebconfig,
        [string]$Configuration,
        [switch]$Execute,
        [string]$RequestedBy,
        # Definicion de entorno ad hoc (worktree efimero) que viaja en la orden:
        # sustituye a la config central para ESTA ejecucion. Mismo dominio de
        # confianza: quien escribe la orden tambien puede editar environments.json.
        [psobject]$EnvironmentDef,
        # Sin fetch ni checkout: publica el arbol tal como esta, y solo si el repo ya
        # esta en $Branch. Para cuando el remoto no responde y hay que probar lo que ya
        # esta commiteado en local. No toca git, asi que no repone la rama a origin.
        [switch]$SinFetch
    )

    $ErrorActionPreference = 'Stop'

    if (-not (Get-Command Get-PublishConfig -ErrorAction SilentlyContinue)) {
        $maybeCfg = Join-Path $PSScriptRoot '..\config\config.ps1'
        if (Test-Path $maybeCfg) { . $maybeCfg }
    }

    if ($EnvironmentDef) {
        foreach ($campo in 'name', 'origin', 'destination') {
            if (-not $EnvironmentDef.$campo) { throw "EnvironmentDef sin '$campo'." }
        }
        if ($EnvironmentDef.name -ne $Environment) {
            throw "Environment '$Environment' no coincide con EnvironmentDef.name '$($EnvironmentDef.name)'."
        }
        if ($Environment -in @('prod', 'staging')) { throw "Nombre de entorno ad hoc no permitido: '$Environment'." }
        $centrales = Get-AllowedEnvironments
        if ($Environment -in $centrales) {
            throw "El entorno ad hoc '$Environment' colisiona con uno de environments.json."
        }
    }
    else {
        $AllowedEnvironments = Get-AllowedEnvironments -AllowedEnvironments $AllowedEnvironments
        if ($Environment -notin $AllowedEnvironments) {
            throw "Entorno no permitido: '$Environment'. Permitidos: $($AllowedEnvironments -join ', ')"
        }
    }
    if ($Branch -notmatch '^[A-Za-z0-9._/+\-]+$') {
        throw "Rama con formato inválido: '$Branch'"
    }

    # Pre-check de admin en modo real: fallar aquí (antes del checkout) con un
    # mensaje accionable, en vez de dejar que Publish reviente a medias.
    if ($Execute) {
        $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        if (-not $isAdmin) {
            throw ("El publish requiere privilegios de administrador (parar el app pool y swap de IIS) " +
                   "y el proceso actual NO está elevado. Arranca el dashboard/consola como administrador, " +
                   "o registra el runner con una cuenta con permisos de admin.")
        }
    }

    $cfg = if ($EnvironmentDef) { $EnvironmentDef } else { Get-PublishConfig -Environment $Environment }
    # El origin de un mvc o un aspnetcore es la carpeta del proyecto, dentro del repo; el de un node es el repo
    $repo = if ((Resolve-PublishKind $cfg.kind) -eq 'node') { $cfg.origin.TrimEnd('\', '/') } else { Split-Path ($cfg.origin.TrimEnd('\', '/')) -Parent }

    $pubArgs = @{ Environment = $Environment }
    if ($EnvironmentDef) {
        # Con entorno ad hoc, Publish recibe las rutas explicitas y no consulta
        # la config central (donde este entorno no existe).
        $pubArgs.ProjectPath = $cfg.origin
        $pubArgs.Destination = $cfg.destination
        if ($cfg.appPool) { $pubArgs.AppPoolName = $cfg.appPool }
        if ($cfg.templateSite) { $pubArgs.TemplateSite = [string]$cfg.templateSite }
        if ($cfg.hostName) { $pubArgs.HostName = [string]$cfg.hostName }
        elseif ($cfg.siteUrl) { $pubArgs.HostName = ([Uri][string]$cfg.siteUrl).Host }
        if ($cfg.databaseMap) { $pubArgs.DatabaseMap = $cfg.databaseMap }
        if ($cfg.kind) { $pubArgs.Kind = [string]$cfg.kind }
        if ($cfg.seedAppSettings) { $pubArgs.SeedAppSettings = $cfg.seedAppSettings }
    }
    $kind = Resolve-PublishKind $cfg.kind
    if ($OverrideWebconfig) { $pubArgs.OverrideWebconfig = $true }
    if ($Configuration) { $pubArgs.Configuration = $Configuration }
    if ($RequestedBy) { $pubArgs.RequestedBy = $RequestedBy }

    $plan = [pscustomobject]@{
        environment       = $Environment
        kind              = $kind
        branch            = $Branch
        checkout          = if (Test-CommitRef $Branch) { 'commit, HEAD desacoplado (si no hay rama con ese nombre)' } else { 'rama, punta de origin' }
        requestedBy       = $RequestedBy
        repo              = $repo
        origin            = $cfg.origin
        destination       = $cfg.destination
        overrideWebconfig = [bool]$OverrideWebconfig
        configuration     = if ($Configuration) { $Configuration } else { 'Release (default)' }
        provision         = if ($cfg.templateSite) { "site desde plantilla '$($cfg.templateSite)' si no existe" } else { '-' }
        mode              = if ($Execute) { 'EXECUTE' } else { 'DRY-RUN' }
    }

    Write-Host "== Plan de despliegue ==" -ForegroundColor Cyan
    ($plan | Format-List | Out-String).Trim() | Write-Host

    if (-not $Execute) {
        Write-Host "DRY-RUN: no se toca el repo ni se publica. Repite con -Execute para ejecutar." -ForegroundColor Yellow
        return $plan
    }

    Start-PublishPhase -Name 'checkout'
    Write-Host "Checkout de '$Branch' en $repo..." -ForegroundColor Yellow
    Remove-StaleGitIndexLock -Repo $repo
    # La tarea programada corre -NonInteractive con stdin nulo: un prompt de git
    # (host key SSH, credenciales, passphrase) se quedaría colgado para siempre y
    # sin rastro. Se fuerza modo batch para que falle con error visible; el host
    # key de un remoto nuevo se acepta a la primera (TOFU) y se persiste.
    $gitEnvPrev = @{ GIT_TERMINAL_PROMPT = $env:GIT_TERMINAL_PROMPT; GIT_SSH_COMMAND = $env:GIT_SSH_COMMAND }
    $env:GIT_TERMINAL_PROMPT = '0'
    if (-not $env:GIT_SSH_COMMAND) { $env:GIT_SSH_COMMAND = 'ssh -oBatchMode=yes -oStrictHostKeyChecking=accept-new' }
    try {
        if ($SinFetch) {
            $punta = Assert-SinFetchBranch -Repo $repo -Branch $Branch
            Write-Warning "sinFetch: sin git fetch ni checkout; se publica la rama local '$Branch' tal como está ($punta), con lo que tenga el árbol de trabajo."
        }
        else {
            & git -C $repo fetch --prune
            if ($LASTEXITCODE) { throw "git fetch falló (código $LASTEXITCODE). Si pide credenciales u host key, ejecuta 'git -C $repo fetch' una vez a mano con el mismo usuario. Si el remoto está caído y la rama ya está en local, la orden admite sinFetch: true." }
            # Rama: se repone a la punta de origin. SHA: HEAD desacoplado (Invoke-RefCheckout).
            $modo = Invoke-RefCheckout -Repo $repo -Ref $Branch
            Write-Host "Checkout hecho ($modo)." -ForegroundColor Gray
        }
    }
    finally {
        $env:GIT_TERMINAL_PROMPT = $gitEnvPrev.GIT_TERMINAL_PROMPT
        $env:GIT_SSH_COMMAND = $gitEnvPrev.GIT_SSH_COMMAND
    }

    Publish @pubArgs
    return $plan
}

function Get-SiteSqlTarget {
    # Servidor y BD de la cadena principal de un site, leídos de su Web.config (o
    # del connections.config al que apunte por configSource). `key` identifica la
    # BD física: dos sites con la misma key comparten base de datos.
    param(
        [Parameter(Mandatory)][string]$WebConfigPath,
        [string]$Name = 'centralcompresConnectionString'
    )
    Add-Type -AssemblyName System.Data
    $entry = Get-ConnectionStringNodes -WebConfigPath $WebConfigPath |
        Where-Object { $_.node.GetAttribute('name') -eq $Name } | Select-Object -First 1
    if (-not $entry) { return $null }
    $b = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($entry.node.GetAttribute('connectionString'))
    $ds = $b.DataSource.Trim()
    $machine = ($ds -split '[\\,]')[0].Trim()
    $instance = if ($ds -match '\\([^,]+)') { $Matches[1].Trim() } else { '' }
    if ($machine -in @('localhost', '.', '(local)', '127.0.0.1', $env:COMPUTERNAME)) { $machine = '(local)' }
    [pscustomobject]@{
        dataSource = $ds
        database   = $b.InitialCatalog
        key        = ('{0}\{1}|{2}' -f $machine, $instance, $b.InitialCatalog).ToUpperInvariant()
        configPath = $entry.path
    }
}

function Get-SiteAppPool {
    # El app pool de verdad del site (o aplicación) que sirve $Destination, leído de IIS
    # por su ruta física: los sites antiguos no siguen la convención de llamar al pool como
    # el entorno. Sin IIS a mano (sin privilegios, sin el módulo) vale la convención.
    param([Parameter(Mandatory)][string]$Destination, [string]$Fallback)
    try {
        Import-Module WebAdministration -ErrorAction Stop -WarningAction SilentlyContinue
        $ruta = [IO.Path]::GetFullPath($Destination).TrimEnd('\')
        $mismaRuta = { param($fisica) $fisica -and ([IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables([string]$fisica)).TrimEnd('\') -ieq $ruta) }
        $site = Get-ChildItem IIS:\Sites -ErrorAction Stop | Where-Object { & $mismaRuta $_.physicalPath } | Select-Object -First 1
        if ($site -and $site.applicationPool) { return [string]$site.applicationPool }
        $app = Get-WebApplication -ErrorAction Stop | Where-Object { & $mismaRuta $_.PhysicalPath } | Select-Object -First 1
        if ($app -and $app.applicationPool) { return [string]$app.applicationPool }
    }
    catch { }
    $Fallback
}

function Test-IISAppPoolExists {
    param([Parameter(Mandatory)][string]$Name)
    try { Import-Module WebAdministration -ErrorAction Stop -WarningAction SilentlyContinue; Test-Path "IIS:\AppPools\$Name" }
    catch { $false }
}

function Resolve-DbRefreshPlan {
    <#
    .SYNOPSIS
        Resuelve, sin tocar nada, qué haría un refresco de BD de un entorno: qué BD, con qué script y qué sites se paran.

    .DESCRIPTION
        El refresco NO vive en el publicador: lo hace el script del propio repo
        del site (tools\db-refresh\Sync-TestDatabase.ps1: esquema + datos desde la
        réplica, sanitización de correos y contraseñas, usuarios de test). Aquí
        solo se resuelve cómo llamarlo para un entorno:
          - script y repo: los del checkout de origen del entorno;
          - destino: la cadena del Web.config del site publicado (nunca un
            parámetro a mano);
          - credenciales de la réplica: las del checkout (gitignored) o, si no
            están, %ProgramData%\PublishToIIS\replica.connection.json;
          - sites a parar: el del entorno y cualquier otro del mismo servidor
            cuyo Web.config apunte a la MISMA base de datos, porque el refresco
            trunca tablas por debajo de todos ellos.

    .OUTPUTS
        PSCustomObject con el plan.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Environment,
        [string]$TestEmail,
        [string[]]$Tables,
        [string[]]$AllowedEnvironments,
        # Para tests: definición del entorno y del resto de entornos del servidor
        # en lugar de leerlos de environments.json.
        [psobject]$Config,
        [hashtable]$OtherEnvironments,
        [string]$DataDir
    )
    $ErrorActionPreference = 'Stop'

    if (-not $Config) {
        $allowed = Get-AllowedEnvironments -AllowedEnvironments $AllowedEnvironments
        if ($Environment -notin $allowed) {
            throw "Entorno no permitido: '$Environment'. Permitidos: $($allowed -join ', ')"
        }
        if (-not (Get-Command Get-PublishConfig -ErrorAction SilentlyContinue)) {
            $maybeCfg = Join-Path $PSScriptRoot '..\config\config.ps1'
            if (Test-Path $maybeCfg) { . $maybeCfg }
        }
        $Config = Get-PublishConfig -Environment $Environment
    }
    if ($null -eq $OtherEnvironments) {
        $OtherEnvironments = @{}
        $cfgFile = Join-Path $PSScriptRoot '..\config\environments.json'
        $all = (Get-Content $cfgFile -Raw | ConvertFrom-Json).environments
        foreach ($p in $all.PSObject.Properties) {
            if ($p.Name -ne $Environment -and $p.Name -notin @('prod', 'staging')) { $OtherEnvironments[$p.Name] = $p.Value }
        }
    }
    if (-not $Config.origin -or -not $Config.destination) { throw "El entorno '$Environment' no declara origin y destination." }

    if (-not $TestEmail -and $Config.testEmail) { $TestEmail = [string]$Config.testEmail }
    # Sin buzón en la orden ni en el entorno, el del repo: testEmail de tools/db-refresh/config.json
    # (testing@economitza.com, el común de pruebas).
    if (-not $TestEmail) {
        $repoDbRefreshConfig = Join-Path (Split-Path (([string]$Config.origin).TrimEnd('\', '/')) -Parent) 'tools\db-refresh\config.json'
        if (Test-Path $repoDbRefreshConfig) {
            try { $TestEmail = [string](Get-Content $repoDbRefreshConfig -Raw -Encoding UTF8 | ConvertFrom-Json).testEmail } catch { $TestEmail = $null }
        }
    }
    if (-not $TestEmail) {
        throw "Falta -TestEmail: es el buzón que recibirá TODO el correo que genere la copia (o 'testEmail' en el entorno o en tools/db-refresh/config.json del repo)."
    }
    if ($TestEmail -notmatch '^[^@\s]+@[^@\s]+\.[^@\s]+$') { throw "TestEmail con formato inválido: '$TestEmail'" }
    $Tables = @($Tables | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    foreach ($t in $Tables) { if ($t -notmatch '^[A-Za-z0-9_]+$') { throw "Nombre de tabla inválido: '$t'" } }

    $repo = Split-Path ([string]$Config.origin).TrimEnd('\', '/') -Parent
    $script = Join-Path $repo 'tools\db-refresh\Sync-TestDatabase.ps1'
    if (-not (Test-Path $script)) {
        throw "El checkout $repo no tiene tools\db-refresh\Sync-TestDatabase.ps1: publica antes una rama que lo incluya."
    }
    $replica = Join-Path $repo 'tools\db-refresh\replica.connection.json'
    if (-not (Test-Path $replica)) {
        $replica = Join-Path (Get-PublishDataDir -DataDir $DataDir) 'replica.connection.json'
    }
    if (-not (Test-Path $replica)) {
        throw ("Sin credenciales de la réplica en este servidor. Copia replica.connection.json (plantilla en " +
               "tools\db-refresh\replica.connection.json.template) a $(Join-Path $repo 'tools\db-refresh') o a " +
               "$(Get-PublishDataDir -DataDir $DataDir). Queda fuera de git.")
    }

    $webConfig = Join-Path ([string]$Config.destination) 'Web.config'
    if (-not (Test-Path $webConfig)) { throw "No existe ${webConfig}: el entorno tiene que estar publicado antes de refrescar su BD." }
    $target = Get-SiteSqlTarget -WebConfigPath $webConfig
    if (-not $target) { throw "$webConfig no tiene 'centralcompresConnectionString'." }

    $pool = Get-SiteAppPool -Destination ([string]$Config.destination) -Fallback $(if ($Config.appPool) { [string]$Config.appPool } else { $Environment })
    $sites = @([pscustomobject]@{ environment = $Environment; appPool = $pool; siteUrl = [string]$Config.siteUrl })
    foreach ($name in ($OtherEnvironments.Keys | Sort-Object)) {
        $o = $OtherEnvironments[$name]
        if ($Config.server -and $o.server -and $o.server -ne $Config.server) { continue }
        if (-not $o.destination) { continue }
        $wc = Join-Path ([string]$o.destination) 'Web.config'
        if (-not (Test-Path $wc)) { continue }
        $t = $null
        try { $t = Get-SiteSqlTarget -WebConfigPath $wc } catch { continue }
        if ($t -and $t.key -eq $target.key) {
            $poolDe = Get-SiteAppPool -Destination ([string]$o.destination) -Fallback $(if ($o.appPool) { [string]$o.appPool } else { $name })
            $sites += [pscustomobject]@{ environment = $name; appPool = $poolDe; siteUrl = [string]$o.siteUrl }
        }
    }

    [pscustomobject]@{
        environment        = $Environment
        repo               = $repo
        script             = $script
        replicaCredentials = $replica
        webConfig          = $webConfig
        dataSource         = $target.dataSource
        database           = $target.database
        testEmail          = $TestEmail
        tables             = $Tables
        # BD de la réplica que se copia cuando el nombre del destino no la deja deducir
        # (devecoand1_20260706): campo sourceDatabase del entorno.
        sourceDatabase     = $(if ($Config.sourceDatabase -and [string]$Config.sourceDatabase -match '^[A-Za-z0-9_]+$') { [string]$Config.sourceDatabase } else { '' })
        sites              = $sites
    }
}

function Invoke-DbRefreshOrder {
    <#
    .SYNOPSIS
        Refresca la BD de un entorno de test desde la réplica y la sanitiza (correos y contraseñas).

    .DESCRIPTION
        Ejecuta el tools\db-refresh\Sync-TestDatabase.ps1 del checkout del entorno
        contra la BD de su Web.config (ver Resolve-DbRefreshPlan). Por defecto es
        DRY-RUN: el propio script inventaría réplica y destino e imprime el plan,
        con lo que valida conexión y credenciales sin tocar nada. Con -Execute
        para los app pools de todos los sites que comparten esa BD, refresca y los
        vuelve a arrancar (también si el refresco falla) y calienta el site.

        La sanitización no es opcional: la impone el script, que se niega a
        refrescar sin ella. Las guardas de destino (solo servidores de test, nunca
        la réplica) también son suyas; aquí se añaden la lista blanca de entornos
        y que nunca se toque prod/staging.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Environment,
        [string]$TestEmail,
        [string[]]$Tables,
        [switch]$Execute,
        [string]$RequestedBy,
        [string[]]$AllowedEnvironments,
        [psobject]$Config,
        [hashtable]$OtherEnvironments,
        [string]$DataDir,
        [switch]$SkipWarmup,
        [string]$RunId = [Guid]::NewGuid().ToString()
    )
    $ErrorActionPreference = 'Stop'

    $plan = Resolve-DbRefreshPlan -Environment $Environment -TestEmail $TestEmail -Tables $Tables `
        -AllowedEnvironments $AllowedEnvironments -Config $Config -OtherEnvironments $OtherEnvironments -DataDir $DataDir
    $plan | Add-Member -NotePropertyName mode -NotePropertyValue $(if ($Execute) { 'EXECUTE' } else { 'DRY-RUN' })
    $plan | Add-Member -NotePropertyName requestedBy -NotePropertyValue $RequestedBy

    Write-Host "== Refresco de BD ==" -ForegroundColor Cyan
    Write-Host ("Entorno:  {0}  ({1})" -f $plan.environment, $plan.mode)
    Write-Host ("BD:       {0} en {1}  (de {2})" -f $plan.database, $plan.dataSource, $plan.webConfig)
    Write-Host ("Correo:   todo el de la copia irá a {0}" -f $plan.testEmail)
    Write-Host ("Script:   {0}" -f $plan.script)
    Write-Host ("Sites que comparten la BD (se paran con -Execute): {0}" -f (($plan.sites | ForEach-Object { "$($_.environment) [$($_.appPool)]" }) -join ', '))
    if ($plan.tables) { Write-Host ("Tablas:   {0}" -f ($plan.tables -join ', ')) }

    if ($Execute -and -not (Test-ProcessElevated)) {
        throw 'El refresco con -Execute para app pools de IIS y requiere un proceso elevado (la tarea Publish DbRefresh o Publish Local).'
    }

    # Las herramientas se ejecutan desde una copia fija del commit del checkout: una
    # publicación que cambie de rama a mitad no puede cambiarle la sanitización.
    $copia = New-DbRefreshSnapshot -Repo $plan.repo -Destination (Join-Path ([IO.Path]::GetTempPath()) "p2iis-dbrefresh-$RunId")
    Write-Host ("Herramientas: copia del commit {0} en {1}" -f $copia.commit, $copia.root)
    $plan | Add-Member -NotePropertyName toolsCommit -NotePropertyValue $copia.commit

    $scriptArgs = @('-TestEmail', $plan.testEmail, '-ConnectionsConfig', $plan.webConfig, '-ReplicaCredentials', $plan.replicaCredentials)
    if ($plan.sourceDatabase) { $scriptArgs += @('-SourceDatabase', $plan.sourceDatabase) }
    if ($plan.tables) { $scriptArgs += @('-Tables', ($plan.tables -join ',')) }
    if ($Execute) { $scriptArgs += '-Execute' }

    $target = Get-SiteSqlTarget -WebConfigPath $plan.webConfig
    $stopped = @()
    $locked = $false
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        if ($Execute) {
            # El candado va antes de parar nada: con él puesto, una publicación de
            # cualquiera de estos sites deja su pool parado en vez de arrancarlo.
            [void](Enter-DbRefreshLock -Key $target.key -RunId $RunId -Database $plan.database -DataDir $DataDir)
            $locked = $true
            foreach ($s in $plan.sites) {
                # Un site que comparte la BD pero cuyo pool no está en este IIS no puede
                # abortar el refresco de los demás: se avisa y se sigue.
                if (-not (Test-IISAppPoolExists -Name $s.appPool)) {
                    Write-Warning "El site $($s.environment) comparte la BD pero su app pool '$($s.appPool)' no existe en este IIS: no se para."
                    continue
                }
                Write-Host "Parando el app pool '$($s.appPool)'..." -ForegroundColor Yellow
                Stop-IISAppPool -Name $s.appPool
                $stopped += $s
            }
        }
        $exit = Invoke-DbRefreshScript -Script $copia.script -Arguments $scriptArgs
        if ($exit -ne 0) { throw "Sync-TestDatabase.ps1 terminó con código $exit (detalle en el log de la orden)." }
    }
    finally {
        # Primero se quita el candado y después se arrancan los pools: una
        # publicación que llegue entre medias arranca el suyo, y una anterior que lo
        # dejó parado lo encuentra arrancado aquí. Al revés, quedaría parado.
        if ($locked) { Exit-DbRefreshLock -Key $target.key -DataDir $DataDir }
        Remove-Item $copia.root -Recurse -Force -ErrorAction SilentlyContinue
        foreach ($s in $stopped) {
            try { Write-Host "Arrancando el app pool '$($s.appPool)'..." -ForegroundColor Yellow; Start-IISAppPool -Name $s.appPool }
            catch { Write-Warning "No se pudo arrancar '$($s.appPool)': $($_.Exception.Message)" }
        }
        $sw.Stop()
        Write-Host ("Duración del refresco: {0:hh\:mm\:ss}" -f $sw.Elapsed) -ForegroundColor Cyan
    }
    if ($Execute -and -not $SkipWarmup) {
        foreach ($s in $stopped | Where-Object { $_.siteUrl }) {
            try { Invoke-SiteWarmup -Url $s.siteUrl | Out-Null } catch { Write-Warning "Warm-up de $($s.siteUrl): $($_.Exception.Message)" }
        }
    }
    $plan | Add-Member -NotePropertyName elapsed -NotePropertyValue ('{0:hh\:mm\:ss}' -f $sw.Elapsed)
    return $plan
}

function Test-ProcessElevated {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-DbRefreshScript {
    # Lanza el script de refresco en un powershell.exe hijo: su `exit 1` no debe
    # tumbar la tarea, y su salida tiene que acabar en el transcript de la orden
    # (la de un proceso nativo no entra en Start-Transcript si no se reescribe).
    # En 5.1, 2>&1 convierte cada línea de stderr del hijo en un ErrorRecord y,
    # con ErrorActionPreference=Stop, el primero lanza: se perdería el resto de
    # la salida y el código de salida, que es lo que decide el resultado.
    param([Parameter(Mandatory)][string]$Script, [string[]]$Arguments)
    $ErrorActionPreference = 'Continue'
    & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Script @Arguments 2>&1 |
        ForEach-Object { Write-Host ([string]$_) }
    $LASTEXITCODE
}

# Dos carriles, cada uno con su cola, su drenador, su tarea elevada y su ranura de
# orden: las publicaciones van de una en una entre ellas y los refrescos de BD
# también, pero un refresco (que copia la BD entera) no frena ningún deploy.
$script:Lanes = @{
    publish   = [pscustomobject]@{ task = 'Publish Local'; drainer = 'Publish Queue Drainer'; queue = 'queue'; slot = 'publish-order' }
    dbrefresh = [pscustomobject]@{ task = 'Publish DbRefresh'; drainer = 'Publish DbRefresh Drainer'; queue = 'dbqueue'; slot = 'dbrefresh-order' }
}

function Get-Lane {
    # Tareas y ficheros de un carril.
    param([ValidateSet('publish', 'dbrefresh')][string]$Lane = 'publish', [string]$DataDir)
    $l = $script:Lanes[$Lane]
    $dir = Get-PublishDataDir -DataDir $DataDir
    [pscustomobject]@{
        name    = $Lane
        task    = $l.task
        drainer = $l.drainer
        dir     = $dir
        queue   = Join-Path $dir $l.queue
        order   = Join-Path $dir "$($l.slot).json"
        result  = Join-Path $dir "$($l.slot).result.json"
        log     = Join-Path $dir "$($l.slot).log"
    }
}

function Get-DbRefreshLane {
    # Un refresco va a su carril si la máquina tiene sus dos tareas; si no (aún sin
    # registrar), al de las publicaciones, que es como funcionaba hasta la 0.8.
    $l = $script:Lanes['dbrefresh']
    if ((Test-ScheduledTaskPresent -TaskName $l.task) -and (Test-ScheduledTaskPresent -TaskName $l.drainer)) { 'dbrefresh' } else { 'publish' }
}

function Get-DbRefreshLockPath {
    param([Parameter(Mandatory)][string]$Key, [string]$DataDir)
    $nombre = ($Key -replace '[^A-Za-z0-9_.-]', '_') + '.json'
    Join-Path (Join-Path (Get-PublishDataDir -DataDir $DataDir) 'dbrefresh-locks') $nombre
}

function Get-DbRefreshLock {
    <#
    .SYNOPSIS
        El candado de refresco de una BD, si está puesto y vivo.

    .DESCRIPTION
        Mismo criterio que los candados de worktree: lo que da vigencia al candado es
        el PID del proceso que refresca. Si ya no corre (refresco muerto a medias,
        reinicio del servidor), el candado está libre.
    #>
    param([Parameter(Mandatory)][string]$Key, [string]$DataDir)
    $p = Get-DbRefreshLockPath -Key $Key -DataDir $DataDir
    if (-not (Test-Path $p)) { return $null }
    try { $l = Get-Content $p -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return $null }
    if (-not $l.pid -or -not (Get-Process -Id ([int]$l.pid) -ErrorAction SilentlyContinue)) { return $null }
    $l
}

function Enter-DbRefreshLock {
    # Pone el candado de refresco de una BD: dos refrescos de la misma BD a la vez se
    # truncarían tablas el uno al otro.
    param(
        [Parameter(Mandatory)][string]$Key,
        [string]$RunId,
        [string]$Database,
        [string]$DataDir
    )
    $vivo = Get-DbRefreshLock -Key $Key -DataDir $DataDir
    if ($vivo) {
        throw "La BD $($vivo.database) ya se está refrescando (runId $($vivo.runId), desde $($vivo.startedAt)): no se lanza otro refresco encima."
    }
    $p = Get-DbRefreshLockPath -Key $Key -DataDir $DataDir
    New-Item -ItemType Directory -Path (Split-Path $p -Parent) -Force | Out-Null
    [pscustomobject]@{
        key = $Key; database = $Database; runId = $RunId; pid = $PID
        startedAt = (Get-Date).ToString('o')
    } | ConvertTo-Json -Compress | Set-Content $p -Encoding UTF8
    $p
}

function Exit-DbRefreshLock {
    param([Parameter(Mandatory)][string]$Key, [string]$DataDir)
    Remove-Item (Get-DbRefreshLockPath -Key $Key -DataDir $DataDir) -Force -ErrorAction SilentlyContinue
}

function Get-SiteDbRefreshLock {
    # ¿Se está refrescando ahora la BD de este site? Cualquier fallo leyendo su
    # Web.config cuenta como «no»: esto no puede tumbar una publicación.
    param([Parameter(Mandatory)][string]$Destination, [string]$DataDir)
    try {
        $t = Get-SiteSqlTarget -WebConfigPath (Join-Path $Destination 'Web.config')
        if ($t) { return Get-DbRefreshLock -Key $t.key -DataDir $DataDir }
    }
    catch { }
    $null
}

function Start-SitePoolUnlessRefreshing {
    <#
    .SYNOPSIS
        Arranca el app pool de un site tras publicar, salvo que su BD se esté refrescando.

    .DESCRIPTION
        Un refresco para los pools de todos los sites de su BD y los arranca al
        terminar. Si en medio se publica uno de ellos, arrancar su pool al acabar el
        swap pondría la aplicación contra una BD a medio cargar, y su scheduler
        escribiría durante la copia. El pool se queda parado y lo arranca el refresco.
    #>
    param([Parameter(Mandatory)][string]$Destination, [Parameter(Mandatory)][string]$AppPoolName, [string]$DataDir)
    $refresco = Get-SiteDbRefreshLock -Destination $Destination -DataDir $DataDir
    if ($refresco) {
        Write-Host ("La BD {0} se está refrescando (runId {1}): el app pool '{2}' se queda parado y lo arranca el refresco al terminar." -f $refresco.database, $refresco.runId, $AppPoolName) -ForegroundColor Yellow
        return $false
    }
    Start-IISAppPool -Name $AppPoolName
    $true
}

function New-DbRefreshSnapshot {
    <#
    .SYNOPSIS
        Copia fija de las herramientas de refresco, sacada del commit del checkout.

    .DESCRIPTION
        El checkout del servidor lo comparten todas las publicaciones y cada una hace
        `git checkout -B <rama>`. Si una cambia de rama a mitad de un refresco, el
        script leería otra versión de su configuración o de la sanitización, o no la
        encontraría: el peor desenlace es una BD de test con los correos reales. Se
        fija el commit de HEAD y se extraen de él tools\db-refresh y los .sql que
        declara su config.json; lo que no está en git (credenciales de la réplica,
        contraseña de test) se copia del árbol. Si el commit no trae la
        sanitización, no hay copia y no hay refresco.
    #>
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Destination)
    # En 5.1 el stderr de git con Stop lanzaría antes de poder leer $LASTEXITCODE.
    $ErrorActionPreference = 'Continue'

    $sha = ((& git -C $Repo rev-parse HEAD 2>$null) | Out-String).Trim()
    if ($LASTEXITCODE -or -not $sha) { throw "No se pudo leer el commit de $Repo (¿es un checkout git?)." }
    $cfgText = (& git -C $Repo show "${sha}:tools/db-refresh/config.json" 2>$null) | Out-String
    if ($LASTEXITCODE -or -not $cfgText.Trim()) { throw "El commit $sha no tiene tools/db-refresh/config.json." }
    $cfg = $cfgText | ConvertFrom-Json

    $rutas = @('tools/db-refresh') + @(@($cfg.sanitizeSqlFile, $cfg.alignSqlFile) | Where-Object { $_ })
    # La fase de IDENTITY (Repair-IdentityColumns.ps1) lee del modelo de la web qué claves genera la
    # BD (DCModel.dbml y las entidades mapeadas a mano): sin él se cae al final del refresco.
    $modelo = 'CentralCompres/Models'
    & git -C $Repo cat-file -e "${sha}:$modelo" 2>$null
    if (-not $LASTEXITCODE) { $rutas += $modelo }
    if (Test-Path $Destination) { Remove-Item $Destination -Recurse -Force }
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    $zip = Join-Path $Destination 'snapshot.zip'
    $salida = (& git -C $Repo archive --format=zip -o $zip $sha @rutas 2>&1) | Out-String
    if ($LASTEXITCODE) {
        throw "git archive falló en $sha ($($salida.Trim())): falta alguno de $($rutas -join ', '). Sin la sanitización no se refresca."
    }
    Expand-Archive -Path $zip -DestinationPath $Destination -Force
    Remove-Item $zip -Force

    foreach ($rel in @('tools/db-refresh/replica.connection.json', $cfg.testPasswordEnvFile) | Where-Object { $_ }) {
        $origen = Join-Path $Repo $rel
        if (-not (Test-Path $origen)) { continue }
        $destino = Join-Path $Destination $rel
        New-Item -ItemType Directory -Path (Split-Path $destino -Parent) -Force | Out-Null
        Copy-Item $origen $destino -Force
    }
    [pscustomobject]@{
        root   = $Destination
        script = Join-Path $Destination 'tools\db-refresh\Sync-TestDatabase.ps1'
        commit = $sha
    }
}

function Test-OrderPending {
    # ¿Sigue la orden $RunId en la ranura sin que la tarea la haya recogido? La tarea
    # la renombra a .consumed nada más arrancar.
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$RunId)
    if (-not (Test-Path $Path)) { return $false }
    try { return ((Get-Content $Path -Raw -Encoding UTF8 | ConvertFrom-Json).runId -eq $RunId) } catch { return $false }
}

function Get-DbRefreshDryRunLogPath {
    param([Parameter(Mandatory)][string]$RunId, [string]$DataDir)
    Join-Path (Join-Path (Get-PublishDataDir -DataDir $DataDir) 'logs') "dbrefresh-$RunId.log"
}

function Start-DbRefreshDryRunProcess {
    # Proceso oculto que ejecuta el dry-run (tools\Invoke-DbRefreshDryRun.ps1). Aparte
    # para poder sustituirlo en los tests.
    param([Parameter(Mandatory)][string[]]$Arguments)
    $script = Join-Path $PSScriptRoot '..\tools\Invoke-DbRefreshDryRun.ps1'
    $todos = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', "`"$script`"") + $Arguments
    Start-Process -FilePath 'powershell.exe' -ArgumentList $todos -WindowStyle Hidden | Out-Null
}

function Start-DbRefreshDryRun {
    <#
    .SYNOPSIS
        Lanza al momento, fuera de toda cola, el dry-run de un refresco de BD.

    .DESCRIPTION
        Un dry-run no para pools, no toca la BD ni necesita privilegios: no tiene por
        qué esperar detrás de un deploy ni de otro refresco. Se valida como cualquier
        orden, se marca como en marcha en results\<runId>.json y se ejecuta en un
        proceso oculto, que deja allí su resultado y su transcript en
        logs\dbrefresh-<runId>.log.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Environment,
        [string]$TestEmail,
        [string[]]$Tables,
        [string]$RequestedBy,
        [string[]]$AllowedEnvironments,
        [string]$DataDir,
        [string]$RunId = [Guid]::NewGuid().ToString()
    )
    $ErrorActionPreference = 'Stop'
    $orden = New-DbRefreshOrderBody -Environment $Environment -TestEmail $TestEmail -Tables $Tables `
        -AllowedEnvironments $AllowedEnvironments -RunId $RunId -RequestedBy $RequestedBy
    $dir = Get-PublishDataDir -DataDir $DataDir
    $rdir = Join-Path $dir 'results'
    if (-not (Test-Path $rdir)) { New-Item -ItemType Directory -Path $rdir -Force | Out-Null }
    [pscustomobject]@{
        status = 'running'; runId = $RunId; kind = 'dbrefresh'; lane = 'dryrun'
        environment = $Environment; branch = ''; requestedBy = $orden.requestedBy; execute = $false
        startedAt = (Get-Date).ToString('o')
    } | ConvertTo-Json | Set-Content (Join-Path $rdir "$RunId.json") -Encoding UTF8

    $argumentos = @('-RunId', $RunId, '-Environment', $Environment, '-DataDir', "`"$dir`"")
    if ($orden.testEmail) { $argumentos += @('-TestEmail', $orden.testEmail) }
    if ($orden.tables) { $argumentos += @('-Tables', ($orden.tables -join ',')) }
    if ($orden.requestedBy) { $argumentos += @('-RequestedBy', "`"$($orden.requestedBy)`"") }
    Start-DbRefreshDryRunProcess -Arguments $argumentos
    [pscustomobject]@{ runId = $RunId; lane = 'dryrun'; logPath = Get-DbRefreshDryRunLogPath -RunId $RunId -DataDir $dir }
}

function Write-DbRefreshOrder {
    <#
    .SYNOPSIS
        Deja escrita una orden de REFRESCO DE BD (publish-order.json, kind=dbrefresh). Sin privilegios.

    .DESCRIPTION
        Misma mecánica que Write-PublishOrder, otro tipo de orden: la tarea
        elevada 'Publish Local' la consume y ejecuta Invoke-DbRefreshOrder.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Environment,
        [string]$TestEmail,
        [string[]]$Tables,
        [switch]$Execute,
        [string[]]$AllowedEnvironments,
        [string]$DataDir,
        [string]$RunId = [Guid]::NewGuid().ToString(),
        [string]$RequestedBy,
        [ValidateSet('publish', 'dbrefresh')][string]$Lane = 'dbrefresh'
    )
    $ErrorActionPreference = 'Stop'
    $orden = New-DbRefreshOrderBody -Environment $Environment -TestEmail $TestEmail -Tables $Tables `
        -Execute:$Execute -AllowedEnvironments $AllowedEnvironments -RunId $RunId -RequestedBy $RequestedBy

    $carril = Get-Lane -Lane $Lane -DataDir $DataDir
    if (-not (Test-Path $carril.dir)) { New-Item -ItemType Directory -Path $carril.dir -Force | Out-Null }
    Remove-Item $carril.result -Force -ErrorAction SilentlyContinue
    $orderPath = $carril.order
    $orden.requestedAt = (Get-Date).ToString('o')
    [pscustomobject]$orden | ConvertTo-Json -Compress | Set-Content $orderPath -Encoding UTF8
    [pscustomobject]@{ path = $orderPath; runId = $RunId }
}

function New-DbRefreshOrderBody {
    # Validación común de una orden de refresco (orden local, cola y endpoint):
    # entorno de la lista blanca —nunca ad hoc: el destino se lee del Web.config
    # de un site ya dado de alta—, correo y tablas con formato estricto.
    param(
        [string]$Environment,
        [string]$TestEmail,
        [string[]]$Tables,
        [switch]$Execute,
        [string[]]$AllowedEnvironments,
        [string]$RunId,
        [string]$RequestedBy
    )
    if (-not $Environment) { throw "Una orden de refresco de BD necesita 'environment'." }
    $allowed = Get-AllowedEnvironments -AllowedEnvironments $AllowedEnvironments
    if ($Environment -notin $allowed) { throw "Entorno no permitido: '$Environment'. Permitidos: $($allowed -join ', ')" }
    if ($TestEmail -and $TestEmail -notmatch '^[^@\s]+@[^@\s]+\.[^@\s]+$') { throw "TestEmail con formato inválido: '$TestEmail'" }
    $Tables = @($Tables | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    foreach ($t in $Tables) { if ($t -notmatch '^[A-Za-z0-9_]+$') { throw "Nombre de tabla inválido: '$t'" } }
    [ordered]@{
        kind        = 'dbrefresh'
        environment = $Environment
        branch      = ''
        testEmail   = [string]$TestEmail
        tables      = $Tables
        execute     = [bool]$Execute
        runId       = $RunId
        requestedBy = if ($RequestedBy) { $RequestedBy } else { Get-RequesterIdentity }
    }
}

function Wait-DeployQueueItem {
    # Sigue por runId una orden encolada hasta su desenlace: informa de la
    # posición mientras espera turno y vuelca el log de la tarea mientras corre.
    param(
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][string]$DataDir,
        [int]$TimeoutSeconds = 900,
        [int]$PollSeconds = 2,
        [switch]$Quiet
    )
    $logPath = Join-Path $DataDir 'publish-order.log'
    $pos = 0
    $stamp = [datetime]::MinValue
    $anterior = ''
    $limite = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $limite) {
        $r = Get-DeployResult -RunId $RunId -DataDir $DataDir
        $estado = if ($r) { [string]$r.status } else { '' }

        if ($estado -eq 'queued' -and $estado -ne $anterior -and -not $Quiet) {
            Write-Host "  esperando turno (posición $($r.position))..." -ForegroundColor DarkGray
        }
        if ($estado -eq 'running' -and -not $Quiet) {
            $pos = Write-PublishLogTail -Path $logPath -Position $pos -Stamp ([ref]$stamp)
        }
        if ($estado -in @('ok', 'error')) {
            if (-not $Quiet) { $pos = Write-PublishLogTail -Path $logPath -Position $pos -Stamp ([ref]$stamp) }
            # Sustituida o cancelada no es un fallo: amarillo y con su nombre.
            $color = if ($estado -eq 'ok') { 'Green' } elseif ($r.outcome) { 'Yellow' } else { 'Red' }
            $etiqueta = if ($r.outcome) { [string]$r.outcome } else { $estado }
            Write-Host "RESULT: $etiqueta $($r.message)" -ForegroundColor $color
            return $r
        }
        $anterior = $estado
        Start-Sleep -Seconds $PollSeconds
    }
    throw "Tiempo agotado ($TimeoutSeconds s) esperando el resultado de la orden $RunId. Mira la cola con Get-DeployQueue."
}

function Request-DbRefresh {
    <#
    .SYNOPSIS
        Pide SIN privilegios el refresco de la BD de un entorno de test (réplica -> test + sanitización).

    .DESCRIPTION
        Encola una orden kind=dbrefresh en la misma cola FIFO que las
        publicaciones —así nunca coincide con un publish del mismo servidor— y
        espera el resultado. La tarea elevada ejecuta Invoke-DbRefreshOrder, que
        llama al tools\db-refresh\Sync-TestDatabase.ps1 del checkout del entorno
        contra la BD del Web.config del site. Sin -Execute es un DRY-RUN: el
        script inventaría réplica y destino y enseña el plan sin tocar nada.

        Con -Direct se salta la cola (lo usa el drenador, que ya ES la cola).

    .EXAMPLE
        Request-DbRefresh -Environment devecoesp1

    .EXAMPLE
        Request-DbRefresh -Environment devecoesp1 -Execute
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Environment,
        [string]$TestEmail,
        [string[]]$Tables,
        [switch]$Execute,
        [string[]]$AllowedEnvironments,
        # Sin indicar: el carril propio del refresco si la máquina lo tiene
        # registrado; si no, el de las publicaciones.
        [ValidateSet('publish', 'dbrefresh')][string]$Lane,
        [string]$TaskName,
        [string]$DrainerTaskName,
        [string]$DataDir,
        [switch]$NoWait,
        [int]$TimeoutSeconds = 3600,
        [switch]$Quiet,
        [string]$RequestedBy,
        [switch]$Direct
    )
    $ErrorActionPreference = 'Stop'
    $dir = Get-PublishDataDir -DataDir $DataDir

    # El dry-run no para pools ni escribe en la BD: se ejecuta aquí mismo, sin cola,
    # sin tarea elevada y sin esperar a nadie.
    if (-not $Execute -and -not $Direct) {
        try {
            $plan = Invoke-DbRefreshOrder -Environment $Environment -TestEmail $TestEmail -Tables $Tables `
                -AllowedEnvironments $AllowedEnvironments -RequestedBy $RequestedBy -DataDir $dir
            $sitios = ($plan.sites | ForEach-Object { $_.environment }) -join ', '
            $r = [pscustomobject]@{ status = 'ok'; kind = 'dbrefresh'; environment = $Environment; plan = $plan
                message = "DRY-RUN: plan de refresco de $($plan.database) ($($plan.dataSource)) para $Environment; sites que comparten la BD: $sitios." }
        }
        catch {
            $r = [pscustomobject]@{ status = 'error'; kind = 'dbrefresh'; environment = $Environment; message = $_.Exception.Message }
        }
        $color = if ($r.status -eq 'ok') { 'Green' } else { 'Red' }
        Write-Host "RESULT: $($r.status) $($r.message)" -ForegroundColor $color
        return $r
    }

    if (-not $Lane) { $Lane = Get-DbRefreshLane }
    $carril = Get-Lane -Lane $Lane -DataDir $dir
    if (-not $TaskName) { $TaskName = $carril.task }
    if (-not $DrainerTaskName) { $DrainerTaskName = $carril.drainer }

    if (-not $Direct -and (Test-ScheduledTaskPresent -TaskName $DrainerTaskName)) {
        $item = Add-DeployQueueItem -Kind dbrefresh -Lane $Lane -Environment $Environment -TestEmail $TestEmail -Tables $Tables `
            -Execute:$Execute -AllowedEnvironments $AllowedEnvironments -DataDir $dir -RequestedBy $RequestedBy
        $cola = if ($item.position -gt 1) { " (posición $($item.position) en la cola)" } else { '' }
        Write-Host "Refresco de BD encolado (runId $($item.runId))$cola" -ForegroundColor Gray
        Start-PublishTask -TaskName $DrainerTaskName -DataDir $dir
        if ($NoWait) { return [pscustomobject]@{ status = 'queued'; kind = 'dbrefresh'; environment = $Environment; runId = $item.runId; position = $item.position } }
        return Wait-DeployQueueItem -RunId $item.runId -DataDir $dir -TimeoutSeconds $TimeoutSeconds -Quiet:$Quiet
    }

    $order = Write-DbRefreshOrder -Lane $Lane -Environment $Environment -TestEmail $TestEmail -Tables $Tables -Execute:$Execute `
        -AllowedEnvironments $AllowedEnvironments -DataDir $dir -RequestedBy $RequestedBy
    Write-Host "Orden de refresco escrita en $($order.path) (runId $($order.runId))" -ForegroundColor Gray
    Start-PublishTask -TaskName $TaskName -DataDir $dir
    if ($NoWait) { return [pscustomobject]@{ status = 'triggered'; kind = 'dbrefresh'; environment = $Environment; runId = $order.runId } }
    $result = Wait-PublishResult -DataDir $dir -Lane $Lane -RunId $order.runId -TimeoutSeconds $TimeoutSeconds -Quiet:$Quiet `
        -OrderPath $order.path -TaskName $TaskName
    $color = if ($result.status -eq 'ok') { 'Green' } else { 'Red' }
    Write-Host "RESULT: $($result.status) $($result.message)" -ForegroundColor $color
    return $result
}

function Read-PublishOrder {
    <#
    .SYNOPSIS
        Lee y valida un fichero de orden de publicación (publish-order.json).

    .DESCRIPTION
        Formato de la orden: JSON con `environment` y `branch` obligatorios y
        opcionalmente `execute` (por defecto false = dry-run) y `overrideWebconfig`.
        La orden la escribe un proceso sin privilegios y la consume la tarea
        elevada 'Publish Local' (tools\Run-PublishOrder.ps1); esta función hace la
        validación de formato y la lista blanca de entornos / revalidación de la
        rama las aplica después Invoke-DeployOrder (defensa en profundidad).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path
    )

    if (-not (Test-Path $Path)) {
        throw "No hay orden de publicación en '$Path'."
    }
    $raw = Get-Content $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    # Tipo de orden: 'publish' (por defecto), 'update' (actualizar el propio
    # módulo en el servidor: git pull + reinstalar + reiniciar el listener),
    # 'dbrefresh' (refrescar la BD de un entorno de test desde la réplica) o
    # 'recycle' (reciclar el app pool de un entorno, sin compilar ni copiar nada).
    $kind = if ($raw.kind) { [string]$raw.kind } else { 'publish' }
    if ($kind -notin @('publish', 'update', 'dbrefresh', 'recycle')) { throw "Tipo de orden desconocido: '$kind'." }
    if ($kind -eq 'recycle') {
        if (-not $raw.environment) { throw "La orden de reciclado no indica 'environment'." }
        return [pscustomobject]@{
            kind        = 'recycle'
            environment = [string]$raw.environment
            branch      = ''
            execute     = $true
            overrideWebconfig = $false
            runId       = [string]$raw.runId
            requestedBy = [string]$raw.requestedBy
            environmentDef = $null
        }
    }
    if ($kind -eq 'dbrefresh') {
        if (-not $raw.environment) { throw "La orden de refresco no indica 'environment'." }
        return [pscustomobject]@{
            kind        = 'dbrefresh'
            environment = [string]$raw.environment
            branch      = ''
            testEmail   = [string]$raw.testEmail
            tables      = @($raw.tables | Where-Object { $_ })
            execute     = [bool]$raw.execute
            overrideWebconfig = $false
            runId       = [string]$raw.runId
            requestedBy = [string]$raw.requestedBy
            environmentDef = $null
        }
    }
    if ($kind -eq 'update') {
        return [pscustomobject]@{
            kind        = 'update'
            environment = ''
            branch      = ''
            execute     = $true
            overrideWebconfig = $false
            runId       = [string]$raw.runId
            requestedBy = [string]$raw.requestedBy
            environmentDef = $null
        }
    }
    if (-not $raw.environment) { throw "La orden no indica 'environment'." }
    if (-not $raw.branch) { throw "La orden no indica 'branch'." }
    if ($raw.branch -notmatch '^[A-Za-z0-9._/+\-]+$') {
        throw "Rama con formato inválido en la orden: '$($raw.branch)'"
    }

    if ($raw.environmentDef) {
        foreach ($campo in 'name', 'origin', 'destination') {
            if (-not $raw.environmentDef.$campo) { throw "environmentDef sin '$campo' en la orden." }
        }
        if ($raw.environmentDef.name -ne $raw.environment) {
            throw "La orden es incoherente: environment '$($raw.environment)' != environmentDef.name '$($raw.environmentDef.name)'."
        }
    }

    [pscustomobject]@{
        kind              = 'publish'
        environment       = [string]$raw.environment
        branch            = [string]$raw.branch
        execute           = [bool]$raw.execute
        overrideWebconfig = [bool]$raw.overrideWebconfig
        runId             = [string]$raw.runId
        requestedBy       = [string]$raw.requestedBy
        environmentDef    = $raw.environmentDef
        sinFetch          = [bool]$raw.sinFetch
    }
}

function Get-RequesterIdentity {
    # Quién pide la publicación, como EQUIPO\usuario del proceso actual. Es el
    # valor por defecto de -RequestedBy en toda la cadena: quien lo recibe de
    # fuera (endpoint, cola, orden) conserva el recibido y solo cae aquí si falta.
    # Linux (cliente remoto) no define COMPUTERNAME ni USERNAME.
    $equipo = if ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { [Environment]::MachineName }
    $usuario = if ($env:USERNAME) { $env:USERNAME } else { [Environment]::UserName }
    "$equipo\$usuario"
}

function Get-PublishDataDir {
    # Carpeta de intercambio entre el proceso SIN privilegios (que deja la orden)
    # y la tarea elevada 'Publish Local' (que la consume). En Linux, donde solo
    # se usa como cliente remoto (tokens\), la carpeta de datos del usuario (XDG).
    param([string]$DataDir)
    if ($DataDir) { return $DataDir }
    if ($env:ProgramData) { return Join-Path $env:ProgramData 'PublishToIIS' }
    $base = if ($env:XDG_DATA_HOME) { $env:XDG_DATA_HOME } else { Join-Path $HOME '.local/share' }
    Join-Path $base 'PublishToIIS'
}

function Get-AllowedEnvironments {
    # Lista blanca por defecto: entornos de config salvo prod/staging.
    param([string[]]$AllowedEnvironments)
    if ($AllowedEnvironments) { return $AllowedEnvironments }

    $cfgFile = Join-Path $PSScriptRoot '..\config\environments.json'
    $names = (Get-Content $cfgFile -Raw | ConvertFrom-Json).environments.PSObject.Properties.Name
    @($names | Where-Object { $_ -notin @('prod', 'staging') })
}

function Read-AdHocEnvironment {
    <#
    .SYNOPSIS
        Lee y valida un fichero de entorno ad hoc (worktrees efímeros).

    .DESCRIPTION
        Un entorno ad hoc es un JSON con la MISMA forma que una entrada de
        environments.json más su `name`: sirve para publicar desde un worktree
        efímero sin ensuciar la config central. Por convención el fichero vive en
        la raíz del propio worktree (p. ej. `.publish-env.json`).

        Reglas: `name`, `origin` y `destination` obligatorios; el nombre NO puede
        coincidir con un entorno de environments.json (para eso está la config
        central) ni ser prod/staging.

        Con -Definition valida una definición YA leída, sin fichero: es la que
        llega en el cuerpo de POST /api/publish o dentro de una orden de la cola.
        Las reglas son las mismas y se escriben UNA vez: si la validación viviera
        solo en el camino del fichero, la puerta HTTP entraría sin guardas.
    #>
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Path')][string]$Path,
        [Parameter(Mandatory, ParameterSetName = 'Definition')]$Definition
    )

    if ($PSCmdlet.ParameterSetName -eq 'Definition') {
        if (-not $Definition) { throw 'La definición de entorno ad hoc está vacía.' }
        $def = $Definition
        $origen = "entorno ad hoc '$($Definition.name)'"
    }
    else {
        if (-not (Test-Path $Path)) { throw "No existe el fichero de entorno ad hoc: '$Path'" }
        $def = Get-Content $Path -Raw -Encoding UTF8 | ConvertFrom-Json
        $origen = "El entorno ad hoc '$Path'"
    }

    foreach ($campo in 'name', 'origin', 'destination') {
        if (-not $def.$campo) { throw "$origen no define '$campo'." }
    }
    if ($def.name -in @('prod', 'staging')) { throw "Nombre de entorno ad hoc no permitido: '$($def.name)'." }

    $cfgFile = Join-Path $PSScriptRoot '..\config\environments.json'
    if (Test-Path $cfgFile) {
        $centrales = (Get-Content $cfgFile -Raw | ConvertFrom-Json).environments.PSObject.Properties.Name
        if ($def.name -in $centrales) {
            throw "El entorno ad hoc '$($def.name)' colisiona con uno de environments.json: usa la config central o cambia el nombre."
        }
    }
    return $def
}

function Write-PublishOrder {
    <#
    .SYNOPSIS
        Deja escrita una orden de publicación (publish-order.json). NO requiere privilegios.

    .DESCRIPTION
        Es la mitad sin privilegios del flujo: valida entorno y rama con las mismas
        reglas que Invoke-DeployOrder y escribe la orden que consumirá la tarea
        elevada 'Publish Local'. Cada orden lleva un `runId` que la tarea devuelve
        en el resultado, para poder distinguirlo del de la ejecución anterior.

    .OUTPUTS
        PSCustomObject con `path` (fichero de orden) y `runId`.
    #>
    [CmdletBinding()]
    param(
        [string]$Environment,
        [Parameter(Mandatory)][string]$Branch,
        [switch]$Execute,
        [switch]$OverrideWebconfig,
        [string[]]$AllowedEnvironments,
        # Entorno ad hoc para worktrees efimeros (ver Read-AdHocEnvironment): la
        # definicion viaja DENTRO de la orden y no toca environments.json.
        [string]$EnvironmentFile,
        [string]$DataDir,
        [string]$RunId = [Guid]::NewGuid().ToString(),
        [string]$RequestedBy
    )

    $ErrorActionPreference = 'Stop'

    $envDef = $null
    if ($EnvironmentFile) {
        $envDef = Read-AdHocEnvironment -Path $EnvironmentFile
        if ($Environment -and $Environment -ne $envDef.name) {
            throw "-Environment '$Environment' no coincide con el name '$($envDef.name)' de '$EnvironmentFile'."
        }
        $Environment = $envDef.name
    }
    elseif (-not $Environment) {
        throw 'Indica -Environment (config central) o -EnvironmentFile (entorno ad hoc).'
    }
    else {
        $allowed = Get-AllowedEnvironments -AllowedEnvironments $AllowedEnvironments
        if ($Environment -notin $allowed) {
            throw "Entorno no permitido: '$Environment'. Permitidos: $($allowed -join ', ')"
        }
    }
    if ($Branch -notmatch '^[A-Za-z0-9._/+\-]+$') {
        throw "Rama con formato inválido: '$Branch'"
    }

    $dir = Get-PublishDataDir -DataDir $DataDir
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    # Intento de limpiar el resultado anterior. GOTCHA: el fichero lo escribe la
    # tarea ELEVADA y con la ACL por defecto de %ProgramData% un proceso sin
    # privilegios no puede borrarlo (sí sobrescribirlo la tarea). Por eso esto es
    # best-effort y la garantía de verdad es el -Since de Wait-PublishResult.
    Remove-Item (Join-Path $dir 'publish-order.result.json') -Force -ErrorAction SilentlyContinue

    $orderPath = Join-Path $dir 'publish-order.json'
    $orden = [ordered]@{
        environment       = $Environment
        branch            = $Branch
        execute           = [bool]$Execute
        overrideWebconfig = [bool]$OverrideWebconfig
        runId             = $RunId
        requestedBy       = if ($RequestedBy) { $RequestedBy } else { Get-RequesterIdentity }
        requestedAt       = (Get-Date).ToString('o')
    }
    if ($envDef) { $orden.environmentDef = $envDef }
    [pscustomobject]$orden | ConvertTo-Json -Compress -Depth 6 | Set-Content $orderPath -Encoding UTF8

    [pscustomobject]@{ path = $orderPath; runId = $RunId }
}

function Write-UpdateOrder {
    <#
    .SYNOPSIS
        Deja escrita una orden de ACTUALIZACIÓN del módulo (publish-order.json, kind=update). Sin privilegios.

    .DESCRIPTION
        Misma mecánica que Write-PublishOrder, otro tipo de orden: la tarea
        elevada 'Publish Local' la consume y, en vez de publicar, hace
        Update-PublishToIIS (git pull + reinstalar) y reinicia el listener del
        endpoint para que cargue el código nuevo. Es lo que permite actualizar el
        publicador de un servidor sin entrar por RDP.
    #>
    [CmdletBinding()]
    param(
        [string]$DataDir,
        [string]$RunId = [Guid]::NewGuid().ToString(),
        [string]$RequestedBy
    )
    $ErrorActionPreference = 'Stop'
    $dir = Get-PublishDataDir -DataDir $DataDir
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Remove-Item (Join-Path $dir 'publish-order.result.json') -Force -ErrorAction SilentlyContinue

    $orderPath = Join-Path $dir 'publish-order.json'
    [pscustomobject]@{
        kind        = 'update'
        runId       = $RunId
        requestedBy = if ($RequestedBy) { $RequestedBy } else { Get-RequesterIdentity }
        requestedAt = (Get-Date).ToString('o')
    } | ConvertTo-Json -Compress | Set-Content $orderPath -Encoding UTF8

    [pscustomobject]@{ path = $orderPath; runId = $RunId }
}

function Start-PublishTask {
    # Dispara la tarea elevada. Se aísla en su propia función para poder
    # sustituirla en los tests y para dejar un único punto de cambio si algún día
    # el disparo llega por otra vía (runner de CI, servicio, ...).
    param(
        [string]$TaskName = 'Publish Local',
        [string]$DataDir
    )
    $out = & schtasks /run /tn $TaskName 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw ("No se pudo disparar la tarea '$TaskName' (código $LASTEXITCODE): $out. " +
               "Regístrala una vez con tools\Register-PublishLocalTask.ps1.")
    }
}

function Write-PublishLogTail {
    # Vuelca lo que la tarea haya escrito en el transcript desde la última vez.
    # Se abre con ReadWrite|Delete a propósito: el fichero lo tiene abierto
    # Start-Transcript y con el share por defecto no se podría leer en caliente.
    param(
        [string]$Path,
        [long]$Position,
        # Marca de creación del transcript que ya habíamos visto: si cambia, la
        # tarea ha empezado uno nuevo y hay que leerlo desde el principio
        [ref]$Stamp
    )

    if (-not (Test-Path $Path)) { return $Position }
    try {
        $creado = (Get-Item $Path).CreationTimeUtc
        if ($Stamp -and $Stamp.Value -ne $creado) {
            $Stamp.Value = $creado
            $Position = 0
        }

        $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read,
                              [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
        try {
            # Si el fichero ha encogido, es un transcript nuevo: volver al principio
            if ($fs.Length -lt $Position) { $Position = 0 }
            if ($fs.Length -eq $Position) { return $Position }
            [void]$fs.Seek($Position, [IO.SeekOrigin]::Begin)
            $reader = New-Object IO.StreamReader($fs)
            $texto = $reader.ReadToEnd()
            $Position = $fs.Length
        }
        finally { $fs.Dispose() }

        foreach ($linea in $texto -split "`r?`n") {
            if ($linea.Trim()) { Write-Host "  | $linea" -ForegroundColor DarkGray }
        }
    }
    catch {
        # Un fallo leyendo el log no puede tumbar la espera del resultado
        Write-Verbose "No se pudo leer el log: $($_.Exception.Message)"
    }
    return $Position
}

function Wait-PublishResult {
    <#
    .SYNOPSIS
        Espera a que la tarea elevada deje el resultado de la publicación.

    .DESCRIPTION
        Con -RunId (o, en su defecto, -Since) descarta el resultado de una
        ejecución anterior: imprescindible porque el fichero de resultado lo
        escribe la tarea elevada y quien la dispara (sin privilegios) no siempre
        puede borrarlo antes. El runId es determinista; el reloj no, con dos
        llamadas seguidas.
    #>
    [CmdletBinding()]
    param(
        [string]$DataDir,
        [string]$RunId,
        [datetime]$Since,
        [int]$TimeoutSeconds = 900,
        [int]$PollSeconds = 2,
        # La tarea escribe su consola en publish-order.log, no en la nuestra: sin
        # esto, quien la dispara se queda mirando una pantalla muda durante todo
        # el publish. Con -Quiet se calla y solo devuelve el resultado.
        [switch]$Quiet,
        [ValidateSet('publish', 'dbrefresh')][string]$Lane = 'publish',
        # Fallar rápido: la tarea renombra la orden nada más arrancar. Si al cabo de
        # -ConsumeTimeoutSeconds la orden sigue en la ranura, la tarea no ha
        # arrancado (schtasks ignora el disparo de una tarea que aún está en
        # marcha): se vuelve a disparar una vez y, si tampoco, se abandona.
        [string]$OrderPath,
        [string]$TaskName,
        [int]$ConsumeTimeoutSeconds = 60
    )

    $carril = Get-Lane -Lane $Lane -DataDir $DataDir
    $resultPath = $carril.result
    $logPath = $carril.log
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $consumeDeadline = (Get-Date).AddSeconds($ConsumeTimeoutSeconds)
    $redisparada = $false
    # Arrancar al final del log existente: lo de la ejecución anterior no es
    # nuestro y volcarlo confunde. Cuando la tarea cree su transcript, el cambio
    # de fecha de creación hace que se lea desde el principio.
    $logPos = 0
    $logStamp = [datetime]::MinValue
    if (Test-Path $logPath) {
        $logPos = (Get-Item $logPath).Length
        $logStamp = (Get-Item $logPath).CreationTimeUtc
    }
    if (-not $Quiet) { $PollSeconds = 1 }

    while ((Get-Date) -lt $deadline) {
        if (-not $Quiet) { $logPos = Write-PublishLogTail -Path $logPath -Position $logPos -Stamp ([ref]$logStamp) }
        if ($OrderPath -and $RunId -and (Get-Date) -gt $consumeDeadline -and (Test-OrderPending -Path $OrderPath -RunId $RunId)) {
            if ($redisparada -or -not $TaskName) {
                throw "La tarea '$TaskName' no ha recogido la orden $RunId ($OrderPath) ni al volver a dispararla: no está arrancando."
            }
            Write-Host "La tarea '$TaskName' no ha recogido la orden en $ConsumeTimeoutSeconds s: se vuelve a disparar." -ForegroundColor Yellow
            Wait-ScheduledTaskIdle -TaskName $TaskName -TimeoutSeconds 120
            Start-PublishTask -TaskName $TaskName -DataDir $carril.dir
            $redisparada = $true
            $consumeDeadline = (Get-Date).AddSeconds($ConsumeTimeoutSeconds)
        }
        if (Test-Path $resultPath) {
            # Pequeña espera defensiva: el fichero puede estar a medio escribir.
            try {
                $result = Get-Content $resultPath -Raw -Encoding UTF8 | ConvertFrom-Json
                $fresh = $true
                if ($RunId) {
                    $fresh = ($result.runId -eq $RunId)
                }
                elseif ($PSBoundParameters.ContainsKey('Since')) {
                    $stamp = if ($result.finishedAt) { [datetime]$result.finishedAt }
                             else { (Get-Item $resultPath).LastWriteTime }
                    $fresh = $stamp -ge $Since
                }
                if ($fresh) {
                    # Vaciar lo que la tarea escribió justo antes de terminar
                    if (-not $Quiet) { [void](Write-PublishLogTail -Path $logPath -Position $logPos -Stamp ([ref]$logStamp)) }
                    return $result
                }
            }
            catch { Start-Sleep -Milliseconds 300 }
        }
        Start-Sleep -Seconds $PollSeconds
    }

    throw "Timeout de $TimeoutSeconds s esperando el resultado en '$resultPath'. Revisa $logPath."
}

function Test-ScheduledTaskPresent {
    # ¿Existe la tarea en esta máquina? Decide si hay cola disponible o hay que
    # caer al camino directo. Se aísla para poder sustituirla en los tests.
    param([Parameter(Mandatory)][string]$TaskName)
    $null = & schtasks /query /tn $TaskName 2>&1
    return ($LASTEXITCODE -eq 0)
}

function Request-PublishQueued {
    <#
    .SYNOPSIS
        Encola la publicación en la cola FIFO y espera su resultado.

    .DESCRIPTION
        La mitad "en cola" de Request-Publish: mete el item, despierta al
        drenador y sigue el resultado por runId. El drenador procesa de una en
        una, así que varias sesiones publicando a la vez en esta máquina se
        serializan solas en lugar de pisarse la orden.

        Mientras la orden espera turno informa de su posición, y en cuanto entra
        en 'running' vuelca el log de la publicación como el camino directo: una
        espera muda no distingue "hay cola" de "se ha colgado".
    #>
    [CmdletBinding()]
    param(
        [string]$Environment,
        [Parameter(Mandatory)][string]$Branch,
        [switch]$Execute,
        [switch]$OverrideWebconfig,
        [string[]]$AllowedEnvironments,
        [string]$EnvironmentFile,
        [string]$DrainerTaskName = 'Publish Queue Drainer',
        [string]$DataDir,
        [switch]$NoWait,
        [int]$TimeoutSeconds = 900,
        [int]$PollSeconds = 2,
        [switch]$Quiet,
        [string]$RequestedBy
    )
    $ErrorActionPreference = 'Stop'

    $dir = Get-PublishDataDir -DataDir $DataDir
    $item = Add-DeployQueueItem -Environment $Environment -Branch $Branch `
        -Execute:$Execute -OverrideWebconfig:$OverrideWebconfig `
        -AllowedEnvironments $AllowedEnvironments -EnvironmentFile $EnvironmentFile `
        -DataDir $dir -RequestedBy $RequestedBy

    $cola = if ($item.position -gt 1) { " (posición $($item.position) en la cola)" } else { '' }
    Write-Host "Orden encolada (runId $($item.runId))$cola" -ForegroundColor Gray
    if (@($item.superseded).Count) {
        Write-Host "Sustituye a la que esperaba para '$Environment': $(@($item.superseded) -join ', ')" -ForegroundColor Yellow
    }
    Write-Host "Despertando al drenador '$DrainerTaskName'..." -ForegroundColor Yellow
    Start-PublishTask -TaskName $DrainerTaskName -DataDir $dir

    if ($NoWait) {
        return [pscustomobject]@{
            status      = 'queued'
            environment = $Environment
            branch      = $Branch
            runId       = $item.runId
            position    = $item.position
            logPath     = Join-Path $dir 'publish-order.log'
        }
    }

    Wait-DeployQueueItem -RunId $item.runId -DataDir $dir -TimeoutSeconds $TimeoutSeconds -PollSeconds $PollSeconds -Quiet:$Quiet
}

function Resolve-PublishRef {
    # -Branch o -Commit, uno de los dos: la referencia que viaja en la orden.
    param([string]$Branch, [string]$Commit)
    if ($Branch -and $Commit) { throw 'Indica -Branch o -Commit, no los dos.' }
    if ($Commit) {
        if (-not (Test-CommitRef $Commit)) { throw "-Commit '$Commit' no es un SHA (7 a 40 caracteres hexadecimales)." }
        return $Commit
    }
    if (-not $Branch) { throw 'Indica -Branch <rama> o -Commit <sha>.' }
    return $Branch
}

function Request-Publish {
    <#
    .SYNOPSIS
        Pide una publicación SIN privilegios: encola la orden, despierta al
        drenador y espera el resultado.

    .DESCRIPTION
        Es exactamente la llamada que hará el job de CI o el dashboard: no eleva
        nada, solo deja la orden y la dispara. Todo el trabajo con privilegios
        (checkout, MSBuild, parada del app pool y swap) lo hace la tarea.

        Por defecto la orden va a la COLA FIFO (la misma que alimenta el endpoint
        HTTP) y la despacha el drenador. Antes se escribía en `publish-order.json`,
        que es una ranura ÚNICA: dos llamadas a la vez en la misma máquina —dos
        sesiones publicando en sitios distintos— se pisaban, la primera orden no
        llegaba a ejecutarse y quien la lanzó se quedaba esperando un resultado
        que era de la otra. La cola no necesita HTTP en local: es un directorio,
        y el endpoint solo es la puerta para quien llama desde fuera.

        Con -Direct se salta la cola y se escribe la orden directamente, que es
        el camino de siempre. Lo usa el drenador (que YA es la cola) y sirve de
        respaldo donde no exista la tarea drenadora.

        Las tareas hay que registrarlas UNA vez en la máquina, con privilegios:
        tools\Register-PublishLocalTask.ps1 (con -Unattended en servidores).

    .EXAMPLE
        Request-Publish -Environment devecoand1 -Branch main_deploy-20260730 -Execute

    .EXAMPLE
        Request-Publish -Environment devecoand1 -Branch main_deploy-20260730 -NoWait
    #>
    [CmdletBinding()]
    param(
        [string]$Environment,
        [string]$Branch,
        # Alternativa a -Branch: publica ese commit (SHA de 7 a 40 hex) con HEAD
        # desacoplado, sin necesidad de rama. Viaja en el campo branch de la orden.
        [string]$Commit,
        [switch]$Execute,
        [switch]$OverrideWebconfig,
        [string[]]$AllowedEnvironments,
        # Fichero de entorno ad hoc para worktrees efimeros (convencion:
        # `.publish-env.json` en la raiz del worktree). Ver Read-AdHocEnvironment.
        [string]$EnvironmentFile,
        [string]$TaskName = 'Publish Local',
        [string]$DrainerTaskName = 'Publish Queue Drainer',
        [string]$DataDir,
        [switch]$NoWait,
        [int]$TimeoutSeconds = 900,
        # Por defecto se va volcando el log de la tarea mientras publica, para no
        # dejar la consola muda durante minutos
        [switch]$Quiet,
        [string]$RequestedBy,
        # Salta la cola y escribe la orden en la ranura única. Es lo que hace el
        # drenador, que ya ES la cola.
        [switch]$Direct
    )

    $ErrorActionPreference = 'Stop'

    $Branch = Resolve-PublishRef -Branch $Branch -Commit $Commit

    if (-not $Direct -and (Test-ScheduledTaskPresent -TaskName $DrainerTaskName)) {
        return Request-PublishQueued -Environment $Environment -Branch $Branch `
            -Execute:$Execute -OverrideWebconfig:$OverrideWebconfig `
            -AllowedEnvironments $AllowedEnvironments -EnvironmentFile $EnvironmentFile `
            -DrainerTaskName $DrainerTaskName -DataDir $DataDir -NoWait:$NoWait `
            -TimeoutSeconds $TimeoutSeconds -Quiet:$Quiet -RequestedBy $RequestedBy
    }

    $order = Write-PublishOrder -Environment $Environment -Branch $Branch `
        -Execute:$Execute -OverrideWebconfig:$OverrideWebconfig `
        -AllowedEnvironments $AllowedEnvironments -EnvironmentFile $EnvironmentFile `
        -DataDir $DataDir -RequestedBy $RequestedBy
    if (-not $Environment) { $Environment = (Get-Content $order.path -Raw | ConvertFrom-Json).environment }

    $dir = Get-PublishDataDir -DataDir $DataDir
    Write-Host "Orden escrita en $($order.path) (runId $($order.runId))" -ForegroundColor Gray
    Write-Host "Disparando la tarea '$TaskName'..." -ForegroundColor Yellow
    Start-PublishTask -TaskName $TaskName -DataDir $dir

    if ($NoWait) {
        return [pscustomobject]@{
            status      = 'triggered'
            environment = $Environment
            branch      = $Branch
            runId       = $order.runId
            orderPath   = $order.path
            logPath     = Join-Path $dir 'publish-order.log'
        }
    }

    $result = Wait-PublishResult -DataDir $dir -RunId $order.runId -TimeoutSeconds $TimeoutSeconds -Quiet:$Quiet `
        -OrderPath $order.path -TaskName $TaskName
    $color = if ($result.status -eq 'ok') { 'Green' } else { 'Red' }
    Write-Host "RESULT: $($result.status) $($result.message)" -ForegroundColor $color
    return $result
}

function Request-ModuleUpdate {
    <#
    .SYNOPSIS
        Pide, SIN privilegios, que la tarea elevada actualice el módulo en esta máquina.

    .DESCRIPTION
        Escribe la orden kind=update, dispara 'Publish Local' y espera el
        resultado. La tarea hace git fetch/pull --ff-only del repo del módulo,
        reinstala (Install.ps1) y reinicia la tarea 'Publish Endpoint' para que el
        listener cargue el código nuevo; el drenador y la propia tarea importan el
        módulo en cada ejecución, así que ya van con la versión nueva. Es la mitad
        local de Request-RemoteUpdate.

    .EXAMPLE
        Request-ModuleUpdate
    #>
    [CmdletBinding()]
    param(
        [string]$TaskName = 'Publish Local',
        [string]$DataDir,
        [switch]$NoWait,
        [int]$TimeoutSeconds = 600,
        [switch]$Quiet,
        [string]$RequestedBy
    )
    $ErrorActionPreference = 'Stop'

    $order = Write-UpdateOrder -DataDir $DataDir -RequestedBy $RequestedBy
    $dir = Get-PublishDataDir -DataDir $DataDir
    Write-Host "Orden de actualización escrita en $($order.path) (runId $($order.runId))" -ForegroundColor Gray
    Write-Host "Disparando la tarea '$TaskName'..." -ForegroundColor Yellow
    Start-PublishTask -TaskName $TaskName -DataDir $dir

    if ($NoWait) {
        return [pscustomobject]@{ status = 'triggered'; kind = 'update'; runId = $order.runId; orderPath = $order.path }
    }

    $result = Wait-PublishResult -DataDir $dir -RunId $order.runId -TimeoutSeconds $TimeoutSeconds -Quiet:$Quiet `
        -OrderPath $order.path -TaskName $TaskName
    $color = if ($result.status -eq 'ok') { 'Green' } else { 'Red' }
    Write-Host "RESULT: $($result.status) $($result.message)" -ForegroundColor $color
    return $result
}

function New-RecycleOrderBody {
    # Validación común de una orden de reciclado (orden local, cola y endpoint): solo
    # entornos de la lista blanca —nunca ad hoc ni prod/staging—, porque el app pool se
    # busca por el `destination` de un site ya dado de alta.
    param(
        [string]$Environment,
        [string[]]$AllowedEnvironments,
        [string]$RunId = [Guid]::NewGuid().ToString(),
        [string]$RequestedBy
    )
    if (-not $Environment) { throw "Una orden de reciclado necesita 'environment'." }
    $allowed = Get-AllowedEnvironments -AllowedEnvironments $AllowedEnvironments
    if ($Environment -notin $allowed) { throw "Entorno no permitido: '$Environment'. Permitidos: $($allowed -join ', ')" }
    [ordered]@{
        kind        = 'recycle'
        environment = $Environment
        branch      = ''
        execute     = $true
        runId       = $RunId
        requestedBy = if ($RequestedBy) { $RequestedBy } else { Get-RequesterIdentity }
    }
}

function Write-RecycleOrder {
    <#
    .SYNOPSIS
        Deja escrita una orden de RECICLADO del app pool de un entorno (publish-order.json, kind=recycle). Sin privilegios.

    .DESCRIPTION
        Misma mecánica que Write-UpdateOrder: la tarea elevada 'Publish Local' la
        consume y ejecuta Invoke-RecycleOrder.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Environment,
        [string[]]$AllowedEnvironments,
        [string]$DataDir,
        [string]$RunId = [Guid]::NewGuid().ToString(),
        [string]$RequestedBy
    )
    $ErrorActionPreference = 'Stop'
    $orden = New-RecycleOrderBody -Environment $Environment -AllowedEnvironments $AllowedEnvironments -RunId $RunId -RequestedBy $RequestedBy
    $dir = Get-PublishDataDir -DataDir $DataDir
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Remove-Item (Join-Path $dir 'publish-order.result.json') -Force -ErrorAction SilentlyContinue
    $orderPath = Join-Path $dir 'publish-order.json'
    $orden.requestedAt = (Get-Date).ToString('o')
    [pscustomobject]$orden | ConvertTo-Json -Compress | Set-Content $orderPath -Encoding UTF8
    [pscustomobject]@{ path = $orderPath; runId = $RunId }
}

function Invoke-RecycleOrder {
    <#
    .SYNOPSIS
        Recicla el app pool que sirve un entorno de la lista blanca (requiere admin).

    .DESCRIPTION
        El pool se busca en IIS por la ruta física del `destination` del entorno
        (Get-SiteAppPool), como al refrescar la BD: los sites antiguos no se llaman
        como su entorno. Un pool parado se arranca; uno en marcha se recicla, que es
        lo que hace falta para que una API de ASP.NET Core relea su appsettings.json
        o un e-market su Web.config sin compilar ni copiar nada.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Environment)
    $ErrorActionPreference = 'Stop'
    $root = Resolve-SiteRoot -Environment $Environment
    $cfg = Get-PublishConfig -Environment $Environment
    $pool = Get-SiteAppPool -Destination $root -Fallback $(if ($cfg.appPool) { [string]$cfg.appPool } else { $Environment })
    Import-Module WebAdministration -ErrorAction Stop -WarningAction SilentlyContinue
    if (-not (Test-Path "IIS:\AppPools\$pool")) { throw "No existe el app pool '$pool' del entorno '$Environment'." }
    $antes = [string](Get-WebAppPoolState -Name $pool).Value
    if ($antes -eq 'Started') { Restart-WebAppPool -Name $pool }
    else { Start-IISAppPool -Name $pool }
    $despues = [string](Get-WebAppPoolState -Name $pool).Value
    [pscustomobject]@{ environment = $Environment; appPool = $pool; before = $antes; after = $despues; siteUrl = [string]$cfg.siteUrl }
}

function Request-Recycle {
    <#
    .SYNOPSIS
        Pide SIN privilegios que se recicle el app pool de un entorno de esta máquina.

    .DESCRIPTION
        Encola una orden kind=recycle en la misma cola FIFO que las publicaciones
        (nunca recicla a mitad de un publish del mismo servidor) y espera el
        resultado. Con -Direct se salta la cola (lo usa el drenador, que ya ES la
        cola). Es la mitad local de Request-RemoteRecycle.

    .EXAMPLE
        Request-Recycle -Environment devecoandapi1
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Environment,
        [string[]]$AllowedEnvironments,
        [string]$TaskName = 'Publish Local',
        [string]$DrainerTaskName = 'Publish Queue Drainer',
        [string]$DataDir,
        [switch]$NoWait,
        [int]$TimeoutSeconds = 300,
        [switch]$Quiet,
        [string]$RequestedBy,
        [switch]$Direct
    )
    $ErrorActionPreference = 'Stop'
    $dir = Get-PublishDataDir -DataDir $DataDir

    if (-not $Direct -and (Test-ScheduledTaskPresent -TaskName $DrainerTaskName)) {
        $item = Add-DeployQueueItem -Kind recycle -Environment $Environment -AllowedEnvironments $AllowedEnvironments `
            -DataDir $dir -RequestedBy $RequestedBy
        $cola = if ($item.position -gt 1) { " (posición $($item.position) en la cola)" } else { '' }
        Write-Host "Reciclado de $Environment encolado (runId $($item.runId))$cola" -ForegroundColor Gray
        Start-PublishTask -TaskName $DrainerTaskName -DataDir $dir
        if ($NoWait) { return [pscustomobject]@{ status = 'queued'; kind = 'recycle'; environment = $Environment; runId = $item.runId; position = $item.position } }
        return Wait-DeployQueueItem -RunId $item.runId -DataDir $dir -TimeoutSeconds $TimeoutSeconds -Quiet:$Quiet
    }

    $order = Write-RecycleOrder -Environment $Environment -AllowedEnvironments $AllowedEnvironments -DataDir $dir -RequestedBy $RequestedBy
    Write-Host "Orden de reciclado escrita en $($order.path) (runId $($order.runId))" -ForegroundColor Gray
    Start-PublishTask -TaskName $TaskName -DataDir $dir
    if ($NoWait) { return [pscustomobject]@{ status = 'triggered'; kind = 'recycle'; environment = $Environment; runId = $order.runId } }
    $result = Wait-PublishResult -DataDir $dir -RunId $order.runId -TimeoutSeconds $TimeoutSeconds -Quiet:$Quiet `
        -OrderPath $order.path -TaskName $TaskName
    $color = if ($result.status -eq 'ok') { 'Green' } else { 'Red' }
    Write-Host "RESULT: $($result.status) $($result.message)" -ForegroundColor $color
    return $result
}

function Get-PublishToIISRepo {
    <#
    .SYNOPSIS
        Resuelve la ruta de la copia de trabajo git del módulo, sin tener que saberla.

    .DESCRIPTION
        Por orden: el parámetro -RepoPath, la variable PUBLISHTOIIS_REPO que deja
        Install.ps1 (de proceso o de máquina) y, si el módulo se ha importado
        directamente desde el repo, su propia carpeta. Si no hay nada, el error
        dice qué hacer en vez de dejar al usuario adivinando.
    #>
    [CmdletBinding()]
    param([string]$RepoPath)

    $candidates = @(
        $RepoPath
        $env:PUBLISHTOIIS_REPO
        [Environment]::GetEnvironmentVariable('PUBLISHTOIIS_REPO', 'Machine')
        # $PSScriptRoot es <repo>\src cuando se importa desde la copia de trabajo
        (Split-Path $PSScriptRoot -Parent)
    )

    foreach ($c in $candidates) {
        if ($c -and (Test-Path (Join-Path $c '.git'))) { return (Resolve-Path $c).Path }
    }

    throw ("No se encontró la copia de trabajo git del módulo. Pásala con -RepoPath, " +
           "o ejecuta Install.ps1 desde el repo una vez para fijar PUBLISHTOIIS_REPO.")
}

function Register-PublishTask {
    <#
    .SYNOPSIS
        Registra la tarea elevada 'Publish Local' sin tener que saber dónde está el repo.

    .DESCRIPTION
        Envoltorio de tools\Register-PublishLocalTask.ps1: localiza la copia de
        trabajo con Get-PublishToIISRepo y le pasa los argumentos. Es el único
        paso del flujo que necesita privilegios (el script se auto-eleva).

    .EXAMPLE
        Register-PublishTask -Unattended   # servidor: corre sin sesión iniciada
    #>
    [CmdletBinding()]
    param(
        [string]$RepoPath,
        [string]$TaskName = 'Publish Local',
        [switch]$Unattended
    )

    $repo = Get-PublishToIISRepo -RepoPath $RepoPath
    $script = Join-Path $repo 'tools\Register-PublishLocalTask.ps1'
    if (-not (Test-Path $script)) {
        throw "No se encontró $script. ¿La copia de trabajo está en una rama sin tools\?"
    }

    & $script -TaskName $TaskName -Unattended:$Unattended
}

function Update-PublishToIIS {
    <#
    .SYNOPSIS
        Actualiza el módulo: hace git fetch + pull en el repo origen y reinstala.

    .DESCRIPTION
        Localiza la copia de trabajo git (por -RepoPath o la variable de entorno
        PUBLISHTOIIS_REPO que guarda Install.ps1), trae los últimos cambios y
        ejecuta Install.ps1 para copiar la nueva versión a los módulos de PowerShell.

    .EXAMPLE
        Update-PublishToIIS

    .EXAMPLE
        Update-PublishToIIS -RepoPath 'C:\Users\me\git\PublishToIIS'
    #>
    [CmdletBinding()]
    param(
        [string]$RepoPath
    )

    $ErrorActionPreference = "Stop"

    # Parámetro explícito, PUBLISHTOIIS_REPO o el propio repo si se importó de él
    $RepoPath = Get-PublishToIISRepo -RepoPath $RepoPath

    $git = Get-Command git -ErrorAction SilentlyContinue
    if (-not $git) { throw "git no está en el PATH." }

    Write-Host "Updating repo: $RepoPath" -ForegroundColor Cyan

    & git -C $RepoPath fetch --prune
    if ($LASTEXITCODE -ne 0) { throw "git fetch falló con código $LASTEXITCODE." }

    & git -C $RepoPath pull --ff-only
    if ($LASTEXITCODE -ne 0) { throw "git pull falló con código $LASTEXITCODE." }

    Write-Host "Repo actualizado. Reinstalando módulo..." -ForegroundColor Yellow

    $installScript = Join-Path $RepoPath 'Install.ps1'
    if (-not (Test-Path $installScript)) { throw "No se encontró Install.ps1 en $RepoPath." }

    # Install.ps1 se auto-eleva (UAC) si hace falta; -NoPause evita la espera de tecla
    & $installScript -NoPause

    Write-Host "Update completado." -ForegroundColor Green
}

# ─── Endpoint HTTP de despliegue (Fase 3: disparo remoto) ────────────────────
# Un listener HTTP que corre EN el servidor destino, solo en 127.0.0.1, detrás
# de un site de IIS que hace reverse proxy (ARR) con hostname + TLS propios
# (p. ej. https://deployments-76.economitza.com). Es la mitad SIN privilegios
# del flujo, la misma que Request-Publish: escribe la orden y dispara la tarea
# elevada 'Publish Local'; todo el trabajo con privilegios lo hace la tarea.
# Ver docs\deploy-endpoint.md para el montaje completo del servidor.

function Get-ManifestVersion {
    # ModuleVersion del manifiesto leído como texto (mismo regex que
    # tools\Push-Release.ps1): no depende de Import-PowerShellDataFile ni de
    # evaluar el .psd1. $null si no se encuentra.
    param([Parameter(Mandatory)][string]$ManifestPath)
    if (-not (Test-Path $ManifestPath)) { return $null }
    $m = [regex]::Match([IO.File]::ReadAllText($ManifestPath), "ModuleVersion\s*=\s*'(\d+\.\d+\.\d+)'")
    if ($m.Success) { $m.Groups[1].Value } else { $null }
}

function Get-PublishToIISVersionInfo {
    <#
    .SYNOPSIS
        Versión, commit y rama del código del módulo que está ejecutando esta sesión.

    .DESCRIPTION
        La versión se lee del manifiesto que acompaña a ESTE fichero (el que se ha
        importado: la copia de trabajo si las tareas importan desde el repo, o la
        copia instalada). El commit y la rama salen de la copia de trabajo git si
        se localiza (Get-PublishToIISRepo). Es lo que devuelve GET /api/version y
        lo que Request-RemoteUpdate compara antes y después de actualizar.
    #>
    [CmdletBinding()]
    param([string]$RepoPath)
    $codeRoot = Split-Path $PSScriptRoot -Parent
    $version = Get-ManifestVersion -ManifestPath (Join-Path $codeRoot 'PublishToIIS.psd1')
    $repo = $null; $commit = $null; $branch = $null
    try { $repo = Get-PublishToIISRepo -RepoPath $RepoPath } catch { }
    if ($repo -and (Get-Command git -ErrorAction SilentlyContinue)) {
        $commit = [string](& git -C $repo rev-parse --short HEAD 2>$null)
        $branch = [string](& git -C $repo rev-parse --abbrev-ref HEAD 2>$null)
    }
    [pscustomobject]@{
        version  = $version
        commit   = $commit
        branch   = $branch
        codeRoot = $codeRoot
        repo     = $repo
        host     = $env:COMPUTERNAME
    }
}

function Get-DeployEndpointTokenPath {
    param([string]$DataDir)
    Join-Path (Get-PublishDataDir -DataDir $DataDir) 'api-token.txt'
}

function New-DeployEndpointToken {
    <#
    .SYNOPSIS
        Genera el token de API del endpoint y lo deja en %ProgramData%\PublishToIIS\api-token.txt.

    .DESCRIPTION
        256 bits de RNG criptográfico en hexadecimal. El fichero es la única
        credencial del endpoint: quien lo tenga puede ordenar despliegues, así
        que se copia UNA vez al cliente (variable PUBLISHTOIIS_API_TOKEN o
        remote-api-token.txt) y no viaja por ningún otro canal. Con -Force se
        rota (el token anterior deja de valer en cuanto el listener se reinicia).
    #>
    [CmdletBinding()]
    param(
        [string]$DataDir,
        [switch]$Force
    )
    $ErrorActionPreference = 'Stop'
    $path = Get-DeployEndpointTokenPath -DataDir $DataDir
    if ((Test-Path $path) -and -not $Force) {
        throw "Ya existe un token en '$path'. Repite con -Force para rotarlo."
    }
    $dir = Split-Path $path -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    $bytes = New-Object byte[] 32
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    $token = -join ($bytes | ForEach-Object { $_.ToString('x2') })
    Set-Content -Path $path -Value $token -Encoding Ascii -NoNewline
    $token
}

function Get-DeployEndpointToken {
    [CmdletBinding()]
    param([string]$DataDir)
    $path = Get-DeployEndpointTokenPath -DataDir $DataDir
    if (-not (Test-Path $path)) {
        throw "No hay token de API en '$path'. Genera uno con New-DeployEndpointToken."
    }
    (Get-Content $path -Raw).Trim()
}

function Test-DeployEndpointToken {
    # Comparación en tiempo constante: se comparan los SHA-256 de ambos tokens
    # byte a byte sin cortocircuito, de modo que el tiempo no dependa de en qué
    # posición difieren.
    param([string]$Presented, [string]$Expected)
    if (-not $Presented -or -not $Expected) { return $false }
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $a = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Presented))
        $b = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Expected))
    }
    finally { $sha.Dispose() }
    $diff = 0
    for ($i = 0; $i -lt $a.Length; $i++) { $diff = $diff -bor ($a[$i] -bxor $b[$i]) }
    $diff -eq 0
}

function Add-DeployQueueItem {
    <#
    .SYNOPSIS
        Encola una orden de despliegue (no publica: la deja en la cola FIFO).

    .DESCRIPTION
        El endpoint nunca rechaza por "hay otra en marcha": mete cada orden en
        %ProgramData%\PublishToIIS\queue como un fichero cuyo nombre empieza por
        timestamp ordenable, de modo que el orden lexicográfico ES el orden de
        llegada. El drenador (Invoke-DeployQueueDrain) las procesa de una en una.
        Valida entorno (lista blanca) y rama con las mismas reglas del resto del
        flujo antes de encolar nada. Una publicación con -Execute sustituye a las
        que esperan turno para el mismo entorno (su resultado queda con outcome
        superseded); la que ya corre sigue.

    .OUTPUTS
        PSCustomObject con `runId`, `position` (1 = primera de la cola), `path` y
        `superseded` (los runId que ha sustituido).
    #>
    [CmdletBinding()]
    param(
        [string]$Environment,
        [string]$Branch,
        [switch]$Execute,
        [switch]$OverrideWebconfig,
        [string[]]$AllowedEnvironments,
        [string]$DataDir,
        [string]$RunId = [Guid]::NewGuid().ToString(),
        [string]$RequestedBy,
        # Entorno ad hoc de un worktree efímero: por fichero o ya leído. La
        # definición viaja DENTRO del item de la cola, igual que en la orden
        # local, para que estos entornos no tengan que darse de alta en
        # environments.json solo por pasar por la cola.
        [string]$EnvironmentFile,
        $EnvironmentDef,
        # 'publish' (entorno + rama), 'update' (actualizar el módulo del
        # servidor; sin entorno ni rama) o 'dbrefresh' (refrescar la BD de un
        # entorno). Van por la MISMA cola: así nunca se actualiza el módulo ni se
        # truncan tablas a mitad de una publicación.
        # 'recycle' (reciclar el app pool de un entorno de la lista blanca) también.
        [ValidateSet('publish', 'update', 'dbrefresh', 'recycle')][string]$Kind = 'publish',
        # Solo kind=dbrefresh: buzón de la sanitización y tablas concretas.
        [string]$TestEmail,
        [string[]]$Tables,
        # Carril: sin indicar, el refresco va al suyo si la máquina lo tiene y el
        # resto, al de las publicaciones.
        [ValidateSet('publish', 'dbrefresh')][string]$Lane
    )
    $ErrorActionPreference = 'Stop'
    if (-not $Lane) { $Lane = if ($Kind -eq 'dbrefresh') { Get-DbRefreshLane } else { 'publish' } }
    if ($Lane -eq 'dbrefresh' -and $Kind -ne 'dbrefresh') { throw "El carril de refresco solo admite órdenes dbrefresh." }

    $envDef = $null
    $refresh = $null
    if ($Kind -eq 'dbrefresh') {
        $refresh = New-DbRefreshOrderBody -Environment $Environment -TestEmail $TestEmail -Tables $Tables `
            -Execute:$Execute -AllowedEnvironments $AllowedEnvironments -RunId $RunId -RequestedBy $RequestedBy
        $Branch = ''
        $OverrideWebconfig = $false
    }
    elseif ($Kind -eq 'publish') {
        if ($EnvironmentFile) { $envDef = Read-AdHocEnvironment -Path $EnvironmentFile }
        elseif ($EnvironmentDef) { $envDef = Read-AdHocEnvironment -Definition $EnvironmentDef }

        if ($envDef) {
            if ($Environment -and $Environment -ne $envDef.name) {
                throw "-Environment '$Environment' no coincide con el name '$($envDef.name)' del entorno ad hoc."
            }
            $Environment = $envDef.name
        }
        if (-not $Environment -or -not $Branch) { throw "Una orden de publicación necesita 'environment' y 'branch'." }
        # Un entorno ad hoc ya ha pasado sus propias guardas (nunca prod/staging,
        # sin colisionar con la config central): la lista blanca es de la config.
        if (-not $envDef) {
            $allowed = Get-AllowedEnvironments -AllowedEnvironments $AllowedEnvironments
            if ($Environment -notin $allowed) {
                throw "Entorno no permitido: '$Environment'. Permitidos: $($allowed -join ', ')"
            }
        }
        if ($Branch -notmatch '^[A-Za-z0-9._/+\-]+$') {
            throw "Rama con formato inválido: '$Branch'"
        }
    }
    elseif ($Kind -eq 'recycle') {
        $null = New-RecycleOrderBody -Environment $Environment -AllowedEnvironments $AllowedEnvironments
        $Branch = ''
        $Execute = $true
        $OverrideWebconfig = $false
    }
    else {
        $Environment = ''
        $Branch = ''
        $Execute = $true
        $OverrideWebconfig = $false
    }

    $qdir = (Get-Lane -Lane $Lane -DataDir $DataDir).queue
    if (-not (Test-Path $qdir)) { New-Item -ItemType Directory -Path $qdir -Force | Out-Null }

    Use-DeployQueueLock -Queue $qdir {
        # Una publicación de verdad sustituye a las que esperan para el mismo entorno: lleva lo último, y publicar
        # también las anteriores solo alarga la cola (el 30/11/2026 una rama ya integrada en next ocupó media hora el
        # 76 delante de la publicación de next en el mismo entorno). La que ya corre no se toca; un dry-run no
        # sustituye a nada.
        $sustituidas = @()
        if ($Kind -eq 'publish' -and $Execute) {
            $sustituidas = @(Get-ChildItem $qdir -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object Name | ForEach-Object {
                try { $o = Get-Content $_.FullName -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return }
                $k = if ($o.kind) { [string]$o.kind } else { 'publish' }
                if ($k -ne 'publish' -or [string]$o.environment -ne [string]$Environment) { return }
                if (Test-DeployRunning -RunId ([string]$o.runId) -DataDir $DataDir) { return }
                Remove-Item $_.FullName -Force
                Write-DeployOutcome -Order $o -Outcome superseded -DataDir $DataDir -Extra @{ supersededBy = $RunId } `
                    -Message ("Sustituida por la publicación de '{0}' en {1} encolada después (runId {2}): esta no se ha publicado." -f $Branch, $Environment, $RunId)
                [string]$o.runId
            })
        }
        $ahead = @(Get-ChildItem $qdir -Filter '*.json' -File -ErrorAction SilentlyContinue).Count

        # Orden FIFO por contador persistente, no por reloj: la resolución de
        # DateTime en Windows (~15 ms) haría colisionar dos altas seguidas y el
        # tiebreak por runId (aleatorio) romperia el orden de llegada. El contador es
        # monótono, y el candado de la cola evita que dos altas lo lean a la vez.
        $seqFile = Join-Path $qdir '.seq'
        $seq = 0
        if (Test-Path $seqFile) { [void][int]::TryParse((Get-Content $seqFile -Raw).Trim(), [ref]$seq) }
        $seq++
        Set-Content $seqFile -Value $seq -Encoding Ascii
        # El prefijo cero-rellenado ordena lexicográficamente igual que numéricamente.
        $file = Join-Path $qdir ('{0:000000000000}-{1}.json' -f $seq, $RunId)
        $item = [ordered]@{
            kind              = $Kind
            lane              = $Lane
            environment       = [string]$Environment
            branch            = [string]$Branch
            execute           = [bool]$Execute
            overrideWebconfig = [bool]$OverrideWebconfig
            runId             = $RunId
            queuedAt          = (Get-Date).ToString('o')
            requestedBy       = if ($RequestedBy) { $RequestedBy } else { Get-RequesterIdentity }
        }
        if ($envDef) { $item.environmentDef = $envDef }
        if ($refresh) { $item.testEmail = $refresh.testEmail; $item.tables = $refresh.tables }
        [pscustomobject]$item | ConvertTo-Json -Compress -Depth 6 | Set-Content $file -Encoding UTF8

        [pscustomobject]@{ runId = $RunId; position = $ahead + 1; path = $file; lane = $Lane; superseded = $sustituidas }
    }
}

function Get-DeployQueue {
    # Cola pendiente, en orden de proceso (position 1 = la siguiente en salir).
    # Cada carril con su orden: position 1 es la siguiente en salir de SU cola.
    [CmdletBinding()]
    param([string]$DataDir, [ValidateSet('publish', 'dbrefresh')][string]$Lane)
    $carriles = if ($Lane) { @($Lane) } else { @('publish', 'dbrefresh') }
    foreach ($c in $carriles) {
        $qdir = (Get-Lane -Lane $c -DataDir $DataDir).queue
        if (-not (Test-Path $qdir)) { continue }
        $i = 0
        Get-ChildItem $qdir -Filter '*.json' -File | Sort-Object Name | ForEach-Object {
            try { $o = Get-Content $_.FullName -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return }
            $i++
            [pscustomobject]@{
                position = $i; lane = $c; runId = $o.runId; kind = $(if ($o.kind) { [string]$o.kind } else { 'publish' })
                environment = $o.environment; branch = $o.branch; execute = [bool]$o.execute
                queuedAt = $o.queuedAt; requestedBy = $o.requestedBy
            }
        }
    }
}

function Get-DeployResult {
    <#
    .SYNOPSIS
        Estado de un despliegue por runId: encolado, en marcha o terminado.

    .DESCRIPTION
        El drenador escribe results\<runId>.json (status running -> ok/error).
        Si aún no existe, se busca el runId en la cola para devolver 'queued' con
        su posición. Null si no se conoce ese runId (404 en el endpoint).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RunId,
        [string]$DataDir
    )
    $dir = Get-PublishDataDir -DataDir $DataDir
    $resultFile = Join-Path $dir "results\$RunId.json"
    if (Test-Path $resultFile) {
        try { return Get-Content $resultFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
    }
    foreach ($q in (Get-DeployQueue -DataDir $dir)) {
        if ($q.runId -eq $RunId) {
            return [pscustomobject]@{
                status = 'queued'; runId = $RunId; position = $q.position; kind = $q.kind
                environment = $q.environment; branch = $q.branch
            }
        }
    }
    $null
}

# --- Sustituir, cancelar y vaciar la cola --------------------------------------------------------------------------
# Una orden que no llega a correr (sustituida por otra del mismo entorno o cancelada) termina con status 'error' y
# un campo outcome que dice por qué: así los clientes que solo conocen ok/error dejan de esperar, y los nuevos la
# distinguen de un fallo. Una publicación en marcha se aborta parando los procesos que lanzó (MSBuild, git,
# nuget...), nunca la tarea: la publicación falla en lo que hacía o se para en el siguiente cambio de fase
# (Start-PublishPhase), con el site intacto porque construye en <site>_releasing. Durante el cambio de versión del
# site (publish-swap.lock) no se corta.

function Use-DeployQueueLock {
    # Encolar, sustituir, cancelar y que el drenador coja la siguiente orden se excluyen: lo hacen procesos distintos
    # (el listener y el drenador) sobre la misma carpeta. Candado de fichero, que vale para cualquier cuenta con
    # escritura en la cola; un mutex con nombre depende de quién lo crea.
    param([Parameter(Mandatory)][string]$Queue, [Parameter(Mandatory)][scriptblock]$Script, [int]$TimeoutSeconds = 30)
    if (-not (Test-Path $Queue)) { New-Item -ItemType Directory -Path $Queue -Force | Out-Null }
    $lockPath = Join-Path $Queue '.lock'
    $limite = (Get-Date).AddSeconds($TimeoutSeconds)
    $fs = $null
    while (-not $fs) {
        try { $fs = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
        catch [IO.IOException] {
            if ((Get-Date) -gt $limite) { throw "La cola $Queue lleva más de $TimeoutSeconds s bloqueada ($lockPath)." }
            Start-Sleep -Milliseconds 50
        }
    }
    try { & $Script } finally { $fs.Dispose() }
}

function Get-DeployCancelPath {
    # La marca que pide abortar una orden en marcha; la publicación la mira en cada cambio de fase.
    param([Parameter(Mandatory)][string]$RunId, [string]$DataDir)
    Join-Path (Get-PublishDataDir -DataDir $DataDir) "cancel\$RunId"
}

function Get-DeploySwapLockPath {
    # Existe mientras una publicación cambia la versión del site (pool parado, carpetas a medio cambiar).
    param([string]$DataDir)
    Join-Path (Get-PublishDataDir -DataDir $DataDir) 'publish-swap.lock'
}

function Test-DeployRunIdFormat {
    # Un runId es un GUID: con cualquier otra cosa no se busca nada en la cola (sería un comodín en el nombre).
    param([string]$RunId)
    $RunId -match '^[0-9a-fA-F-]{8,64}$'
}

function Write-DeployOutcome {
    # Resultado de una orden que no ha llegado a ejecutarse, sustituida o cancelada en cola.
    param(
        [Parameter(Mandatory)]$Order,
        [Parameter(Mandatory)][ValidateSet('superseded', 'cancelled')][string]$Outcome,
        [Parameter(Mandatory)][string]$Message,
        [string]$DataDir,
        [hashtable]$Extra = @{}
    )
    $rdir = Join-Path (Get-PublishDataDir -DataDir $DataDir) 'results'
    if (-not (Test-Path $rdir)) { New-Item -ItemType Directory -Path $rdir -Force | Out-Null }
    $r = [ordered]@{
        status = 'error'; outcome = $Outcome; message = $Message; runId = [string]$Order.runId
        kind = $(if ($Order.kind) { [string]$Order.kind } else { 'publish' })
        environment = [string]$Order.environment; branch = [string]$Order.branch
        requestedBy = [string]$Order.requestedBy; execute = [bool]$Order.execute; finishedAt = (Get-Date).ToString('o')
    }
    foreach ($k in $Extra.Keys) { $r[$k] = $Extra[$k] }
    [pscustomobject]$r | ConvertTo-Json | Set-Content (Join-Path $rdir ($Order.runId + '.json')) -Encoding UTF8
}

function Test-DeployRunning {
    # ¿El drenador ya ha cogido esta orden? Lo dice su resultado, que escribe al empezar.
    param([Parameter(Mandatory)][string]$RunId, [string]$DataDir)
    $f = Join-Path (Get-PublishDataDir -DataDir $DataDir) "results\$RunId.json"
    if (-not (Test-Path $f)) { return $false }
    try { ([string](Get-Content $f -Raw -Encoding UTF8 | ConvertFrom-Json).status) -eq 'running' } catch { $false }
}

function Stop-PublishOrderChildren {
    # Para los procesos que cuelgan de la tarea que ejecuta la orden del carril (Run-PublishOrder.ps1): MSBuild,
    # git, nuget, robocopy, dotnet... De las hojas a la raíz y sin tocar la tarea, que sigue viva para escribir su
    # resultado, ni su conhost, sin el que se quedaría sin consola. Devuelve lo parado.
    param([ValidateSet('publish', 'dbrefresh')][string]$Lane = 'publish')
    $todos = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
    $raices = @($todos | Where-Object {
        $_.CommandLine -like '*Run-PublishOrder.ps1*' -and (($_.CommandLine -match '-Lane\s+dbrefresh') -eq ($Lane -eq 'dbrefresh'))
    })
    $padres = [System.Collections.Generic.HashSet[int]]::new()
    foreach ($r in $raices) { [void]$padres.Add([int]$r.ProcessId) }
    $hijos = [System.Collections.Generic.List[object]]::new()
    $nuevos = $true
    while ($nuevos) {
        $nuevos = $false
        foreach ($p in $todos) {
            if ($padres.Contains([int]$p.ParentProcessId) -and -not $padres.Contains([int]$p.ProcessId) -and $p.Name -ne 'conhost.exe') {
                [void]$padres.Add([int]$p.ProcessId)
                $hijos.Add($p)
                $nuevos = $true
            }
        }
    }
    for ($i = $hijos.Count - 1; $i -ge 0; $i--) {
        $p = $hijos[$i]
        try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop; "$($p.Name) ($($p.ProcessId))" } catch { }
    }
}

function Stop-RunningDeploy {
    # Aborta la orden que está corriendo: marca y procesos hijos parados. No en pleno cambio de versión del site, ni
    # un refresco de BD (dejaría la base de datos a medias).
    param([Parameter(Mandatory)][string]$RunId, [string]$Lane = 'publish', [string]$RequestedBy, [string]$DataDir)
    if ($Lane -eq 'dbrefresh') {
        return [pscustomobject]@{ runId = $RunId; state = 'refused'; message = 'Un refresco de BD en marcha no se corta: dejaría la base de datos a medias.' }
    }
    if (Test-Path (Get-DeploySwapLockPath -DataDir $DataDir)) {
        return [pscustomobject]@{ runId = $RunId; state = 'swapping'; message = 'Está cambiando la versión del site: ahí no se corta, que lo dejaría a medias. Termina en segundos.' }
    }
    $marca = Get-DeployCancelPath -RunId $RunId -DataDir $DataDir
    New-Item -ItemType Directory -Path (Split-Path $marca -Parent) -Force | Out-Null
    "$RequestedBy $((Get-Date).ToString('o'))" | Set-Content $marca -Encoding UTF8
    $parados = @(Stop-PublishOrderChildren -Lane $Lane)
    [pscustomobject]@{
        runId = $RunId; state = 'cancelling'; stopped = $parados; mark = $marca; markExists = (Test-Path $marca)
        message = "Cancelación pedida por ${RequestedBy}: $($parados.Count) procesos de la publicación parados; se detiene en la fase en curso y el site sigue con su versión."
    }
}

function Stop-DeployQueueItem {
    <#
    .SYNOPSIS
        Cancela una orden por runId: si espera en la cola, la quita; si está en marcha, la aborta.

    .DESCRIPTION
        En cola: sale de la cola y su resultado queda cancelado (status error, outcome cancelled), así quien la
        espera deja de esperar. En marcha: deja la marca cancel\<runId> y para los procesos que lanzó la publicación;
        la publicación se detiene en la fase en curso con el site intacto (construye en <site>_releasing). No se
        aborta durante el cambio de versión del site ni un refresco de BD.

    .OUTPUTS
        runId, state (cancelled | cancelling | swapping | refused | finished | unknown) y message.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$RunId, [string]$RequestedBy, [string]$DataDir)
    if (-not (Test-DeployRunIdFormat $RunId)) { throw "runId con formato inválido: '$RunId'." }
    $dir = Get-PublishDataDir -DataDir $DataDir
    $quien = if ($RequestedBy) { $RequestedBy } else { Get-RequesterIdentity }
    foreach ($lane in 'publish', 'dbrefresh') {
        $qdir = (Get-Lane -Lane $lane -DataDir $dir).queue
        if (-not (Test-Path $qdir)) { continue }
        $estado = Use-DeployQueueLock -Queue $qdir {
            $f = Get-ChildItem $qdir -Filter "*-$RunId.json" -File -ErrorAction SilentlyContinue | Select-Object -First 1
            if (-not $f) { return $null }
            if (Test-DeployRunning -RunId $RunId -DataDir $dir) { return 'running' }
            $o = Get-Content $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            Remove-Item $f.FullName -Force
            Write-DeployOutcome -Order $o -Outcome cancelled -DataDir $dir -Message "Cancelada en cola por ${quien}: no se ha ejecutado."
            'cancelled'
        }
        if ($estado -eq 'cancelled') {
            return [pscustomobject]@{ runId = $RunId; state = 'cancelled'; message = "Cancelada en cola por ${quien}." }
        }
        if ($estado -eq 'running') { return Stop-RunningDeploy -RunId $RunId -Lane $lane -RequestedBy $quien -DataDir $dir }
    }
    $r = Get-DeployResult -RunId $RunId -DataDir $dir
    if ($r) { return [pscustomobject]@{ runId = $RunId; state = 'finished'; message = "Ya había terminado: $($r.status) $($r.message)" } }
    [pscustomobject]@{ runId = $RunId; state = 'unknown'; message = "runId desconocido: '$RunId'." }
}

function Clear-DeployQueue {
    <#
    .SYNOPSIS
        Vacía la cola: cancela todo lo que espera en los dos carriles y, con -IncludeRunning, aborta lo que corre.
    #>
    [CmdletBinding()]
    param([switch]$IncludeRunning, [string]$RequestedBy, [string]$DataDir)
    $dir = Get-PublishDataDir -DataDir $DataDir
    $quien = if ($RequestedBy) { $RequestedBy } else { Get-RequesterIdentity }
    $resultados = foreach ($q in @(Get-DeployQueue -DataDir $dir)) {
        if (-not $IncludeRunning -and (Test-DeployRunning -RunId $q.runId -DataDir $dir)) {
            [pscustomobject]@{ runId = $q.runId; state = 'running'; message = 'En marcha: se deja terminar (-IncludeRunning para abortarla).' }
            continue
        }
        Stop-DeployQueueItem -RunId $q.runId -RequestedBy $quien -DataDir $dir
    }
    [pscustomobject]@{ results = @($resultados) }
}

function Start-PublishPhase {
    # Marca el comienzo de una fase de la publicación: escribe cuánto ha durado la anterior (el transcript dice así
    # dónde se va el tiempo) y, si la orden en curso tiene la marca de cancelación, para aquí. 'fin' cierra la última.
    # La orden en curso la dice PUBLISHTOIIS_RUNID, que pone Run-PublishOrder: fuera de una orden no se mira nada.
    # -NoCancelCheck para las fases que ya no se pueden dejar a medias (la limpieza del finally).
    param([Parameter(Mandatory)][string]$Name, [string]$DataDir, [switch]$NoCancelCheck)
    $ahora = Get-Date
    if ($script:PublishPhase) {
        Write-Host ("[fase] {0}: {1:mm\:ss}" -f $script:PublishPhase.Name, ($ahora - $script:PublishPhase.Start)) -ForegroundColor DarkCyan
    }
    $script:PublishPhase = if ($Name -eq 'fin') { $null } else { @{ Name = $Name; Start = $ahora } }
    $runId = $env:PUBLISHTOIIS_RUNID
    if ($Name -ne 'fin' -and -not $NoCancelCheck -and $runId -and (Test-Path (Get-DeployCancelPath -RunId $runId -DataDir $DataDir))) {
        $script:PublishPhase = $null
        throw "Cancelada antes de la fase '$Name'."
    }
}

function Remove-StaleGitIndexLock {
    # Una orden abortada a mitad de un git deja .git\index.lock, y el siguiente checkout fallaría con «Another git
    # process seems to be running». Sin ningún git en marcha, ese candado es de una ejecución muerta y se quita.
    param([Parameter(Mandatory)][string]$Repo)
    $gitDir = $null
    try { $gitDir = (& git -C $Repo rev-parse --absolute-git-dir 2>$null) } catch { return }
    if (-not $gitDir) { return }
    $lock = Join-Path ([string]$gitDir).Trim() 'index.lock'
    if (-not (Test-Path $lock)) { return }
    if (Get-Process -Name git -ErrorAction SilentlyContinue) { return }
    Remove-Item $lock -Force
    Write-Host "Quitado $lock, que había dejado una ejecución anterior." -ForegroundColor Yellow
}

function Wait-ScheduledTaskIdle {
    # Espera a que una tarea programada no esté en marcha. Sin tarea (máquina de
    # desarrollo, tests) no hay nada que esperar.
    param([Parameter(Mandatory)][string]$TaskName, [int]$TimeoutSeconds = 300)
    $limite = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $limite) {
        $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if (-not $t -or $t.State -ne 'Running') { return }
        Start-Sleep -Seconds 1
    }
    throw "La tarea '$TaskName' sigue en marcha tras $TimeoutSeconds s: no se le puede pasar otra orden."
}

function Invoke-DeployQueueDrain {
    <#
    .SYNOPSIS
        Procesa la cola FIFO de despliegues, una orden a la vez.

    .DESCRIPTION
        Toma la orden más antigua, la marca 'running' en results\<runId>.json,
        la publica con Request-Publish (que dispara la tarea elevada 'Publish
        Local' y espera su resultado) y escribe el resultado final. Al ser el
        único que llama a Request-Publish en la vía remota, serializa los
        despliegues sin candados: nunca hay dos publicando a la vez. Una orden
        ilegible se aparta a .bad para no atascar la cola. Poda los resultados
        de más de 7 días.

    .OUTPUTS
        Número de órdenes procesadas en esta pasada.
    #>
    [CmdletBinding()]
    param(
        [string]$DataDir,
        [string]$TaskName = 'Publish Local',
        [int]$TimeoutSeconds = 1800,
        # Tope de órdenes por pasada (0 = drenar hasta vaciar). Los tests lo usan.
        [int]$MaxItems = 0,
        [ValidateSet('publish', 'dbrefresh')][string]$Lane = 'publish'
    )
    $ErrorActionPreference = 'Stop'
    $dir = Get-PublishDataDir -DataDir $DataDir
    if (-not $PSBoundParameters.ContainsKey('TaskName')) { $TaskName = (Get-Lane -Lane $Lane -DataDir $dir).task }
    $qdir = (Get-Lane -Lane $Lane -DataDir $dir).queue
    $rdir = Join-Path $dir 'results'
    if (-not (Test-Path $qdir)) { return 0 }
    if (-not (Test-Path $rdir)) { New-Item -ItemType Directory -Path $rdir -Force | Out-Null }

    $processed = 0
    while ($true) {
        # La tarea deja su resultado ANTES de terminar (tras un update aún reinicia
        # el listener): si se la dispara en ese hueco, schtasks la ignora por estar
        # en marcha, la orden nunca se consume y aquí se espera hasta el timeout.
        if (Get-ChildItem $qdir -Filter '*.json' -File -ErrorAction SilentlyContinue | Select-Object -First 1) {
            Wait-ScheduledTaskIdle -TaskName $TaskName
        }

        # Coger la siguiente y marcarla en marcha va bajo el candado de la cola: una orden que se sustituye o se
        # cancela en ese momento, o sale antes de que se coja, o ya consta como en marcha y se aborta como tal.
        $cogida = Use-DeployQueueLock -Queue $qdir {
            $next = Get-ChildItem $qdir -Filter '*.json' -File -ErrorAction SilentlyContinue |
                Sort-Object Name | Select-Object -First 1
            if (-not $next) { return $null }
            try { $order = Get-Content $next.FullName -Raw -Encoding UTF8 | ConvertFrom-Json }
            catch {
                Move-Item $next.FullName "$($next.FullName).bad" -Force -ErrorAction SilentlyContinue
                return 'ilegible'
            }
            $kind = if ($order.kind) { [string]$order.kind } else { 'publish' }
            [pscustomobject]@{
                status = 'running'; runId = $order.runId; kind = $kind
                environment = $order.environment; branch = $order.branch
                requestedBy = [string]$order.requestedBy; startedAt = (Get-Date).ToString('o')
            } | ConvertTo-Json | Set-Content (Join-Path $rdir ($order.runId + '.json')) -Encoding UTF8
            [pscustomobject]@{ next = $next; order = $order }
        }
        if (-not $cogida) { break }
        if ($cogida -eq 'ilegible') { continue }
        $next = $cogida.next
        $order = $cogida.order

        $resultFile = Join-Path $rdir ($order.runId + '.json')
        $requestedBy = [string]$order.requestedBy
        $kind = if ($order.kind) { [string]$order.kind } else { 'publish' }

        $envFileTmp = $null
        try {
            if ($kind -eq 'update') {
                $res = Request-ModuleUpdate -RequestedBy $requestedBy -TaskName $TaskName -TimeoutSeconds $TimeoutSeconds -Quiet
            }
            elseif ($kind -eq 'dbrefresh') {
                # Un refresco copia la BD entera desde la réplica: su espera no
                # puede ser la de una publicación.
                $res = Request-DbRefresh -Environment ([string]$order.environment) -TestEmail ([string]$order.testEmail) `
                    -Tables @($order.tables | Where-Object { $_ }) -Execute:([bool]$order.execute) -Direct -Lane $Lane `
                    -RequestedBy $requestedBy -TaskName $TaskName -TimeoutSeconds ([Math]::Max($TimeoutSeconds, 3600)) -Quiet
            }
            elseif ($kind -eq 'recycle') {
                $res = Request-Recycle -Environment ([string]$order.environment) -Direct `
                    -RequestedBy $requestedBy -TaskName $TaskName -TimeoutSeconds $TimeoutSeconds -Quiet
            }
            else {
                # Un entorno ad hoc viaja como definición dentro del item; se
                # vuelca a un fichero temporal para entrar por el mismo
                # -EnvironmentFile que valida y usa el resto del flujo.
                $envArgs = @{ Environment = [string]$order.environment }
                if ($order.environmentDef) {
                    $envFileTmp = Join-Path ([System.IO.Path]::GetTempPath()) ("adhoc-$($order.runId).json")
                    $order.environmentDef | ConvertTo-Json -Depth 6 | Set-Content $envFileTmp -Encoding UTF8
                    $envArgs = @{ EnvironmentFile = $envFileTmp }
                }
                # -Direct: el drenador YA es la cola. Sin esto volvería a encolar
                # su propia orden y se llamaría a si mismo para siempre.
                $res = Request-Publish @envArgs -Branch ([string]$order.branch) -Direct `
                    -Execute:([bool]$order.execute) -OverrideWebconfig:([bool]$order.overrideWebconfig) `
                    -RequestedBy $requestedBy -TaskName $TaskName -TimeoutSeconds $TimeoutSeconds -Quiet
            }
            $final = [ordered]@{
                status = $res.status; message = $res.message; runId = $order.runId; kind = $kind
                environment = $order.environment; branch = $order.branch; requestedBy = $requestedBy
                execute = [bool]$order.execute; finishedAt = (Get-Date).ToString('o')
            }
            # cancelled: la orden se abortó en marcha (Stop-DeployQueueItem); la tarea lo dice en su resultado.
            if ($res.outcome) { $final.outcome = [string]$res.outcome }
            $final = [pscustomobject]$final
        }
        catch {
            $final = [pscustomobject]@{
                status = 'error'; message = $_.Exception.Message; runId = $order.runId; kind = $kind
                environment = $order.environment; branch = $order.branch; requestedBy = $requestedBy
                execute = [bool]$order.execute; finishedAt = (Get-Date).ToString('o')
            }
        }
        if ($envFileTmp) { Remove-Item $envFileTmp -Force -ErrorAction SilentlyContinue }
        $final | ConvertTo-Json | Set-Content $resultFile -Encoding UTF8
        Remove-Item $next.FullName -Force -ErrorAction SilentlyContinue
        Remove-Item (Get-DeployCancelPath -RunId ([string]$order.runId) -DataDir $dir) -Force -ErrorAction SilentlyContinue

        $processed++
        if ($MaxItems -gt 0 -and $processed -ge $MaxItems) { break }
    }

    Get-ChildItem $rdir -Filter '*.json' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-7) } |
        Remove-Item -Force -ErrorAction SilentlyContinue

    $processed
}

# --- Diagnóstico de un site publicado: configuración, ficheros y manifiesto -------------------------
# Quien tiene el token del endpoint ya puede sobrescribir el site, así que leerlo no le da nada nuevo.
# Lo que sí se cuida: los secretos de la configuración salen tapados (para que no viajen al equipo que
# pregunta ni acaben en logs o en el contexto de un agente), solo se lee dentro de la carpeta del
# entorno, sin seguir enlaces, y con tope de tamaño.

# Nombre de clave, propiedad o atributo que guarda un secreto: su valor no sale del servidor.
# El atributo `key` de un <add key=…> es el nombre, no un secreto: Get-ConfigTextoProtegido lo deja.
$script:PatronSecreto = '(?i)^(?!publicKeyToken$)(.*(pass(word)?|pwd|secret|token|apikey|api_key|accesskey|privatekey|credential).*|.*key)$'
# Lo que cambia solo en el site vivo (logs, subidas, temporales) y los sellos: fuera del manifiesto.
$script:ManifiestoExcluir = '(?i)^(Logs|Upload|App_Data|tmp|Temp)(\\|$)|\.log$|^deploy-(manifest|info)\.json$'
# Ficheros de configuración: se sirven como texto con los secretos tapados, nunca tal cual.
$script:PatronConfig = '(?i)\.config$|^appsettings.*\.json$'

function Test-NombreSecreto([string]$Nombre) { $Nombre -match $script:PatronSecreto }

function Hide-SecretosEnCadena([string]$Texto) {
    # La contraseña de una cadena de conexión (también la anidada de Entity Framework), esté donde esté.
    # No toca un atributo password="…" (lo que sigue al = es una comilla): ese lo tapa el recorrido del XML.
    [regex]::Replace($Texto, '(?i)\b(password|pwd)(\s*=\s*)(?![\s"''])[^;"''<]*', '$1$2***')
}

function Hide-SecretosEnXml($Nodo) {
    foreach ($el in @($Nodo.SelectNodes('.//*'))) {
        $clave = $el.GetAttribute('key')
        foreach ($at in @($el.Attributes)) {
            if ($at.Name -eq 'value' -and $clave -and (Test-NombreSecreto $clave)) { $at.Value = '***' }
            elseif ($at.Name -ne 'key' -and (Test-NombreSecreto $at.Name)) { $at.Value = '***' }
            elseif ($at.Name -match '(?i)connectionString') { $at.Value = Hide-SecretosEnCadena $at.Value }
        }
        # applicationSettings: <setting name="…Password…"><value>…</value></setting>
        if ($el.LocalName -eq 'value' -and $el.ParentNode.LocalName -eq 'setting' -and (Test-NombreSecreto $el.ParentNode.GetAttribute('name'))) {
            $el.InnerText = '***'
        }
    }
}

function Hide-SecretosEnComentario([string]$Texto) {
    # Una configuración comentada lleva sus secretos igual que la activa. Si el comentario es XML se tapa
    # como el resto, y después siempre por texto (un comentario de prosa también es XML válido dentro de
    # <r>): nombre="valor" con nombre de secreto, key="secreto" value="…" y las cadenas de conexión.
    $t = $Texto
    $frag = New-Object System.Xml.XmlDocument
    $frag.PreserveWhitespace = $true
    try {
        $frag.LoadXml("<r>$Texto</r>")
        Hide-SecretosEnXml $frag.DocumentElement
        $t = $frag.DocumentElement.InnerXml
    }
    catch { }   # no es XML: queda para las reglas de texto de abajo
    $t = [regex]::Replace($t, '(?i)\bkey(\s*=\s*")([^"]*)("\s+value\s*=\s*")[^"]*(")', {
        param($m)
        if (Test-NombreSecreto $m.Groups[2].Value) { 'key' + $m.Groups[1].Value + $m.Groups[2].Value + $m.Groups[3].Value + '***' + $m.Groups[4].Value } else { $m.Value }
    })
    $t = [regex]::Replace($t, '\b([\w.:-]+)(\s*=\s*")[^"]*(")', {
        param($m)
        if ($m.Groups[1].Value -ne 'key' -and (Test-NombreSecreto $m.Groups[1].Value)) { $m.Groups[1].Value + $m.Groups[2].Value + '***' + $m.Groups[3].Value } else { $m.Value }
    })
    Hide-SecretosEnCadena $t
}

function Get-ConfigTextoProtegido {
    <#
    .SYNOPSIS
        Texto de un fichero de configuración del site (*.config o appsettings*.json) con los secretos tapados.
    .DESCRIPTION
        Se tapa el valor de toda clave, propiedad o atributo con nombre de secreto (password, secret, token,
        *Key…; no publicKeyToken) y la contraseña de toda cadena de conexión. El resto, tal cual.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $texto = [IO.File]::ReadAllText($Path)
    if ($Path -match '\.json$') {
        $json = [regex]::Replace($texto, '"([^"]+)"(\s*:\s*)"((?:[^"\\]|\\.)*)"', {
            param($m)
            $valor = if (Test-NombreSecreto $m.Groups[1].Value) { '***' } else { $m.Groups[3].Value }
            '"' + $m.Groups[1].Value + '"' + $m.Groups[2].Value + '"' + $valor + '"'
        })
        return Hide-SecretosEnCadena $json
    }
    $xml = New-Object System.Xml.XmlDocument
    $xml.PreserveWhitespace = $true
    $xml.LoadXml($texto)
    Hide-SecretosEnXml $xml
    foreach ($c in @($xml.SelectNodes('//comment()'))) { $c.Value = Hide-SecretosEnComentario $c.Value }
    # Red final: cualquier contraseña de cadena de conexión que quede en el texto (CDATA, texto de nodos…).
    Hide-SecretosEnCadena $xml.OuterXml
}

function Read-ConfigSection($Root, $Doc, [string]$Seccion) {
    # Los <add> efectivos de una sección del Web.config: configSource la sustituye por la de otro fichero
    # y file (appSettings) la completa con los suyos, que mandan.
    $nodo = $Doc.SelectSingleNode("/configuration/$Seccion")
    if (-not $nodo) { return @() }
    $nodos = @()
    if (-not $nodo.GetAttribute('configSource')) { $nodos += @($nodo.SelectNodes('add')) }
    foreach ($atributo in 'configSource', 'file') {
        $ruta = $nodo.GetAttribute($atributo)
        if (-not $ruta) { continue }
        $full = Resolve-SiteFile -Root $Root -Relative $ruta
        if (-not (Test-Path -LiteralPath $full)) { continue }
        $d = New-Object System.Xml.XmlDocument
        $d.LoadXml((Get-ConfigTextoProtegido -Path $full))
        $nodos += @($d.DocumentElement.SelectNodes('add'))
    }
    $nodos
}

function Resolve-SiteRoot {
    # La carpeta que sirve un entorno de la lista blanca: su `destination` (el swap la sustituye entera).
    param([Parameter(Mandatory)][string]$Environment)
    if ($Environment -notin @(Get-AllowedEnvironments)) { throw "Entorno no permitido: '$Environment'." }
    $cfg = Get-PublishConfig -Environment $Environment
    if (-not $cfg.destination) { throw "El entorno '$Environment' no declara destination." }
    $root = [IO.Path]::GetFullPath([string]$cfg.destination).TrimEnd('\')
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { throw "No existe en este servidor la carpeta del site: $root" }
    $root
}

function Resolve-SiteFile {
    # Una ruta relativa dentro del site; nada de '..', unidades ni rutas absolutas.
    param([Parameter(Mandatory)][string]$Root, [string]$Relative)
    $rel = ([string]$Relative).Replace('/', '\').Trim('\')
    if ($rel -match '(^|\\)\.\.(\\|$)|:') { throw "Ruta no permitida: '$Relative'." }
    $full = if ($rel) { [IO.Path]::GetFullPath((Join-Path $Root $rel)) } else { $Root }
    if ($full -ne $Root -and -not $full.StartsWith("$Root\", [StringComparison]::OrdinalIgnoreCase)) { throw "Ruta fuera del site: '$Relative'." }
    $full
}

function Read-SiteFileBytes([string]$Path) {
    # Con FileShare.ReadWrite: un log o una DLL en uso por el site se leen igual.
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
    try { $ms = New-Object IO.MemoryStream; $fs.CopyTo($ms); $ms.ToArray() } finally { $fs.Dispose() }
}

function Get-FileSha256([string]$Path) {
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($sha.ComputeHash($fs)).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose(); $fs.Dispose() }
}

function Get-SiteFileManifest {
    <#
    .SYNOPSIS
        Los ficheros de una carpeta del site, con ruta relativa (con /), tamaño, fecha y sha256.
    .DESCRIPTION
        Sin -Todo deja fuera lo que solo cambia en el site vivo ($script:ManifiestoExcluir). No sigue
        enlaces ni uniones. -Sub acota a una subcarpeta y -NoHash no calcula los sha256.
    #>
    param([Parameter(Mandatory)][string]$Root, [string]$Sub = '', [switch]$NoHash, [switch]$Todo, [int]$Max = 50000)
    $Root = [IO.Path]::GetFullPath($Root).TrimEnd('\')
    $base = Resolve-SiteFile -Root $Root -Relative $Sub
    if (-not (Test-Path -LiteralPath $base -PathType Container)) { throw "No existe en el site la carpeta '$Sub'." }
    $salida = [System.Collections.Generic.List[object]]::new()
    $pila = [System.Collections.Generic.Stack[string]]::new()
    $pila.Push($base)
    while ($pila.Count) {
        $dir = $pila.Pop()
        foreach ($d in [IO.Directory]::GetDirectories($dir)) {
            if ([IO.File]::GetAttributes($d) -band [IO.FileAttributes]::ReparsePoint) { continue }
            if (-not $Todo -and $d.Substring($Root.Length + 1) -match $script:ManifiestoExcluir) { continue }
            $pila.Push($d)
        }
        foreach ($p in [IO.Directory]::GetFiles($dir)) {
            $rel = $p.Substring($Root.Length + 1)
            if (-not $Todo -and $rel -match $script:ManifiestoExcluir) { continue }
            $f = New-Object IO.FileInfo($p)
            if ($f.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            if ($salida.Count -ge $Max) { throw "Más de $Max ficheros: acota la carpeta." }
            $salida.Add([pscustomobject][ordered]@{
                path = $rel.Replace('\', '/'); size = $f.Length; modified = $f.LastWriteTimeUtc.ToString('o')
                sha256 = $(if ($NoHash) { $null } else { Get-FileSha256 $p })
            })
        }
    }
    $salida | Sort-Object path
}

function New-DeployManifest {
    <#
    .SYNOPSIS
        Sella deploy-manifest.json junto al deploy-info.json: lo que se publicó, fichero a fichero con su sha256.
    .DESCRIPTION
        Compararlo con lo que hay después en el site (Test-RemoteSiteManifest, /api/files) dice si sigue
        siendo ese build o qué ha cambiado: un hotfix, una edición a mano, una DLL de menos. Devuelve cuántos
        ficheros sella.
    #>
    param([Parameter(Mandatory)][string]$Dir)
    $files = @(Get-SiteFileManifest -Root $Dir | ForEach-Object { [ordered]@{ path = $_.path; size = $_.size; sha256 = $_.sha256 } })
    $doc = [ordered]@{ generated = (Get-Date).ToString('o'); count = $files.Count; files = $files }
    [IO.File]::WriteAllText((Join-Path $Dir 'deploy-manifest.json'), ($doc | ConvertTo-Json -Depth 4 -Compress), (New-Object System.Text.UTF8Encoding($false)))
    $files.Count
}

function Get-SiteConfigInfo {
    # /api/config: los ficheros de configuración de la raíz del site con los secretos tapados, los
    # appSettings y las cadenas de conexión EFECTIVOS (los del Web.config, siguiendo configSource y file;
    # no los de un Web_local.config que esté al lado) y el deploy-info.json.
    param([Parameter(Mandatory)][string]$Root, [string]$Environment)
    $appSettings = [ordered]@{}; $conexiones = [ordered]@{}; $errores = @()
    $ficheros = foreach ($f in @(Get-ChildItem -LiteralPath $Root -File -Force | Where-Object { $_.Name -match $script:PatronConfig } | Sort-Object Name)) {
        $t = try { Get-ConfigTextoProtegido -Path $f.FullName } catch { $errores += "$($f.Name): $($_.Exception.Message)"; $null }
        if ($null -ne $t) { [ordered]@{ path = $f.Name; text = $t } }
    }
    $web = Join-Path $Root 'Web.config'
    if (Test-Path -LiteralPath $web) {
        try {
            $doc = New-Object System.Xml.XmlDocument
            $doc.LoadXml((Get-ConfigTextoProtegido -Path $web))
            foreach ($a in Read-ConfigSection $Root $doc 'appSettings') { $appSettings[$a.GetAttribute('key')] = $a.GetAttribute('value') }
            foreach ($c in Read-ConfigSection $Root $doc 'connectionStrings') { $conexiones[$c.GetAttribute('name')] = $c.GetAttribute('connectionString') }
        }
        catch { $errores += "Web.config: $($_.Exception.Message)" }
    }
    $info = $null
    $di = Join-Path $Root 'deploy-info.json'
    if (Test-Path -LiteralPath $di) { try { $info = [IO.File]::ReadAllText($di).TrimStart([char]0xFEFF) | ConvertFrom-Json } catch { } }
    [ordered]@{ environment = $Environment; root = $Root; deployInfo = $info; appSettings = $appSettings; connectionStrings = $conexiones; files = @($ficheros); errors = @($errores) }
}

function Get-SiteFileContent {
    # /api/file: un fichero del site. La configuración, como texto con los secretos tapados; el resto, en base64.
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Relative, [long]$MaxBytes = 25MB)
    $full = Resolve-SiteFile -Root $Root -Relative $Relative
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { throw "No existe en el site: '$Relative'." }
    $f = Get-Item -LiteralPath $full -Force
    if ($f.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Es un enlace: no se sirve '$Relative'." }
    $rel = $f.FullName.Substring($Root.Length + 1).Replace('\', '/')
    if ($f.Name -match $script:PatronConfig) {
        return [ordered]@{ path = $rel; size = $f.Length; masked = $true; text = (Get-ConfigTextoProtegido -Path $f.FullName) }
    }
    if ($f.Length -gt $MaxBytes) { throw "Pasa de $([math]::Round($MaxBytes / 1MB)) MB: '$Relative' ($($f.Length) bytes)." }
    $bytes = Read-SiteFileBytes $f.FullName
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $hash = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant() } finally { $sha.Dispose() }
    [ordered]@{ path = $rel; size = $f.Length; sha256 = $hash; base64 = [Convert]::ToBase64String($bytes) }
}

function Invoke-DeployEndpointRequest {
    <#
    .SYNOPSIS
        Atiende UNA petición del endpoint de despliegue y devuelve la respuesta.

    .DESCRIPTION
        Función pura (sin sockets) para poder probarla con Pester: recibe método,
        ruta, query, cuerpo y token presentado, y devuelve un objeto con `status`
        y `body` (JSON) o `text` (texto plano). Start-DeployEndpoint le pone el
        HttpListener delante.

        Rutas: GET /health (sin token) · GET /api/environments ·
        POST /api/publish {environment, branch (rama o SHA), execute, overrideWebconfig} →
        202 con runId; la orden se ENCOLA (nunca se rechaza por otra en marcha) y
        el drenador la publica cuando le toca · POST /api/update {requestedBy} →
        202 con runId; encola la actualización del propio módulo (git pull +
        reinstalar + reiniciar el listener), por la MISMA cola que los publish ·
        POST /api/recycle {environment, requestedBy} → 202 con runId; encola el
        reciclado del app pool del entorno, por la misma cola (Invoke-RecycleOrder) ·
        POST /api/dbrefresh {environment, testEmail, tables, execute} → 202 con
        runId; encola el refresco de la BD del entorno desde la réplica, con
        sanitización (Invoke-DbRefreshOrder) · GET /api/version (versión, commit y rama del código que sirve el endpoint) ·
        GET /api/result?runId=... (queued / running / ok / error, con outcome superseded o
        cancelled si no llegó a publicarse) · GET /api/queue (cola pendiente) · POST /api/cancel
        {runId} (quita de la cola o aborta la que corre) o {all, includeRunning} (vacía la cola) ·
        GET /api/log (cola del transcript de la publicación en curso) ·
        GET /api/config?environment= (configuración del site con los secretos tapados) ·
        GET /api/files?environment=[&path=][&hash=0][&all=1] (ficheros con tamaño y sha256) ·
        GET /api/file?environment=&path= (un fichero; la configuración, con los secretos tapados).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Path,
        [hashtable]$Query = @{},
        [string]$Body = '',
        [string]$Token = '',
        [string]$ExpectedToken = '',
        [string]$DataDir,
        [string]$TaskName = 'Publish Local'
    )
    $ErrorActionPreference = 'Stop'
    $Method = $Method.ToUpperInvariant()

    if ($Method -eq 'GET' -and $Path -eq '/health') {
        return [pscustomobject]@{ status = 200; body = @{ ok = $true } }
    }
    if (-not (Test-DeployEndpointToken -Presented $Token -Expected $ExpectedToken)) {
        return [pscustomobject]@{ status = 401; body = @{ error = 'Token ausente o inválido (cabecera X-Api-Token).' } }
    }

    $dir = Get-PublishDataDir -DataDir $DataDir
    $logPath = Join-Path $dir 'publish-order.log'

    if ($Method -eq 'GET' -and $Path -eq '/api/environments') {
        return [pscustomobject]@{ status = 200; body = @{ environments = @(Get-AllowedEnvironments) } }
    }

    if ($Method -eq 'GET' -and $Path -eq '/api/queue') {
        return [pscustomobject]@{ status = 200; body = @{ queue = @(Get-DeployQueue -DataDir $dir) } }
    }

    if ($Method -eq 'GET' -and $Path -eq '/api/version') {
        return [pscustomobject]@{ status = 200; body = (Get-PublishToIISVersionInfo) }
    }

    if ($Method -eq 'GET' -and $Path -in '/api/config', '/api/files', '/api/file') {
        try {
            $root = Resolve-SiteRoot -Environment ([string]$Query['environment'])
            # No `$body`: es el parámetro [string]$Body de esta función y convertiría la respuesta en texto.
            $respuesta = switch ($Path) {
                '/api/config' { Get-SiteConfigInfo -Root $root -Environment ([string]$Query['environment']) }
                '/api/files' {
                    $sub = [string]$Query['path']
                    $files = @(Get-SiteFileManifest -Root $root -Sub $sub -NoHash:([string]$Query['hash'] -eq '0') -Todo:([string]$Query['all'] -eq '1'))
                    [ordered]@{ environment = [string]$Query['environment']; root = $root; path = $sub; count = $files.Count; files = $files }
                }
                '/api/file' { Get-SiteFileContent -Root $root -Relative ([string]$Query['path']) }
            }
            return [pscustomobject]@{ status = 200; body = $respuesta }
        }
        catch {
            $status = if ($_.Exception.Message -match '^No existe') { 404 } else { 400 }
            return [pscustomobject]@{ status = $status; body = @{ error = $_.Exception.Message } }
        }
    }

    # Secretos de los parches del web.config: el valor va en el cuerpo (el log de auditoría guarda la URL) y no
    # vuelve nunca; GET /api/secrets solo dice los nombres que tiene un entorno.
    if ($Method -eq 'POST' -and $Path -eq '/api/secret') {
        try { $req = $Body | ConvertFrom-Json }
        catch { return [pscustomobject]@{ status = 400; body = @{ error = 'Cuerpo JSON inválido.' } } }
        if (-not $req -or -not $req.environment -or -not $req.name -or -not $req.value) {
            return [pscustomobject]@{ status = 400; body = @{ error = "Faltan 'environment', 'name' y/o 'value'." } }
        }
        try {
            $guardado = Set-PublishSecret -Environment ([string]$req.environment) -Name ([string]$req.name) -Value ([string]$req.value) -DataDir $dir
        }
        catch { return [pscustomobject]@{ status = 400; body = @{ error = $_.Exception.Message } } }
        return [pscustomobject]@{ status = 200; body = @{ environment = $guardado.environment; name = $guardado.name; stored = $true } }
    }

    if ($Method -eq 'GET' -and $Path -eq '/api/secrets') {
        try {
            $entorno = [string]$Query['environment']
            if ($entorno -notin @(Get-AllowedEnvironments)) { throw "Entorno no permitido para secretos: '$entorno'" }
            return [pscustomobject]@{ status = 200; body = @{ environment = $entorno; names = @(Get-PublishSecretNames -Environment $entorno -DataDir $dir) } }
        }
        catch { return [pscustomobject]@{ status = 400; body = @{ error = $_.Exception.Message } } }
    }

    if ($Method -eq 'POST' -and $Path -eq '/api/update') {
        $req = $null
        if ($Body) {
            try { $req = $Body | ConvertFrom-Json }
            catch { return [pscustomobject]@{ status = 400; body = @{ error = 'Cuerpo JSON inválido.' } } }
        }
        $requestedBy = (([string]$req.requestedBy) -replace '[^\p{L}\p{N}_.@\\\- ]', '').Trim()
        if ($requestedBy.Length -gt 128) { $requestedBy = $requestedBy.Substring(0, 128) }
        try {
            $item = Add-DeployQueueItem -Kind update -RequestedBy $requestedBy -DataDir $dir
        }
        catch {
            return [pscustomobject]@{ status = 400; body = @{ error = $_.Exception.Message } }
        }
        return [pscustomobject]@{ status = 202; body = @{
            status = 'queued'; kind = 'update'; runId = $item.runId; position = $item.position
            current = (Get-PublishToIISVersionInfo)
            result = "/api/result?runId=$($item.runId)"
        } }
    }

    if ($Method -eq 'POST' -and $Path -eq '/api/recycle') {
        try { $req = $Body | ConvertFrom-Json }
        catch { return [pscustomobject]@{ status = 400; body = @{ error = 'Cuerpo JSON inválido.' } } }
        if (-not $req -or -not $req.environment) {
            return [pscustomobject]@{ status = 400; body = @{ error = "Falta 'environment' en la orden de reciclado." } }
        }
        $requestedBy = (([string]$req.requestedBy) -replace '[^\p{L}\p{N}_.@\\\- ]', '').Trim()
        if ($requestedBy.Length -gt 128) { $requestedBy = $requestedBy.Substring(0, 128) }
        try {
            $item = Add-DeployQueueItem -Kind recycle -Environment ([string]$req.environment) -RequestedBy $requestedBy -DataDir $dir
        }
        catch {
            return [pscustomobject]@{ status = 400; body = @{ error = $_.Exception.Message } }
        }
        return [pscustomobject]@{ status = 202; body = @{
            status = 'queued'; kind = 'recycle'; runId = $item.runId; position = $item.position
            environment = [string]$req.environment
            result = "/api/result?runId=$($item.runId)"
        } }
    }

    if ($Method -eq 'POST' -and $Path -eq '/api/dbrefresh') {
        try { $req = $Body | ConvertFrom-Json }
        catch { return [pscustomobject]@{ status = 400; body = @{ error = 'Cuerpo JSON inválido.' } } }
        if (-not $req -or -not $req.environment) {
            return [pscustomobject]@{ status = 400; body = @{ error = "Falta 'environment' en la orden de refresco." } }
        }
        # Mismo criterio que /api/publish: solo un booleano JSON de verdad ejecuta.
        $execute = ($req.execute -is [bool]) -and $req.execute
        $requestedBy = (([string]$req.requestedBy) -replace '[^\p{L}\p{N}_.@\\\- ]', '').Trim()
        if ($requestedBy.Length -gt 128) { $requestedBy = $requestedBy.Substring(0, 128) }
        $tablas = @($req.tables | ForEach-Object { [string]$_ })
        if (-not $execute) {
            # Un dry-run no espera turno: se lanza ya, fuera de la cola, y el
            # listener no tiene drenador que despertar (drainer vacío).
            try {
                $dry = Start-DbRefreshDryRun -Environment ([string]$req.environment) -TestEmail ([string]$req.testEmail) `
                    -Tables $tablas -RequestedBy $requestedBy -DataDir $dir
            }
            catch {
                return [pscustomobject]@{ status = 400; body = @{ error = $_.Exception.Message } }
            }
            return [pscustomobject]@{ status = 202; drainer = ''; body = @{
                status = 'running'; kind = 'dbrefresh'; runId = $dry.runId; position = 0; lane = 'dryrun'
                environment = [string]$req.environment; execute = $false
                result = "/api/result?runId=$($dry.runId)"; log = "/api/log?runId=$($dry.runId)"
            } }
        }
        try {
            $item = Add-DeployQueueItem -Kind dbrefresh -Environment ([string]$req.environment) `
                -TestEmail ([string]$req.testEmail) -Tables $tablas `
                -Execute:$execute -RequestedBy $requestedBy -DataDir $dir
        }
        catch {
            return [pscustomobject]@{ status = 400; body = @{ error = $_.Exception.Message } }
        }
        # `drainer`: el listener despierta al drenador del carril de la orden.
        return [pscustomobject]@{ status = 202; drainer = (Get-Lane -Lane $item.lane -DataDir $dir).drainer; body = @{
            status = 'queued'; kind = 'dbrefresh'; runId = $item.runId; position = $item.position; lane = $item.lane
            environment = [string]$req.environment; execute = $execute
            result = "/api/result?runId=$($item.runId)"
        } }
    }

    if ($Method -eq 'POST' -and $Path -eq '/api/publish') {
        try { $req = $Body | ConvertFrom-Json }
        catch { return [pscustomobject]@{ status = 400; body = @{ error = 'Cuerpo JSON inválido.' } } }
        # Un worktree efímero manda su definición de entorno en el cuerpo
        # (environmentDef) en vez de un nombre de environments.json, igual que
        # -EnvironmentFile en local. Read-AdHocEnvironment le aplica las mismas
        # guardas dentro de Add-DeployQueueItem.
        $envDef = $req.environmentDef
        if (-not $req -or (-not $req.environment -and -not $envDef) -or -not $req.branch) {
            return [pscustomobject]@{ status = 400; body = @{ error = "Faltan 'environment' (o 'environmentDef') y/o 'branch' en la orden." } }
        }
        # Solo un booleano JSON de verdad ejecuta: un string "false" convertido a
        # [bool] sería $true, así que cualquier otro tipo degrada a dry-run.
        $execute = ($req.execute -is [bool]) -and $req.execute
        $override = ($req.overrideWebconfig -is [bool]) -and $req.overrideWebconfig
        # Quién lo pidió lo declara el cliente (EQUIPO\usuario del que hizo clic).
        # Acaba en JSON y en deploy-info.json: se deja solo texto plano y corto.
        $requestedBy = (([string]$req.requestedBy) -replace '[^\p{L}\p{N}_.@\\\- ]', '').Trim()
        if ($requestedBy.Length -gt 128) { $requestedBy = $requestedBy.Substring(0, 128) }
        try {
            $item = Add-DeployQueueItem -Environment ([string]$req.environment) -Branch ([string]$req.branch) `
                -EnvironmentDef $envDef `
                -Execute:$execute -OverrideWebconfig:$override -RequestedBy $requestedBy -DataDir $dir
        }
        catch {
            return [pscustomobject]@{ status = 400; body = @{ error = $_.Exception.Message } }
        }
        # 202 sin publicar: la orden queda encolada y el drenador la coge cuando
        # no haya otra en marcha. El cliente sigue el estado por /api/result.
        return [pscustomobject]@{ status = 202; body = @{
            status = 'queued'; runId = $item.runId; position = $item.position
            environment = [string]$req.environment; branch = [string]$req.branch
            execute = $execute; overrideWebconfig = $override
            superseded = @($item.superseded)
            result = "/api/result?runId=$($item.runId)"
        } }
    }

    if ($Method -eq 'POST' -and $Path -eq '/api/cancel') {
        # {"runId": "..."}: cancela esa orden (en cola, la quita; en marcha, la aborta). {"all": true}: vacía la cola;
        # con "includeRunning": true aborta también la que corre. Solo booleanos JSON de verdad, como execute.
        $req = $null
        if ($Body) {
            try { $req = $Body | ConvertFrom-Json }
            catch { return [pscustomobject]@{ status = 400; body = @{ error = 'Cuerpo JSON inválido.' } } }
        }
        $requestedBy = (([string]$req.requestedBy) -replace '[^\p{L}\p{N}_.@\\\- ]', '').Trim()
        if ($requestedBy.Length -gt 128) { $requestedBy = $requestedBy.Substring(0, 128) }
        if (-not $requestedBy) { $requestedBy = 'endpoint' }
        if (($req.all -is [bool]) -and $req.all) {
            $todo = Clear-DeployQueue -IncludeRunning:(($req.includeRunning -is [bool]) -and $req.includeRunning) -RequestedBy $requestedBy -DataDir $dir
            return [pscustomobject]@{ status = 200; body = $todo }
        }
        $runId = [string]$req.runId
        if (-not (Test-DeployRunIdFormat $runId)) {
            return [pscustomobject]@{ status = 400; body = @{ error = "Falta 'runId' (o 'all': true), o no tiene formato de runId." } }
        }
        $r = Stop-DeployQueueItem -RunId $runId -RequestedBy $requestedBy -DataDir $dir
        $code = switch ($r.state) { 'unknown' { 404 } 'swapping' { 409 } 'refused' { 409 } default { 200 } }
        return [pscustomobject]@{ status = $code; body = $r }
    }

    if ($Method -eq 'GET' -and $Path -eq '/api/result') {
        $runId = [string]$Query['runId']
        if (-not $runId) {
            return [pscustomobject]@{ status = 400; body = @{ error = "Falta el parámetro 'runId'." } }
        }
        $info = Get-DeployResult -RunId $runId -DataDir $dir
        if ($null -eq $info) {
            return [pscustomobject]@{ status = 404; body = @{ error = "runId desconocido: '$runId'." } }
        }
        return [pscustomobject]@{ status = 200; body = $info }
    }

    if ($Method -eq 'GET' -and $Path -eq '/api/log') {
        # ?lane=dbrefresh: el transcript del carril de refresco; ?runId=: el de un dry-run.
        if ([string]$Query['lane'] -eq 'dbrefresh') { $logPath = (Get-Lane -Lane dbrefresh -DataDir $dir).log }
        if ([string]$Query['runId'] -match '^[0-9a-fA-F-]{8,64}$') { $logPath = Get-DbRefreshDryRunLogPath -RunId ([string]$Query['runId']) -DataDir $dir }
        if (-not (Test-Path $logPath)) {
            return [pscustomobject]@{ status = 404; body = @{ error = 'Aún no hay transcript de publicación.' } }
        }
        # Mismo share que Write-PublishLogTail: el transcript puede estar abierto
        # por la tarea en este momento.
        $fs = [IO.File]::Open($logPath, [IO.FileMode]::Open, [IO.FileAccess]::Read,
                              [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
        try {
            $from = [Math]::Max(0, $fs.Length - 65536)
            [void]$fs.Seek($from, [IO.SeekOrigin]::Begin)
            $reader = New-Object IO.StreamReader($fs)
            $tail = $reader.ReadToEnd()
        }
        finally { $fs.Dispose() }
        return [pscustomobject]@{ status = 200; text = $tail }
    }

    [pscustomobject]@{ status = 404; body = @{ error = "Ruta desconocida: $Method $Path" } }
}

function Resume-StrandedQueue {
    # El drenador solo se dispara con cada 202. Una orden encolada mientras el
    # listener se reiniciaba (típicamente, justo tras un /api/update) se quedaría
    # varada hasta la siguiente orden: al arrancar el listener se despierta al
    # drenador si hay cola. Devuelve si lo ha disparado.
    param([Parameter(Mandatory)][string]$DataDir, [string]$DrainerTaskName = 'Publish Queue Drainer', [string]$AuditPath)
    $disparado = $false
    foreach ($c in @('publish', 'dbrefresh')) {
        if (-not @(Get-DeployQueue -DataDir $DataDir -Lane $c).Count) { continue }
        $drenador = if ($c -eq 'publish') { $DrainerTaskName } else { (Get-Lane -Lane $c -DataDir $DataDir).drainer }
        try { Start-PublishTask -TaskName $drenador -DataDir $DataDir; $disparado = $true }
        catch {
            if ($AuditPath) {
                "$((Get-Date).ToString('s')) | - | no se pudo disparar el drenador '$drenador' al arrancar: $($_.Exception.Message)" |
                    Add-Content $AuditPath -Encoding UTF8 -ErrorAction SilentlyContinue
            }
        }
    }
    $disparado
}

function Start-DeployEndpoint {
    <#
    .SYNOPSIS
        Arranca el listener HTTP del endpoint de despliegue (bloqueante).

    .DESCRIPTION
        Escucha SOLO en 127.0.0.1: a internet se expone a través del site de IIS
        que hace reverse proxy con hostname y TLS (ver docs\deploy-endpoint.md).
        Corre sin privilegios a propósito — lo único que hace es escribir la
        orden y disparar la tarea elevada 'Publish Local', igual que
        Request-Publish. Cada petición queda auditada en endpoint.log (fecha,
        IP de X-Forwarded-For, ruta, status).
    #>
    [CmdletBinding()]
    param(
        [int]$Port = 8770,
        [string]$DataDir,
        [string]$TaskName = 'Publish Local',
        # Tarea que drena la cola: se dispara al encolar (bajo demanda), en vez de
        # tener un proceso sondeando. Consumo en reposo: solo este listener,
        # bloqueado en GetContext (~0 CPU).
        [string]$DrainerTaskName = 'Publish Queue Drainer'
    )
    $ErrorActionPreference = 'Stop'

    $dir = Get-PublishDataDir -DataDir $DataDir
    $token = Get-DeployEndpointToken -DataDir $dir
    $auditPath = Join-Path $dir 'endpoint.log'

    $listener = New-Object Net.HttpListener
    $prefix = "http://127.0.0.1:$Port/"
    $listener.Prefixes.Add($prefix)
    $listener.Start()
    Write-Host "Endpoint de despliegue escuchando en $prefix (tarea destino: '$TaskName')" -ForegroundColor Green

    Resume-StrandedQueue -DataDir $dir -DrainerTaskName $DrainerTaskName -AuditPath $auditPath

    try {
        while ($listener.IsListening) {
            try { $ctx = $listener.GetContext() }
            catch { if ($listener.IsListening) { continue } else { break } }

            $req = $ctx.Request
            $res = $ctx.Response
            # Datos de auditoria capturados ANTES de cerrar la respuesta: sobre un
            # contexto ya cerrado, RemoteEndPoint lanza (era lo que tumbaba el
            # listener tras la primera peticion). La IP real llega en
            # X-Forwarded-For (la pone ARR); en loopback, del RemoteEndPoint.
            $method = $req.HttpMethod
            $rawUrl = $req.RawUrl
            $ip = [string]$req.Headers['X-Forwarded-For']
            if (-not $ip) { try { $ip = $req.RemoteEndPoint.Address.ToString() } catch { $ip = '?' } }
            $status = 500
            $out = $null

            # Ningun fallo de UNA peticion puede tumbar el listener: todo el manejo
            # va en try/catch y el Close y la auditoria en el suyo.
            try {
                try {
                    $body = ''
                    if ($req.HasEntityBody) {
                        if ($req.ContentLength64 -gt 65536) { throw 'Cuerpo demasiado grande (maximo 64 KB).' }
                        $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
                        try { $body = $reader.ReadToEnd() } finally { $reader.Dispose() }
                    }
                    $query = @{}
                    foreach ($k in $req.QueryString.AllKeys) { if ($k) { $query[$k] = $req.QueryString[$k] } }

                    $out = Invoke-DeployEndpointRequest -Method $method -Path $req.Url.AbsolutePath `
                        -Query $query -Body $body -Token ([string]$req.Headers['X-Api-Token']) `
                        -ExpectedToken $token -DataDir $dir -TaskName $TaskName
                }
                catch {
                    $out = [pscustomobject]@{ status = 500; body = @{ error = $_.Exception.Message } }
                }

                if ($out.PSObject.Properties['text'] -and $null -ne $out.text) {
                    $bytes = [Text.Encoding]::UTF8.GetBytes([string]$out.text)
                    $res.ContentType = 'text/plain; charset=utf-8'
                }
                else {
                    $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $out.body -Depth 5))
                    $res.ContentType = 'application/json; charset=utf-8'
                }
                $status = $out.status
                $res.StatusCode = $out.status
                $res.ContentLength64 = $bytes.Length
                $res.OutputStream.Write($bytes, 0, $bytes.Length)
            }
            catch { }
            finally { try { $res.Close() } catch { } }

            try {
                "$((Get-Date).ToString('s')) | $ip | $method $rawUrl | $status" |
                    Add-Content $auditPath -Encoding UTF8
            }
            catch { }

            # Orden encolada (202): disparar el drenador bajo demanda. No hay proceso
            # sondeando; el drenador procesa y termina. Su MultipleInstances=Queue
            # cubre las órdenes que lleguen mientras drena.
            if ($status -eq 202) {
                $drenador = if ($out -and $out.PSObject.Properties['drainer']) { [string]$out.drainer } else { $DrainerTaskName }
                if ($drenador) { try { Start-PublishTask -TaskName $drenador -DataDir $dir }
                catch {
                    "$((Get-Date).ToString('s')) | - | no se pudo disparar el drenador '$drenador': $($_.Exception.Message)" |
                        Add-Content $auditPath -Encoding UTF8 -ErrorAction SilentlyContinue
                } }
            }
        }
    }
    finally {
        $listener.Stop()
        $listener.Close()
    }
}

function Get-DeployTokenStorePath {
    param([Parameter(Mandatory)][string]$Server, [string]$DataDir)
    Join-Path (Join-Path (Get-PublishDataDir -DataDir $DataDir) 'tokens') ($Server + '.txt')
}

function Set-DeployToken {
    <#
    .SYNOPSIS
        Guarda el token del endpoint de un servidor de publicación, por su nombre.

    .DESCRIPTION
        Registro del CLIENTE en %ProgramData%\PublishToIIS\tokens\<server>.txt
        (fuera de git). Con N servidores, cada uno tiene su token: el dashboard y
        Request-RemotePublish lo resuelven por el `server` de cada entorno. Sin
        -Token se pide por consola.

    .EXAMPLE
        Set-DeployToken -Server deployments-76 -Token 1a2b...
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Server,
        [string]$Token,
        [string]$DataDir
    )
    $ErrorActionPreference = 'Stop'
    if (-not $Token) { $Token = (Read-Host "Token del endpoint de '$Server'").Trim() }
    if (-not $Token) { throw 'Token vacío.' }
    $path = Get-DeployTokenStorePath -Server $Server -DataDir $DataDir
    $dir = Split-Path $path -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Set-Content -Path $path -Value $Token -Encoding Ascii -NoNewline
    Write-Host "Token de '$Server' guardado en $path" -ForegroundColor Green
}

function Get-DeployToken {
    <#
    .SYNOPSIS
        Token del endpoint de un servidor (del registro por servidor).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Server, [string]$DataDir)
    $path = Get-DeployTokenStorePath -Server $Server -DataDir $DataDir
    if (Test-Path $path) {
        $t = (Get-Content $path -Raw).Trim()
        if ($t) { return $t }
    }
    # Compat: token único legacy en la variable de entorno.
    if ($env:PUBLISHTOIIS_API_TOKEN) { return $env:PUBLISHTOIIS_API_TOKEN.Trim() }
    $null
}

function Get-DeployServerUrl {
    <#
    .SYNOPSIS
        endpointUrl de un servidor, leído de la sección `servers` de environments.json.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Server)
    $cfgFile = Join-Path $PSScriptRoot '..\config\environments.json'
    $cfg = Get-Content $cfgFile -Raw | ConvertFrom-Json
    $srv = $cfg.servers.$Server
    if (-not $srv -or -not $srv.endpointUrl) {
        throw "El servidor '$Server' no está en la sección 'servers' de environments.json."
    }
    $srv.endpointUrl
}

function Request-RemotePublish {
    <#
    .SYNOPSIS
        Pide una publicación a un servidor remoto a través de su endpoint HTTP.

    .DESCRIPTION
        Es el Request-Publish de larga distancia: POST a /api/publish del
        endpoint (p. ej. https://deployments-76.economitza.com) y sondeo de
        /api/result hasta el desenlace. El token sale de -Token o de la
        variable de entorno PUBLISHTOIIS_API_TOKEN.

    .EXAMPLE
        Request-RemotePublish -Url https://deployments-76.economitza.com -Environment devecoesp1 -Branch main_deploy-20260901 -Execute
    #>
    [CmdletBinding()]
    param(
        # Servidor de publicación (sección `servers` del config): de él se resuelven
        # la URL del endpoint y el token registrado. Alternativa a pasar -Url/-Token.
        [string]$Server,
        [string]$Url,
        [string]$Environment,
        [string]$Branch,
        # Alternativa a -Branch: publica ese commit (SHA de 7 a 40 hex) con HEAD
        # desacoplado, sin necesidad de rama. Viaja en el campo branch de la orden.
        [string]$Commit,
        [switch]$Execute,
        [switch]$OverrideWebconfig,
        # Entorno ad hoc de un worktree efímero: su definición viaja en el cuerpo
        # de la petición, igual que en local, para no tener que darlo de alta en
        # el environments.json del servidor solo para publicar una vez.
        [string]$EnvironmentFile,
        [string]$Token,
        [switch]$NoWait,
        # Límite de la publicación desde que empieza a correr en el servidor (no desde que se encola). Una build
        # del e-market en el 76 tarda unos 20 minutos; 1800 s es lo mismo que espera el drenador del endpoint.
        [int]$TimeoutSeconds = 1800,
        # Tope de la espera en la cola del endpoint, aparte: detrás de otras publicaciones puede pasar de una build.
        [int]$QueueTimeoutSeconds = 3600,
        [int]$PollSeconds = 5,
        # Quién pide: por defecto EQUIPO\usuario de este proceso. Viaja en la orden
        # hasta deploy-info.json (requestedBy) para saber quién disparó cada deploy.
        [string]$RequestedBy = (Get-RequesterIdentity)
    )
    $ErrorActionPreference = 'Stop'

    $Branch = Resolve-PublishRef -Branch $Branch -Commit $Commit

    if ($Server) {
        if (-not $Url)   { $Url = Get-DeployServerUrl -Server $Server }
        if (-not $Token) { $Token = Get-DeployToken -Server $Server }
    }
    if (-not $Url) { throw 'Falta -Url o -Server (para resolver la URL del endpoint).' }
    if (-not $Token) { $Token = $env:PUBLISHTOIIS_API_TOKEN }
    if (-not $Token) {
        throw "Sin token: pásalo con -Token, o usa -Server <nombre> con el token registrado (Set-DeployToken -Server <nombre>), o define PUBLISHTOIIS_API_TOKEN."
    }
    $envDef = $null
    if ($EnvironmentFile) {
        $envDef = Read-AdHocEnvironment -Path $EnvironmentFile
        if ($Environment -and $Environment -ne $envDef.name) {
            throw "-Environment '$Environment' no coincide con el name '$($envDef.name)' de '$EnvironmentFile'."
        }
        $Environment = $envDef.name
    }
    if (-not $Environment) { throw 'Indica -Environment (config del servidor) o -EnvironmentFile (entorno ad hoc).' }

    $Url = $Url.TrimEnd('/')
    $headers = @{ 'X-Api-Token' = $Token }
    $cuerpo = [ordered]@{
        environment = $Environment; branch = $Branch
        execute = [bool]$Execute; overrideWebconfig = [bool]$OverrideWebconfig
        requestedBy = $RequestedBy
    }
    if ($envDef) { $cuerpo.environmentDef = $envDef }
    $payload = [pscustomobject]$cuerpo | ConvertTo-Json -Compress -Depth 6

    try {
        $trig = Invoke-RestMethod -Method Post -Uri "$Url/api/publish" -Headers $headers `
            -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($payload))
    }
    catch {
        $detail = if ($_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
        throw "El endpoint rechazó la orden: $detail"
    }
    $pos = if ($trig.position -gt 1) { " (posición $($trig.position) en la cola)" } else { '' }
    Write-Host "Orden encolada (runId $($trig.runId))$pos. La publicación corre en el servidor." -ForegroundColor Gray
    if (@($trig.superseded | Where-Object { $_ }).Count) {
        Write-Host "Sustituye a la que esperaba para '$Environment': $(@($trig.superseded) -join ', ')" -ForegroundColor Yellow
    }
    if ($NoWait) { return $trig }

    Wait-RemoteResult -Url $Url -Headers $headers -RunId $trig.runId -TimeoutSeconds $TimeoutSeconds -QueueTimeoutSeconds $QueueTimeoutSeconds -PollSeconds $PollSeconds
}

function Wait-RemoteResult {
    # Sondea /api/result de un endpoint remoto hasta ok/error. Dos límites aparte: -QueueTimeoutSeconds para que
    # la orden empiece (la cola es FIFO y puede tener delante builds de 20 minutos) y -TimeoutSeconds desde que
    # pasa a running. Con uno solo contado desde el encolado, una publicación que esperó turno daba «Timeout» y
    # terminaba bien después.
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][hashtable]$Headers,
        [Parameter(Mandatory)][string]$RunId,
        [int]$TimeoutSeconds = 1800,
        [int]$QueueTimeoutSeconds = 3600,
        [int]$PollSeconds = 5
    )
    $finCola = (Get-Date).AddSeconds($QueueTimeoutSeconds)
    $finEjecucion = $null
    $lastStatus = ''
    while ($true) {
        $ahora = Get-Date
        if ($finEjecucion -and $ahora -ge $finEjecucion) {
            throw "Timeout de $TimeoutSeconds s desde que empezó a correr (runId $RunId). Mira $Url/api/log con el token."
        }
        if (-not $finEjecucion -and $ahora -ge $finCola) {
            throw "La orden lleva $QueueTimeoutSeconds s en cola sin empezar (runId $RunId). Mira $Url/api/queue con el token."
        }
        Start-Sleep -Seconds $PollSeconds
        try {
            $result = Invoke-RestMethod -Method Get -Uri "$Url/api/result?runId=$RunId" -Headers $Headers
        }
        catch { continue } # un poll fallido (red, proxy reciclando) no aborta la espera
        if ($result.status -eq 'ok' -or $result.status -eq 'error') {
            # Sustituida por otra del mismo entorno o cancelada: no es un fallo, amarillo y con su nombre.
            $color = if ($result.status -eq 'ok') { 'Green' } elseif ($result.outcome) { 'Yellow' } else { 'Red' }
            $etiqueta = if ($result.outcome) { [string]$result.outcome } else { $result.status }
            Write-Host "RESULT: $etiqueta $($result.message)" -ForegroundColor $color
            return $result
        }
        # El límite de ejecución empieza la primera vez que se la ve corriendo
        if ($result.status -eq 'running' -and -not $finEjecucion) { $finEjecucion = (Get-Date).AddSeconds($TimeoutSeconds) }
        # queued / running: eco del cambio de estado sin spamear cada poll
        if ($result.status -ne $lastStatus) {
            $lastStatus = $result.status
            $detalle = if ($result.status -eq 'queued') { " (posición $($result.position))" } else { '' }
            Write-Host "  ...$($result.status)$detalle" -ForegroundColor DarkGray
        }
    }
}

function Invoke-RemoteCancel {
    # POST /api/cancel. Un 404 o un 409 (runId desconocido, cambio de versión en curso) traen su explicación en el
    # cuerpo: se devuelve igual que un 200, con el aviso en pantalla.
    param([Parameter(Mandatory)]$Endpoint, [Parameter(Mandatory)][hashtable]$Payload)
    $json = $Payload | ConvertTo-Json -Compress
    try {
        Invoke-RestMethod -Method Post -Uri "$($Endpoint.url)/api/cancel" -Headers $Endpoint.headers `
            -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($json))
    }
    catch {
        $detalle = if ($_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
        try { $r = $detalle | ConvertFrom-Json } catch { throw "El endpoint rechazó la cancelación: $detalle" }
        if (-not $r.state) { throw "El endpoint rechazó la cancelación: $detalle" }
        Write-Warning $r.message
        $r
    }
}

function Stop-RemotePublish {
    <#
    .SYNOPSIS
        Cancela una orden de un servidor remoto por runId (POST /api/cancel): si espera en la cola, la quita; si
        está en marcha, la aborta.

    .DESCRIPTION
        Una publicación en marcha se para en la fase en curso con el site intacto (construye en <site>_releasing).
        No se aborta durante el cambio de versión del site (state swapping, 409) ni un refresco de BD (refused).
        Quien esperaba esa orden recibe status error con outcome cancelled.

    .EXAMPLE
        Stop-RemotePublish -Server deployments-76 -RunId 3d7d5c52-b9d9-45da-a58e-17c718066c9e
    #>
    [CmdletBinding()]
    param(
        [string]$Server,
        [string]$Url,
        [string]$Token,
        [Parameter(Mandatory)][string]$RunId,
        [string]$RequestedBy
    )
    $ep = Resolve-RemoteEndpoint -Server $Server -Url $Url -Token $Token
    $quien = if ($RequestedBy) { $RequestedBy } else { Get-RequesterIdentity }
    Invoke-RemoteCancel -Endpoint $ep -Payload @{ runId = $RunId; requestedBy = $quien }
}

function Clear-RemoteQueue {
    <#
    .SYNOPSIS
        Vacía la cola de un servidor remoto (POST /api/cancel con all): cancela todo lo que espera y, con
        -IncludeRunning, aborta también lo que corre.

    .EXAMPLE
        Clear-RemoteQueue -Server deployments-76
        Clear-RemoteQueue -Server deployments-76 -IncludeRunning
    #>
    [CmdletBinding()]
    param(
        [string]$Server,
        [string]$Url,
        [string]$Token,
        [switch]$IncludeRunning,
        [string]$RequestedBy
    )
    $ep = Resolve-RemoteEndpoint -Server $Server -Url $Url -Token $Token
    $quien = if ($RequestedBy) { $RequestedBy } else { Get-RequesterIdentity }
    $r = Invoke-RemoteCancel -Endpoint $ep -Payload @{ all = $true; includeRunning = [bool]$IncludeRunning; requestedBy = $quien }
    @($r.results)
}

function Request-RemoteDbRefresh {
    <#
    .SYNOPSIS
        Refresca la BD de un entorno de test de un servidor remoto (réplica -> test + sanitización de correos y contraseñas).

    .DESCRIPTION
        POST a /api/dbrefresh del endpoint: el servidor encola el refresco en la
        misma cola FIFO que las publicaciones y la tarea elevada ejecuta
        Invoke-DbRefreshOrder (el tools\db-refresh\Sync-TestDatabase.ps1 del
        checkout del entorno contra la BD del Web.config del site). Sin -Execute
        es un DRY-RUN que valida conexión con réplica y destino y deja el plan en
        el log. Con -ShowLog, al terminar trae la cola del transcript (/api/log),
        que es donde está el plan de tablas y el detalle de cada fase.

    .EXAMPLE
        Request-RemoteDbRefresh -Server deployments-76 -Environment devecoesp1 -ShowLog

    .EXAMPLE
        Request-RemoteDbRefresh -Server deployments-76 -Environment devecoesp1 -Execute
    #>
    [CmdletBinding()]
    param(
        [string]$Server,
        [string]$Url,
        [string]$Token,
        [Parameter(Mandatory)][string]$Environment,
        [string]$TestEmail,
        [string[]]$Tables,
        [switch]$Execute,
        [switch]$NoWait,
        [switch]$ShowLog,
        [int]$TimeoutSeconds = 3600,
        [int]$PollSeconds = 10,
        [string]$RequestedBy = (Get-RequesterIdentity)
    )
    $ErrorActionPreference = 'Stop'
    $ep = Resolve-RemoteEndpoint -Server $Server -Url $Url -Token $Token
    $Tables = @($Tables | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $payload = [pscustomobject]@{
        environment = $Environment; testEmail = $TestEmail; tables = $Tables
        execute = [bool]$Execute; requestedBy = $RequestedBy
    } | ConvertTo-Json -Compress
    try {
        $trig = Invoke-RestMethod -Method Post -Uri "$($ep.url)/api/dbrefresh" -Headers $ep.headers `
            -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($payload))
    }
    catch {
        $detail = if ($_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
        throw "El endpoint rechazó el refresco: $detail (¿el servidor corre una versión sin /api/dbrefresh? Request-RemoteUpdate primero)."
    }
    $pos = if ($trig.position -gt 1) { " (posición $($trig.position) en la cola)" } else { '' }
    $modo = if ($Execute) { 'EXECUTE' } else { 'DRY-RUN' }
    Write-Host "Refresco de BD de $Environment encolado en $modo (runId $($trig.runId))$pos." -ForegroundColor Gray
    if ($NoWait) { return $trig }

    $result = Wait-RemoteResult -Url $ep.url -Headers $ep.headers -RunId $trig.runId -TimeoutSeconds $TimeoutSeconds -PollSeconds $PollSeconds
    if ($ShowLog) {
        $consulta = if ($trig.lane -eq 'dryrun') { "runId=$($trig.runId)" } elseif ($trig.lane) { "lane=$($trig.lane)" } else { 'lane=publish' }
        try { Invoke-RestMethod -Method Get -Uri "$($ep.url)/api/log?$consulta" -Headers $ep.headers | Write-Host }
        catch { Write-Warning "No se pudo leer /api/log: $($_.Exception.Message)" }
    }
    return $result
}

function Request-RemoteRecycle {
    <#
    .SYNOPSIS
        Recicla el app pool de un entorno de un servidor remoto, sin publicar ni RDP.

    .DESCRIPTION
        POST a /api/recycle: el servidor encola la orden en la misma cola FIFO que
        las publicaciones y la tarea elevada recicla el pool del site (lo arranca si
        estaba parado). Sirve para que una API relea su appsettings.json o un
        e-market su Web.config después de editarlos en el servidor.

    .EXAMPLE
        Request-RemoteRecycle -Server deployments-76 -Environment devecoandapi1
    #>
    [CmdletBinding()]
    param(
        [string]$Server,
        [string]$Url,
        [string]$Token,
        [Parameter(Mandatory)][string]$Environment,
        [switch]$NoWait,
        [int]$TimeoutSeconds = 300,
        [int]$PollSeconds = 3,
        [string]$RequestedBy = (Get-RequesterIdentity)
    )
    $ErrorActionPreference = 'Stop'
    $ep = Resolve-RemoteEndpoint -Server $Server -Url $Url -Token $Token
    $payload = [pscustomobject]@{ environment = $Environment; requestedBy = $RequestedBy } | ConvertTo-Json -Compress
    try {
        $trig = Invoke-RestMethod -Method Post -Uri "$($ep.url)/api/recycle" -Headers $ep.headers `
            -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($payload))
    }
    catch {
        $detail = if ($_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
        throw "El endpoint rechazó el reciclado: $detail (¿el servidor corre una versión sin /api/recycle? Request-RemoteUpdate primero)."
    }
    $pos = if ($trig.position -gt 1) { " (posición $($trig.position) en la cola)" } else { '' }
    Write-Host "Reciclado de $Environment encolado (runId $($trig.runId))$pos." -ForegroundColor Gray
    if ($NoWait) { return $trig }
    Wait-RemoteResult -Url $ep.url -Headers $ep.headers -RunId $trig.runId -TimeoutSeconds $TimeoutSeconds -PollSeconds $PollSeconds
}

function Resolve-RemoteEndpoint {
    # URL y token del endpoint a partir de -Server (sección `servers` + token
    # registrado), de -Url/-Token explícitos o de PUBLISHTOIIS_API_TOKEN.
    param([string]$Server, [string]$Url, [string]$Token)
    if ($Server) {
        if (-not $Url)   { $Url = Get-DeployServerUrl -Server $Server }
        if (-not $Token) { $Token = Get-DeployToken -Server $Server }
    }
    if (-not $Url) { throw 'Falta -Url o -Server (para resolver la URL del endpoint).' }
    if (-not $Token) { $Token = $env:PUBLISHTOIIS_API_TOKEN }
    if (-not $Token) {
        throw "Sin token: pásalo con -Token, o usa -Server <nombre> con el token registrado (Set-DeployToken -Server <nombre>), o define PUBLISHTOIIS_API_TOKEN."
    }
    [pscustomobject]@{ url = $Url.TrimEnd('/'); headers = @{ 'X-Api-Token' = $Token } }
}

function Get-RemoteDeployVersion {
    <#
    .SYNOPSIS
        Versión, commit y rama del publicador que corre en un servidor remoto (GET /api/version).

    .EXAMPLE
        Get-RemoteDeployVersion -Server deployments-76
    #>
    [CmdletBinding()]
    param(
        [string]$Server,
        [string]$Url,
        [string]$Token,
        [int]$TimeoutSec = 15
    )
    $ErrorActionPreference = 'Stop'
    $ep = Resolve-RemoteEndpoint -Server $Server -Url $Url -Token $Token
    Invoke-RestMethod -Method Get -Uri "$($ep.url)/api/version" -Headers $ep.headers -TimeoutSec $TimeoutSec
}

function Invoke-RemoteSiteQuery($Ep, [string]$Ruta, [hashtable]$Query, [int]$TimeoutSec) {
    $qs = ($Query.GetEnumerator() | Where-Object { $null -ne $_.Value -and "$($_.Value)" -ne '' } |
        ForEach-Object { "$($_.Key)=$([uri]::EscapeDataString([string]$_.Value))" }) -join '&'
    Invoke-RestMethod -Method Get -Uri ($Ep.url + $Ruta + '?' + $qs) -Headers $Ep.headers -TimeoutSec $TimeoutSec
}

function Get-RemoteSiteConfig {
    <#
    .SYNOPSIS
        Configuración del site de un entorno remoto, con los secretos tapados (GET /api/config).
    .DESCRIPTION
        appSettings y cadenas de conexión ya leídos, el texto de cada *.config / appsettings*.json de la raíz
        y el deploy-info.json. Contraseñas, claves y tokens llegan como ***.
    .EXAMPLE
        (Get-RemoteSiteConfig -Server deployments-76 -Environment devecoesp-audit).appSettings.UrlApiEconomitza
    #>
    [CmdletBinding()]
    param([string]$Server, [string]$Url, [string]$Token, [Parameter(Mandatory)][string]$Environment, [int]$TimeoutSec = 30)
    $ErrorActionPreference = 'Stop'
    $ep = Resolve-RemoteEndpoint -Server $Server -Url $Url -Token $Token
    Invoke-RemoteSiteQuery $ep '/api/config' @{ environment = $Environment } $TimeoutSec
}

function Set-RemotePublishSecret {
    <#
    .SYNOPSIS
        Guarda un secreto de un entorno en el almacén del servidor remoto (POST /api/secret), para su parche del web.config.
    .DESCRIPTION
        El valor llega por la tubería (o -Value), viaja en el cuerpo de la petición por HTTPS y ni se imprime ni vuelve:
        se puede encadenar desde donde vive el secreto sin que pase por la consola. Lo usa la siguiente publicación
        del entorno, al resolver los {secreto:Nombre} de tools/deploy/webconfig/<entorno>.xdt.
    .EXAMPLE
        ssh rows 'grep -oE "test=[^;]+" ~/mensajeria-datos/traspaso.env | cut -d= -f2' |
            Set-RemotePublishSecret -Server deployments-76 -Environment devecoand1 -Name RowsTraspasoSecreto
    #>
    [CmdletBinding()]
    param([string]$Server, [string]$Url, [string]$Token, [Parameter(Mandatory)][string]$Environment,
        [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory, ValueFromPipeline)][AllowEmptyString()][string]$Value,
        [int]$TimeoutSec = 30)
    begin { $partes = New-Object System.Collections.Generic.List[string] }
    process { $partes.Add($Value) }
    end {
        $ErrorActionPreference = 'Stop'
        $valor = (($partes | Where-Object { $_.Trim() }) -join "`n").Trim()
        if (-not $valor) { throw "El secreto '$Name' llega vacío: no se envía nada." }
        if ($valor.Contains("`n")) { throw "El secreto '$Name' trae varias líneas: se espera un solo valor." }
        $ep = Resolve-RemoteEndpoint -Server $Server -Url $Url -Token $Token
        $cuerpo = @{ environment = $Environment; name = $Name; value = $valor } | ConvertTo-Json -Compress
        Invoke-RestMethod -Method Post -Uri ($ep.url + '/api/secret') -Headers $ep.headers `
            -Body ([Text.Encoding]::UTF8.GetBytes($cuerpo)) -ContentType 'application/json; charset=utf-8' -TimeoutSec $TimeoutSec
    }
}

function Get-RemotePublishSecretNames {
    <#
    .SYNOPSIS
        Los nombres de los secretos que el servidor remoto tiene guardados para un entorno (GET /api/secrets). Nunca los valores.
    #>
    [CmdletBinding()]
    param([string]$Server, [string]$Url, [string]$Token, [Parameter(Mandatory)][string]$Environment, [int]$TimeoutSec = 30)
    $ErrorActionPreference = 'Stop'
    $ep = Resolve-RemoteEndpoint -Server $Server -Url $Url -Token $Token
    (Invoke-RemoteSiteQuery $ep '/api/secrets' @{ environment = $Environment } $TimeoutSec).names
}

function Get-RemoteSiteFiles {
    <#
    .SYNOPSIS
        Ficheros del site de un entorno remoto con tamaño, fecha y sha256 calculado en el servidor (GET /api/files).
    .DESCRIPTION
        Sin -All deja fuera lo que solo cambia en el site vivo (Logs, Upload, App_Data, tmp, *.log) y los
        sellos. -Path acota a una subcarpeta (bin, Views…); -NoHash no calcula los sha256.
    .EXAMPLE
        Get-RemoteSiteFiles -Server deployments-76 -Environment devecoesp-audit -Path bin | Where-Object path -like '*CentralCompres*'
    #>
    [CmdletBinding()]
    param([string]$Server, [string]$Url, [string]$Token, [Parameter(Mandatory)][string]$Environment,
        [string]$Path, [switch]$NoHash, [switch]$All, [int]$TimeoutSec = 300)
    $ErrorActionPreference = 'Stop'
    $ep = Resolve-RemoteEndpoint -Server $Server -Url $Url -Token $Token
    $q = @{ environment = $Environment; path = $Path }
    if ($NoHash) { $q.hash = '0' }
    if ($All) { $q.all = '1' }
    (Invoke-RemoteSiteQuery $ep '/api/files' $q $TimeoutSec).files
}

function Get-RemoteSiteFile {
    <#
    .SYNOPSIS
        Un fichero del site de un entorno remoto (GET /api/file).
    .DESCRIPTION
        La configuración (*.config, appsettings*.json) llega como texto con los secretos tapados; el resto,
        en binario: con -OutFile se guarda, sin él se devuelven los bytes. Tope de 25 MB por fichero.
    .EXAMPLE
        Get-RemoteSiteFile -Server deployments-76 -Environment devecoesp-audit -Path bin/CentralCompres.dll -OutFile $env:TEMP\cc.dll
    #>
    [CmdletBinding()]
    param([string]$Server, [string]$Url, [string]$Token, [Parameter(Mandatory)][string]$Environment,
        [Parameter(Mandatory)][string]$Path, [string]$OutFile, [int]$TimeoutSec = 300)
    $ErrorActionPreference = 'Stop'
    $ep = Resolve-RemoteEndpoint -Server $Server -Url $Url -Token $Token
    $r = Invoke-RemoteSiteQuery $ep '/api/file' @{ environment = $Environment; path = $Path } $TimeoutSec
    if ($r.masked) {
        if ($OutFile) { [IO.File]::WriteAllText($OutFile, $r.text, (New-Object System.Text.UTF8Encoding($false))); return Get-Item $OutFile }
        return $r.text
    }
    $bytes = [Convert]::FromBase64String($r.base64)
    if ($OutFile) { [IO.File]::WriteAllBytes($OutFile, $bytes); return Get-Item $OutFile }
    , $bytes
}

function Test-RemoteSiteManifest {
    <#
    .SYNOPSIS
        ¿Sigue el site siendo el build que se publicó? Compara su deploy-manifest.json con los ficheros de ahora.
    .DESCRIPTION
        Devuelve una fila por diferencia (cambiado, falta, nuevo) con su ruta; ninguna fila = idéntico. Deja
        fuera lo que solo cambia en el site vivo, igual que el manifiesto. Un site publicado antes de la
        0.14.0 no tiene manifiesto.
    .EXAMPLE
        Test-RemoteSiteManifest -Server deployments-76 -Environment devecoesp-audit | Format-Table
    #>
    [CmdletBinding()]
    param([string]$Server, [string]$Url, [string]$Token, [Parameter(Mandatory)][string]$Environment, [int]$TimeoutSec = 300)
    $ErrorActionPreference = 'Stop'
    $comun = @{ Server = $Server; Url = $Url; Token = $Token; Environment = $Environment; TimeoutSec = $TimeoutSec }
    try { $bytes = Get-RemoteSiteFile @comun -Path 'deploy-manifest.json' }
    catch { throw "El site de '$Environment' no tiene deploy-manifest.json (publicado con un publicador anterior a la 0.14.0): $($_.Exception.Message)" }
    $manifiesto = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xFEFF) | ConvertFrom-Json
    $esperado = @{}; foreach ($f in $manifiesto.files) { $esperado[$f.path] = $f }
    $actual = @{}; foreach ($f in @(Get-RemoteSiteFiles @comun)) { $actual[$f.path] = $f }
    $filas = foreach ($p in $esperado.Keys) {
        if (-not $actual.ContainsKey($p)) { [pscustomobject]@{ estado = 'falta'; path = $p; esperado = $esperado[$p].sha256; actual = $null } }
        elseif ($actual[$p].sha256 -ne $esperado[$p].sha256) { [pscustomobject]@{ estado = 'cambiado'; path = $p; esperado = $esperado[$p].sha256; actual = $actual[$p].sha256 } }
    }
    $nuevos = foreach ($p in $actual.Keys) { if (-not $esperado.ContainsKey($p)) { [pscustomobject]@{ estado = 'nuevo'; path = $p; esperado = $null; actual = $actual[$p].sha256 } } }
    @($filas) + @($nuevos) | Where-Object { $_ } | Sort-Object estado, path
}

function Request-RemoteUpdate {
    <#
    .SYNOPSIS
        Actualiza el publicador de un servidor remoto a través de su endpoint HTTP, sin RDP.

    .DESCRIPTION
        POST a /api/update: el servidor encola la actualización en la misma cola
        FIFO que los despliegues (nunca se actualiza a mitad de un publish), la
        tarea elevada hace git pull --ff-only + reinstalación y reinicia el
        listener del endpoint. Esta función sondea /api/result hasta el desenlace
        —tolerando el corte de unos segundos del reinicio— y termina consultando
        /api/version para enseñar el salto de versión.

        Requisito único: que el servidor ya corra una versión con soporte de
        /api/update (0.5.0 o superior). La primera vez se actualiza por RDP.

    .EXAMPLE
        Request-RemoteUpdate -Server deployments-76
    #>
    [CmdletBinding()]
    param(
        [string]$Server,
        [string]$Url,
        [string]$Token,
        [switch]$NoWait,
        [int]$TimeoutSeconds = 600,
        [int]$PollSeconds = 5,
        [string]$RequestedBy = (Get-RequesterIdentity)
    )
    $ErrorActionPreference = 'Stop'
    $ep = Resolve-RemoteEndpoint -Server $Server -Url $Url -Token $Token

    $payload = @{ requestedBy = $RequestedBy } | ConvertTo-Json -Compress
    try {
        $trig = Invoke-RestMethod -Method Post -Uri "$($ep.url)/api/update" -Headers $ep.headers `
            -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($payload))
    }
    catch {
        $detail = if ($_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
        throw "El endpoint rechazó la orden de actualización: $detail (¿el servidor aún corre una versión sin /api/update? Entonces esta vez toca RDP + Update-PublishToIIS)."
    }
    $antes = if ($trig.current) { "$($trig.current.version) ($($trig.current.commit))" } else { '?' }
    $pos = if ($trig.position -gt 1) { " (posición $($trig.position) en la cola)" } else { '' }
    Write-Host "Actualización encolada (runId $($trig.runId))$pos. Versión actual del servidor: $antes." -ForegroundColor Gray
    if ($NoWait) { return $trig }

    # La misma espera que una publicación: el límite cuenta desde que corre, y la cola tiene el suyo. Contado desde el
    # encolado, una actualización detrás de una publicación de 20 minutos daba «Timeout» y luego se aplicaba igual
    # (30/11/2026). Los polls fallidos mientras el listener se reinicia al final no cortan la espera.
    $result = Wait-RemoteResult -Url $ep.url -Headers $ep.headers -RunId $trig.runId -TimeoutSeconds $TimeoutSeconds -PollSeconds $PollSeconds
    if ($result.status -ne 'ok') { return $result }

    # El listener acaba de reiniciarse con el código nuevo: darle unos segundos.
    $despues = $null
    $verDeadline = (Get-Date).AddSeconds(90)
    while ((Get-Date) -lt $verDeadline) {
        try { $despues = Get-RemoteDeployVersion -Url $ep.url -Token $ep.headers['X-Api-Token']; break }
        catch { Start-Sleep -Seconds 3 }
    }
    if ($despues) {
        Write-Host "Servidor $($despues.host): $antes -> $($despues.version) ($($despues.commit), rama $($despues.branch))" -ForegroundColor Green
        $result | Add-Member -NotePropertyName version -NotePropertyValue $despues -Force
    }
    else {
        Write-Warning "El endpoint no ha vuelto a responder en 90 s tras el reinicio; comprueba la tarea 'Publish Endpoint' en el servidor."
    }
    return $result
}

function Register-DeployEndpoint {
    <#
    .SYNOPSIS
        Prepara el servidor para el despliegue remoto, sin tener que saber dónde
        está el repo ni ejecutar scripts desde una carpeta concreta.

    .DESCRIPTION
        Localiza la copia de trabajo con Get-PublishToIISRepo y ejecuta
        tools\Register-DeployEndpointTask.ps1: genera el token de API, reserva la
        URL ACL del loopback y registra + arranca las tareas 'Publish Endpoint' y
        'Publish Queue Drainer'. El script se auto-eleva por UAC. Tras importar el
        módulo, basta `Register-DeployEndpoint` desde cualquier ruta.

    .EXAMPLE
        Register-DeployEndpoint
    .EXAMPLE
        Register-DeployEndpoint -Port 8771
    #>
    [CmdletBinding()]
    param(
        [int]$Port = 8770,
        [string]$RepoPath
    )
    $repo = Get-PublishToIISRepo -RepoPath $RepoPath
    $script = Join-Path $repo 'tools\Register-DeployEndpointTask.ps1'
    if (-not (Test-Path $script)) {
        throw "No se encontró $script. Actualiza el repo (Update-PublishToIIS) para traer las tools del endpoint."
    }
    & $script -Port $Port
}

function Test-DeployEndpoint {
    <#
    .SYNOPSIS
        Comprueba que el listener del endpoint responde (GET /health en loopback).

    .DESCRIPTION
        Devuelve $true si el endpoint está vivo. Es la comprobación rápida tras
        Register-DeployEndpoint. No pasa por IIS: prueba directamente el loopback,
        así aísla "el listener corre" de "el reverse proxy está bien montado".
    #>
    [CmdletBinding()]
    param([int]$Port = 8770)
    $url = "http://127.0.0.1:$Port/health"
    try {
        $r = Invoke-RestMethod -Uri $url -TimeoutSec 5
        if ($r.ok) {
            Write-Host "Endpoint OK en $url" -ForegroundColor Green
            return $true
        }
        Write-Warning "Respuesta inesperada de $url."
        return $false
    }
    catch {
        Write-Warning "El endpoint no responde en $url ($($_.Exception.Message)). ¿Arrancó la tarea 'Publish Endpoint'?"
        return $false
    }
}

function Register-DeployProxySite {
    <#
    .SYNOPSIS
        Crea el site IIS reverse-proxy que expone el endpoint, en una llamada.

    .DESCRIPTION
        Envoltorio de tools\Register-DeployProxySite.ps1 (localiza el repo con
        Get-PublishToIISRepo y se auto-eleva por UAC): habilita ARR, deja el
        web.config con la regla de reescritura al listener y el site con binding
        http:80, y **reusa el certificado** que ya cubra el host (el wildcard
        *.economitza.com que ya sirve otros sites) para el https:443 — no saca uno
        nuevo. Requiere URL Rewrite + ARR instalados.

    .EXAMPLE
        Register-DeployProxySite -HostName deployments-76.economitza.com
    .EXAMPLE
        Register-DeployProxySite -HostName deployments-76.economitza.com -FromSite devecoesp1 -RestrictToIp 88.1.2.3
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$HostName,
        [int]$Port = 8770,
        [string]$SiteName = 'deployments-endpoint',
        [string]$RestrictToIp,
        [string]$CertThumbprint,
        [string]$FromSite,
        [switch]$DryRun,
        [string]$RepoPath
    )
    $repo = Get-PublishToIISRepo -RepoPath $RepoPath
    $script = Join-Path $repo 'tools\Register-DeployProxySite.ps1'
    if (-not (Test-Path $script)) {
        throw "No se encontró $script. Actualiza el repo (Update-PublishToIIS) para traer las tools del endpoint."
    }
    $splat = @{ HostName = $HostName; Port = $Port; SiteName = $SiteName }
    if ($RestrictToIp)   { $splat.RestrictToIp = $RestrictToIp }
    if ($CertThumbprint) { $splat.CertThumbprint = $CertThumbprint }
    if ($FromSite)       { $splat.FromSite = $FromSite }
    if ($DryRun)         { $splat.DryRun = $true }
    & $script @splat
}

function Register-Dashboard {
    <#
    .SYNOPSIS
        Registra el dashboard como servicio: tarea 'Publish Dashboard', cliente
        SIN privilegios, headless (pythonw, sin consola), que arranca con Windows.

    .DESCRIPTION
        Envoltorio de tools\Register-DashboardTask.ps1 (localiza el repo y se
        auto-eleva por UAC solo para registrar). Quita la dependencia de tener una
        consola PowerShell abierta: el dashboard pasa a ser un cliente que solo
        toca los endpoints, sin elevación.

    .EXAMPLE
        Register-Dashboard
    #>
    [CmdletBinding()]
    param([int]$Port = 8765, [string]$RepoPath)
    $repo = Get-PublishToIISRepo -RepoPath $RepoPath
    $script = Join-Path $repo 'tools\Register-DashboardTask.ps1'
    if (-not (Test-Path $script)) {
        throw "No se encontró $script. Actualiza el repo (Update-PublishToIIS)."
    }
    & $script -Port $Port
}

# ---------------------------------------------------------------------------
# Hotfix en caliente
#
# Publish reconstruye el site entero y lo activa con un swap de carpetas: es lo
# correcto para una entrega, pero cuesta minutos y una parada del app pool por
# cada vuelta. Para iterar sobre un entorno de test (afinar una vista, un js, un
# calculo) el hotfix aplica SOLO el delta sobre el site VIVO.
#
# Lo que cuesta cada clase de fichero, que es lo que decide si compensa:
#   - estaticos (Content, Scripts, imagenes): nada, la siguiente peticion ya los
#     sirve.
#   - vistas .cshtml: Razor recompila esa vista a demanda. Ojo al limite
#     numRecompilesBeforeAppRestart (15 por defecto): a la decimosexta, reciclado.
#   - bin\*.dll y Global.asax: System.Web vigila bin y RECICLA el AppDomain. No se
#     para el pool ni se reinicia IIS, pero el sessionState de central-de-compres
#     es InProc, asi que las sesiones se pierden y la primera peticion paga el JIT.
#
# Un site parcheado deja de ser reproducible desde su rama, asi que el sello lo
# declara (dirty + hotfix[]): nadie debe leer deploy-info.json y creer que sirve
# el commit limpio. El siguiente Publish normal barre el parche, porque el swap
# activa una carpeta nueva.
# ---------------------------------------------------------------------------

function Get-SiteDeployInfo {
    <#
    .SYNOPSIS
        Lee el sello deploy-info.json de un site ya publicado.

    .DESCRIPTION
        El sello lo escribe New-DeployInfo dentro de la carpeta que el swap activa,
        asi que dice que commit sirve el site AHORA: es la base contra la que el
        hotfix calcula su delta. Sin sello no hay hotfix posible.

        Se le quita el BOM a mano porque Set-Content -Encoding UTF8 de PS 5.1 lo
        escribe y ConvertFrom-Json no siempre lo digiere.

    .OUTPUTS
        PSCustomObject con el sello, o $null si no hay o esta ilegible.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Destination)

    $file = Join-Path $Destination 'deploy-info.json'
    if (-not (Test-Path $file)) { return $null }
    try {
        $raw = (Get-Content $file -Raw -Encoding UTF8).TrimStart([char]0xFEFF)
        if (-not $raw.Trim()) { return $null }
        return ($raw | ConvertFrom-Json)
    }
    catch { return $null }
}

function Resolve-HotfixPlan {
    <#
    .SYNOPSIS
        Clasifica un delta de ficheros en lo que se puede aplicar en caliente y lo que no.

    .DESCRIPTION
        Funcion pura (no toca disco, no llama a git) para poder probarla entera:
        recibe rutas relativas al repo y devuelve, por clase, las relativas al
        proyecto web.

            copy     el site los sirve tal cual (vistas, css, js, plantillas).
            build    solo llegan compilados (.cs, .resx, .csproj): exigen MSBuild
                     y, al tocar bin, reciclan el AppDomain.
            config   configuracion del entorno (web.config raiz, connections.config,
                     log4net.config): NUNCA viaja en un hotfix, igual que en Publish,
                     donde cada servidor conserva la suya.
            removed  borrados en el origen: no se tocan en el site salvo que se pida.
            ignored  dentro del proyecto pero sin destino en el site (CHANGELOG.md,
                     scripts de BD, utilidades): se listan, no bloquean.
            unknown  dentro del proyecto pero sin regla conocida: BLOQUEA, porque no
                     se puede afirmar que el hotfix haya llegado entero.
            outside  fuera del proyecto web (tests, docs, tools): no van al site.

        `recycles` avisa de si lo que se va a aplicar tira el AppDomain: lo hace
        cualquier cosa bajo bin\, Global.asax y todo lo que exija compilar.

    .OUTPUTS
        PSCustomObject con una coleccion por clase mas needsBuild y recycles.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()][string[]]$Path = @(),
        [AllowEmptyCollection()][string[]]$Removed = @(),
        # Ruta del proyecto web relativa a la raiz del repo ('CentralCompres').
        # Vacia si el proyecto ES la raiz.
        [string]$ProjectPrefix = ''
    )

    $prefijo = ($ProjectPrefix -replace '\\', '/').Trim('/')
    $carpetasCopiables = @('views/', 'content/', 'scripts/', 'templates/', 'webserv/',
                           'images/', 'img/', 'fonts/', 'areas/', 'app_globalresources/',
                           'app_themes/', 'service references/', 'bin/')
    $extensionesCopiables = @('.cshtml', '.vbhtml', '.css', '.js', '.map', '.html', '.htm',
                              '.png', '.jpg', '.jpeg', '.gif', '.svg', '.ico', '.woff',
                              '.woff2', '.ttf', '.eot', '.xsl', '.xslt')
    # .dbml/.edmx/.tt generan codigo: lo que llega al site es el ensamblado.
    $extensionesBuild = @('.cs', '.vb', '.resx', '.csproj', '.vbproj', '.sln', '.dbml', '.edmx', '.tt', '.settings')
    # Viven en el proyecto pero no tienen destino en el site. No bloquean, pero se
    # listan: un script de BD que no viaja tiene que verse, no desaparecer.
    $extensionesIgnorables = @('.md', '.gitignore', '.gitattributes', '.editorconfig', '.yml', '.yaml',
                               '.ps1', '.py', '.sh', '.sql', '.user', '.log', '.bak', '.orig')
    $configEntorno = @('web.config', 'web_local.config', 'connections.config', 'log4net.config')
    # Ficheros de la herramienta que viven en la raiz del worktree por convencion:
    # el entorno ad hoc del publicador y el candado de sesion. Sin esto, publicar un
    # worktree efimero con .publish-env.json bloqueaba todos sus hotfixes.
    $ficherosHerramienta = @('.publish-env.json', '.claude-session.lock', 'deploy-info.json')

    $clasificar = {
        param([string]$ruta)

        $n = ($ruta -replace '\\', '/').Trim('/')
        if ($n.StartsWith('./')) { $n = $n.Substring(2) }
        if (-not $n) { return $null }

        if ($prefijo) {
            $bajoPrefijo = $prefijo.ToLowerInvariant() + '/'
            if (-not $n.ToLowerInvariant().StartsWith($bajoPrefijo)) {
                return [pscustomobject]@{ clase = 'outside'; rel = $n }
            }
            $n = $n.Substring($prefijo.Length + 1)
        }

        $bajo = $n.ToLowerInvariant()
        $ext = [IO.Path]::GetExtension($bajo)

        if ($configEntorno -contains $bajo) { return [pscustomobject]@{ clase = 'config'; rel = $n } }
        if ($ficherosHerramienta -contains $bajo) { return [pscustomobject]@{ clase = 'ignored'; rel = $n } }
        if ($bajo -eq 'packages.config' -or $bajo.StartsWith('app_code/') -or $bajo.StartsWith('properties/')) {
            return [pscustomobject]@{ clase = 'build'; rel = $n }
        }
        if ($extensionesBuild -contains $ext) { return [pscustomobject]@{ clase = 'build'; rel = $n } }
        if ($bajo -eq 'global.asax' -or $extensionesCopiables -contains $ext) {
            return [pscustomobject]@{ clase = 'copy'; rel = $n }
        }
        # Antes que la regla de carpeta: un .sql dentro de Scripts/ no es un recurso
        # del navegador por estar donde esta.
        if ($extensionesIgnorables -contains $ext) { return [pscustomobject]@{ clase = 'ignored'; rel = $n } }
        foreach ($c in $carpetasCopiables) {
            if ($bajo.StartsWith($c)) { return [pscustomobject]@{ clase = 'copy'; rel = $n } }
        }
        [pscustomobject]@{ clase = 'unknown'; rel = $n }
    }

    $copy = New-Object Collections.ArrayList
    $build = New-Object Collections.ArrayList
    $config = New-Object Collections.ArrayList
    $unknown = New-Object Collections.ArrayList
    $ignorados = New-Object Collections.ArrayList
    $outside = New-Object Collections.ArrayList
    $borrados = New-Object Collections.ArrayList

    foreach ($p in $Path) {
        $r = & $clasificar $p
        if (-not $r) { continue }
        switch ($r.clase) {
            'copy' { [void]$copy.Add($r.rel) }
            'build' { [void]$build.Add($r.rel) }
            'config' { [void]$config.Add($r.rel) }
            'outside' { [void]$outside.Add($r.rel) }
            'ignored' { [void]$ignorados.Add($r.rel) }
            default { [void]$unknown.Add($r.rel) }
        }
    }

    # Un borrado que cae en 'build' lo resuelve la propia compilacion (el fichero
    # desaparece del assembly); uno copiable exige quitarlo del site, que es una
    # accion destructiva y por eso va a su propia clase.
    foreach ($p in $Removed) {
        $r = & $clasificar $p
        if (-not $r) { continue }
        switch ($r.clase) {
            'copy' { [void]$borrados.Add($r.rel) }
            'build' { [void]$build.Add($r.rel) }
            'config' { [void]$config.Add($r.rel) }
            'outside' { [void]$outside.Add($r.rel) }
            'ignored' { [void]$ignorados.Add($r.rel) }
            default { [void]$unknown.Add($r.rel) }
        }
    }

    $compilar = @($build | Sort-Object -Unique)
    # App_GlobalResources viaja de las dos formas: el .resx se publica en el site y
    # ademas se compila. Si solo se llevara el ensamblado, el site se quedaria con
    # el .resx viejo al lado.
    foreach ($b in $compilar) {
        $bb = $b.ToLowerInvariant()
        # Solo el .resx: el Designer.cs que lo acompana es codigo fuente y no pinta
        # nada en el site.
        if ($bb.StartsWith('app_globalresources/') -and $bb.EndsWith('.resx')) { [void]$copy.Add($b) }
    }
    $copiar = @($copy | Sort-Object -Unique)
    $reciclaPorCopia = @($copiar | Where-Object {
        $b = $_.ToLowerInvariant(); $b -eq 'global.asax' -or $b.StartsWith('bin/')
    }).Count -gt 0

    [pscustomobject]@{
        copy       = $copiar
        build      = $compilar
        config     = @($config | Sort-Object -Unique)
        removed    = @($borrados | Sort-Object -Unique)
        ignored    = @($ignorados | Sort-Object -Unique)
        unknown    = @($unknown | Sort-Object -Unique)
        outside    = @($outside | Sort-Object -Unique)
        needsBuild = [bool]$compilar.Count
        recycles   = ([bool]$compilar.Count) -or $reciclaPorCopia
    }
}

function Invoke-GitCommand {
    <#
    .SYNOPSIS
        Ejecuta git devolviendo salida y codigo, sin que su stderr rompa la llamada.

    .DESCRIPTION
        git usa stderr tanto para errores como para avisos rutinarios ("CRLF will be
        replaced by LF"). Con $ErrorActionPreference = 'Stop', PowerShell 5.1
        convierte ese stderr en un error TERMINANTE aunque se redirija a $null, de
        modo que un aviso inocuo tumba a quien llama y un "no existe ese commit"
        sale como excepcion cruda en vez de como mensaje util. Aqui se relaja la
        preferencia mientras corre git y se decide por el CODIGO DE SALIDA, que es
        el contrato de git.
    #>
    param(
        [Parameter(Mandatory)][string]$Repo,
        [Parameter(Mandatory)][string[]]$Arguments
    )
    $previo = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $salida = & git -C $Repo @Arguments 2>$null
        $codigo = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $previo }

    [pscustomobject]@{
        output   = @($salida | Where-Object { $null -ne $_ -and "$_".Trim() })
        text     = ((@($salida) -join "`n").Trim())
        exitCode = $codigo
    }
}

function Get-HotfixDelta {
    <#
    .SYNOPSIS
        Calcula, con git, que ha cambiado en el origen desde el commit que sirve el site.

    .DESCRIPTION
        Por defecto compara el commit base con el ARBOL DE TRABAJO (commits nuevos
        + cambios sin commitear + ficheros nuevos sin trackear): es lo que hace util
        el hotfix para iterar, porque no obliga a commitear cada prueba. Con
        -Committed compara solo hasta HEAD.

        Detecta renombrados como borrado + alta (--no-renames) a proposito: al
        hotfix le importa que ficheros hay que poner y cuales sobran, no la
        intencion del cambio.

        NO toca el arbol de trabajo: ni checkout, ni fetch, ni pull. Por eso es
        seguro contra el worktree base de otro, donde un Publish si haria checkout.

    .OUTPUTS
        PSCustomObject con changed, removed, head, branch, dirty y baseIsAncestor.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Repo,
        [Parameter(Mandatory)][string]$BaseCommit,
        [switch]$Committed
    )

    $ErrorActionPreference = 'Stop'
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { throw 'git no esta disponible en el PATH.' }

    if ((Invoke-GitCommand -Repo $Repo -Arguments @('cat-file', '-e', "$BaseCommit^{commit}")).exitCode -ne 0) {
        throw "El commit publicado '$BaseCommit' no existe en '$Repo'. Haz fetch, o publica de nuevo: sin base comun no hay delta que calcular."
    }

    $branch = (Invoke-GitCommand -Repo $Repo -Arguments @('rev-parse', '--abbrev-ref', 'HEAD')).text
    $head = (Invoke-GitCommand -Repo $Repo -Arguments @('rev-parse', 'HEAD')).text
    $headCorto = (Invoke-GitCommand -Repo $Repo -Arguments @('rev-parse', '--short=9', 'HEAD')).text
    $esAncestro = (Invoke-GitCommand -Repo $Repo -Arguments @('merge-base', '--is-ancestor', $BaseCommit, 'HEAD')).exitCode -eq 0

    $hasta = @()
    if ($Committed) { $hasta = @('HEAD') }

    $diffCambios = Invoke-GitCommand -Repo $Repo -Arguments (@('diff', '--name-only', '--no-renames', '--diff-filter=ACMT', $BaseCommit) + $hasta + @('--'))
    if ($diffCambios.exitCode -ne 0) { throw "git diff contra '$BaseCommit' fallo (codigo $($diffCambios.exitCode))." }
    $cambiados = @($diffCambios.output)

    $diffBorrados = Invoke-GitCommand -Repo $Repo -Arguments (@('diff', '--name-only', '--no-renames', '--diff-filter=D', $BaseCommit) + $hasta + @('--'))
    $borrados = @($diffBorrados.output)

    if (-not $Committed) {
        $cambiados += @((Invoke-GitCommand -Repo $Repo -Arguments @('ls-files', '--others', '--exclude-standard')).output)
    }

    $sucio = [bool]@((Invoke-GitCommand -Repo $Repo -Arguments @('status', '--porcelain')).output).Count

    [pscustomobject]@{
        changed        = @($cambiados | Where-Object { $_ } | Sort-Object -Unique)
        removed        = @($borrados | Where-Object { $_ } | Sort-Object -Unique)
        head           = $head
        headShort      = $headCorto
        branch         = $branch
        dirty          = $sucio
        baseIsAncestor = $esAncestro
    }
}

function Get-HotfixTarget {
    <#
    .SYNOPSIS
        Resuelve el entorno de un hotfix: origen, destino, repo y prefijo del proyecto.

    .DESCRIPTION
        Mismas dos vias que Publish: la config central por -Environment o un fichero
        de entorno ad hoc (worktrees efimeros). Ademas localiza la raiz del repo con
        git y calcula el prefijo del proyecto web dentro de el, que es lo que traduce
        las rutas del diff a rutas del site.
    #>
    [CmdletBinding()]
    param([string]$Environment, [string]$EnvironmentFile)

    if ($EnvironmentFile) {
        $def = Read-AdHocEnvironment -Path $EnvironmentFile
        if ($Environment -and $def.name -ne $Environment) {
            throw "El fichero de entorno define '$($def.name)' y se ha pedido '$Environment'."
        }
        $nombre = [string]$def.name
    }
    else {
        if (-not (Get-Command Get-PublishConfig -ErrorAction SilentlyContinue)) {
            $maybeCfg = Join-Path $PSScriptRoot '..\config\config.ps1'
            if (Test-Path $maybeCfg) { . $maybeCfg }
        }
        $def = Get-PublishConfig -Environment $Environment
        $nombre = [string]$def._environment
    }

    if ($nombre -in @('prod', 'staging')) {
        throw "El hotfix no opera sobre '$nombre'. Produccion va por su propio procedimiento."
    }
    if (-not $def.origin -or -not $def.destination) {
        throw "El entorno '$nombre' no declara origin/destination."
    }
    if ((Resolve-PublishKind $def.kind) -ne 'mvc') {
        throw "El hotfix copia vistas y bin del e-market (kind mvc); '$nombre' es kind '$($def.kind)': se republica entero."
    }

    $origen = ([string]$def.origin).TrimEnd('\', '/')
    $destino = ([string]$def.destination).TrimEnd('\', '/')
    if (-not (Test-Path $origen)) { throw "El origen del entorno '$nombre' no existe: $origen" }
    if (-not (Test-Path $destino)) { throw "El site del entorno '$nombre' no existe: $destino" }

    $raiz = (Invoke-GitCommand -Repo $origen -Arguments @('rev-parse', '--show-toplevel')).text
    if (-not $raiz) { throw "El origen '$origen' no es una copia de trabajo git: sin git no hay delta que calcular." }

    # El prefijo es la ruta del proyecto web dentro del repo ('CentralCompres'): las
    # rutas del diff son relativas a la raiz y las del site, al proyecto. Lo da git
    # con --show-prefix en vez de restar dos rutas como texto: esa resta fallaba en
    # cuanto las dos formas no coincidian caracter a caracter (nombres 8.3 tipo
    # JOAQUI~1, un symlink por medio, mayusculas distintas en la unidad).
    $prefijo = (Invoke-GitCommand -Repo $origen -Arguments @('rev-parse', '--show-prefix')).text.Trim().Trim('/')

    [pscustomobject]@{
        environment   = $nombre
        origin        = $origen
        destination   = $destino
        siteUrl       = [string]$def.siteUrl
        repo          = ($raiz -replace '/', '\')
        projectPrefix = $prefijo
    }
}

function Test-HotfixWritable {
    # El hotfix no eleva: escribe en el site con la cuenta actual. Se comprueba
    # ANTES de tocar nada, porque quedarse a medias por un permiso es justo lo que
    # no puede pasar en un site vivo.
    param([Parameter(Mandatory)][string]$Destination)
    $sonda = Join-Path $Destination ('.hotfix-probe-' + [Guid]::NewGuid().ToString('N') + '.tmp')
    try {
        Set-Content -Path $sonda -Value 'x' -ErrorAction Stop
        Remove-Item $sonda -Force -ErrorAction SilentlyContinue
        return $true
    }
    catch { return $false }
}

function Restore-HotfixFiles {
    <#
    .SYNOPSIS
        Repone en el site los ficheros de un hotfix a partir de su copia de seguridad.
    .DESCRIPTION
        Lo que existia se restaura desde el backup; lo que el hotfix ANADIO se borra.
        Sirve tanto para el rollback automatico de una aplicacion a medias como para
        Undo-Hotfix.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][string]$BackupDir,
        [AllowEmptyCollection()][object[]]$Files = @()
    )
    $repuestos = 0
    foreach ($f in $Files) {
        $rel = ([string]$f.rel) -replace '/', '\'
        $destino = Join-Path $Destination $rel
        if ($f.existed) {
            $copia = Join-Path $BackupDir $rel
            if (Test-Path $copia) { Copy-Item $copia $destino -Force; $repuestos++ }
        }
        elseif (Test-Path $destino) { Remove-Item $destino -Force; $repuestos++ }
    }
    $repuestos
}

function Update-DeployInfoHotfix {
    <#
    .SYNOPSIS
        Resella deploy-info.json declarando que el site lleva un parche encima.
    .DESCRIPTION
        `branch`/`commit` siguen diciendo que dejo el ultimo Publish (no se miente
        sobre el swap); se anade `hotfix[]` con lo aplicado y `dirty = true`, que es
        la senal de que el site YA NO es reproducible desde su rama. El siguiente
        Publish barre todo esto porque activa una carpeta nueva.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Destination,
        [object]$Entry,
        [switch]$RemoveLast
    )
    $file = Join-Path $Destination 'deploy-info.json'
    $info = Get-SiteDeployInfo -Destination $Destination
    if (-not $info) { throw "No se pudo releer el sello de '$Destination' para resellarlo." }

    $previas = @()
    if ($info.PSObject.Properties['hotfix'] -and $info.hotfix) { $previas = @($info.hotfix) }

    if ($RemoveLast) {
        # Ojo: $x[0..($x.Count - 2)] con un solo elemento es $x[0..-1], que en
        # PowerShell devuelve la lista ENTERA en vez de vaciarla.
        if (@($previas).Count -le 1) { $previas = @() }
        else { $previas = @($previas[0..(@($previas).Count - 2)]) }
    }
    else { $previas = @($previas) + @($Entry) }

    $info | Add-Member -NotePropertyName 'hotfix' -NotePropertyValue @($previas) -Force
    $info | Add-Member -NotePropertyName 'dirty' -NotePropertyValue ([bool]@($previas).Count) -Force
    $info | ConvertTo-Json -Depth 8 | Set-Content -Path $file -Encoding UTF8
    $info
}

function Invoke-SiteWarmup {
    <#
    .SYNOPSIS
        Golpea el site para pagar el arranque del AppDomain aqui y no en la cara del que entre.

    .DESCRIPTION
        Tras tocar bin\ o Global.asax, ASP.NET recicla el AppDomain y la primera
        peticion paga JIT y compilacion de vistas. Se dispara desde aqui y se mide,
        de modo que el hotfix solo dice "listo" cuando el site vuelve a responder.

        Cualquier respuesta HTTP vale: un 302 al login o un 500 significan que el
        AppDomain ya esta arriba. Solo la falta de respuesta es un problema.

        Dos cosas medidas contra esp.emkt.test (19/09/2026) que explican el resto:
        el certificado no se valida, porque los entornos de test llevan el suyo; y
        si el HTTPS falla a nivel de CONEXION se reintenta por http, porque ese
        site renegocia la conexion TLS (SSL settings de IIS con certificado de
        cliente) y HttpWebRequest se cae con "The underlying connection was
        closed" mientras curl pasa sin problema. Para calentar el AppDomain da
        igual el esquema, y un falso "sin respuesta" hace pensar que el hotfix ha
        roto el site cuando no lo ha tocado.
    #>
    [CmdletBinding()]
    param([string]$Url, [int]$TimeoutSec = 180)

    if (-not $Url) { return $null }

    $intentos = @($Url)
    if ($Url.ToLowerInvariant().StartsWith('https://')) { $intentos += ('http://' + $Url.Substring(8)) }

    $callbackPrevio = [Net.ServicePointManager]::ServerCertificateValidationCallback
    $protocoloPrevio = [Net.ServicePointManager]::SecurityProtocol
    $reloj = [Diagnostics.Stopwatch]::StartNew()
    $estado = 'sin respuesta'
    $via = $null
    $detalle = $null

    try {
        [Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
        try {
            $protocolos = $protocoloPrevio -bor [Net.SecurityProtocolType]::Tls12
            if ([enum]::GetNames([Net.SecurityProtocolType]) -contains 'Tls13') {
                $protocolos = $protocolos -bor [Net.SecurityProtocolType]::Tls13
            }
            [Net.ServicePointManager]::SecurityProtocol = $protocolos
        }
        catch { }

        foreach ($u in $intentos) {
            try {
                Invoke-WebRequest -Uri $u -UseBasicParsing -TimeoutSec $TimeoutSec -MaximumRedirection 5 -ErrorAction Stop | Out-Null
                $estado = 'ok'; $via = $u; break
            }
            catch {
                # Con Response hay servidor al otro lado: el AppDomain esta arriba.
                if ($_.Exception.Response) { $estado = 'ok'; $via = $u; break }
                $detalle = $_.Exception.Message
            }
        }
    }
    finally {
        [Net.ServicePointManager]::ServerCertificateValidationCallback = $callbackPrevio
        [Net.ServicePointManager]::SecurityProtocol = $protocoloPrevio
        $reloj.Stop()
    }

    [pscustomobject]@{
        url    = $(if ($via) { $via } else { $Url })
        status = $estado
        ms     = [int]$reloj.ElapsedMilliseconds
        detail = $detalle
    }
}
function Test-SameFileContent {
    <#
    .SYNOPSIS
        Dice si dos ficheros tienen exactamente el mismo contenido.

    .DESCRIPTION
        Sin Get-FileHash a proposito: el modulo corre bajo el PowerShell que toque
        (5.1 en las tareas programadas, 7 en consola) y una sesion de 5.1 lanzada
        desde un pwsh 7 hereda su PSModulePath, carga los modulos de PS7 y se queda
        SIN ese cmdlet. Compara primero los tamanos, que descarta casi todo sin leer
        un solo byte.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$A, [Parameter(Mandatory)][string]$B)

    if (-not (Test-Path $A) -or -not (Test-Path $B)) { return $false }
    $fa = Get-Item -LiteralPath $A
    $fb = Get-Item -LiteralPath $B
    if ($fa.Length -ne $fb.Length) { return $false }

    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $s = [IO.File]::OpenRead($fa.FullName)
        try { $ha = $sha.ComputeHash($s) } finally { $s.Dispose() }
        $s = [IO.File]::OpenRead($fb.FullName)
        try { $hb = $sha.ComputeHash($s) } finally { $s.Dispose() }
    }
    finally { $sha.Dispose() }
    [Convert]::ToBase64String($ha) -eq [Convert]::ToBase64String($hb)
}

function Invoke-HotfixBuild {
    <#
    .SYNOPSIS
        Compila el proyecto en su propio bin, sin publicar.

    .DESCRIPTION
        Publish llama a MSBuild con DeployOnBuild y PublishUrl para levantar un
        arbol completo en una carpeta virgen: correcto para una entrega, caro para
        una vuelta de iteracion. Aqui se pide solo /t:Build, que es incremental y
        deja los ensamblados en el bin del propio proyecto; del bin sale despues el
        delta que se copia al site.

        El restore solo se hace si el delta toca packages.config: sin eso, cada
        hotfix pagaria el restore entero para nada.

    .OUTPUTS
        PSCustomObject con el proyecto compilado y los milisegundos que costo.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectPath,
        [string]$Configuration = 'Release',
        [switch]$Restore
    )

    $ErrorActionPreference = 'Stop'
    if (Test-Path $ProjectPath -PathType Container) {
        $csproj = Get-ChildItem -Path $ProjectPath -Filter *.csproj -File | Select-Object -First 1
        if (-not $csproj) { throw "No hay ningun .csproj en '$ProjectPath'." }
        $proyecto = $csproj.FullName
    }
    else { $proyecto = $ProjectPath }

    if ($Restore) { Restore-NuGetPackages -ProjectFile $proyecto }

    $msbuild = Get-MSBuild
    $reloj = [Diagnostics.Stopwatch]::StartNew()
    Write-Host "Compilando $proyecto ($Configuration, incremental)..." -ForegroundColor Yellow
    & $msbuild $proyecto /p:Configuration=$Configuration /t:Build /v:minimal /nologo /m
    $reloj.Stop()
    if ($LASTEXITCODE -ne 0) { throw "MSBuild fallo con codigo $LASTEXITCODE. El site NO se ha tocado." }
    Write-Host ("Compilado en {0:N1} s" -f $reloj.Elapsed.TotalSeconds) -ForegroundColor Green

    [pscustomobject]@{ project = $proyecto; elapsedMs = [int]$reloj.ElapsedMilliseconds }
}

function Get-HotfixBinDelta {
    <#
    .SYNOPSIS
        Ensamblados del bin del proyecto que difieren de los del site.

    .DESCRIPTION
        Se comparan por contenido y solo se traen los distintos o los que faltan:
        copiar un DLL identico dispararia un reciclado del AppDomain para nada. No
        se borra nunca nada del bin del site: lo que sobra ahi no rompe, y un
        borrado a ciegas si.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectPath,
        [Parameter(Mandatory)][string]$Destination
    )

    $binOrigen = Join-Path $ProjectPath 'bin'
    if (-not (Test-Path $binOrigen)) { return @() }
    $binSite = Join-Path $Destination 'bin'
    $raiz = (Get-Item $binOrigen).FullName.TrimEnd('\')

    $delta = New-Object Collections.ArrayList
    foreach ($f in @(Get-ChildItem -Path $binOrigen -Recurse -File -Include *.dll, *.pdb -ErrorAction SilentlyContinue)) {
        $relativo = $f.FullName.Substring($raiz.Length + 1)
        $destino = Join-Path $binSite $relativo
        if (Test-SameFileContent -A $f.FullName -B $destino) { continue }
        [void]$delta.Add([pscustomobject]@{
            rel    = 'bin/' + ($relativo -replace '\\', '/')
            source = $f.FullName
            target = $destino
        })
    }
    @($delta)
}

function Invoke-Hotfix {
    <#
    .SYNOPSIS
        Aplica en caliente, sobre un site ya publicado, solo lo que ha cambiado en el origen.

    .DESCRIPTION
        Alternativa a Publish para ITERAR en un entorno de test: ni MSBuild completo,
        ni carpeta de publicacion nueva, ni parada del app pool, ni swap. Calcula el
        delta contra el commit que el site declara en deploy-info.json y copia
        encima lo que el site sirve tal cual.

        Por defecto es DRY-RUN, como Invoke-DeployOrder: ensena el plan y no toca
        nada. Con -Execute aplica.

        Que cuesta:
          - estaticos y vistas: la siguiente peticion ya los sirve.
          - bin\ y Global.asax: ASP.NET RECICLA el AppDomain. No se para el pool ni
            se reinicia IIS, pero el sessionState InProc de central-de-compres se
            pierde y la primera peticion paga el JIT (por eso el warm-up).

        Garantias:
          - copia de seguridad de todo lo sustituido en <site>_hotfixes\<sello>\,
            con manifiesto; si algo falla a mitad, se repone lo ya aplicado.
          - el sello queda marcado `dirty` con la lista de ficheros: nadie debe leer
            deploy-info.json y creer que el site sirve el commit limpio.
          - no toca el arbol de trabajo del origen (ni checkout ni fetch), asi que
            es seguro contra el worktree base.
          - lo que no sabe clasificar BLOQUEA, en vez de dar por aplicado un parche
            incompleto.

    .EXAMPLE
        Invoke-Hotfix -Environment dev-joaquim-local
        Invoke-Hotfix -Environment dev-joaquim-local -Execute

    .OUTPUTS
        PSCustomObject con el plan y, si se ejecuta, lo aplicado, el backup y el warm-up.
    #>
    [CmdletBinding()]
    param(
        [string]$Environment,
        [string]$EnvironmentFile,
        [switch]$Execute,
        # Permite el nivel que exige MSBuild: compila el proyecto y lleva al site
        # los ensamblados que hayan cambiado. Recicla el AppDomain, por eso es opt-in.
        [switch]$IncludeBuild,
        [string]$Configuration = 'Release',
        # Aplica tambien los borrados: quita del site los ficheros que ya no estan
        # en el origen. Es destructivo, por eso no va por defecto (un js o un css
        # de mas no rompe nada; borrar de menos, tampoco).
        [switch]$IncludeRemovals,
        # Compara solo hasta HEAD en vez de contra el arbol de trabajo.
        [switch]$Committed,
        # Salta las comprobaciones de rama y de ancestria.
        [switch]$Force,
        [switch]$SkipWarmup,
        [string]$RequestedBy
    )

    $ErrorActionPreference = 'Stop'
    $reloj = [Diagnostics.Stopwatch]::StartNew()

    $target = Get-HotfixTarget -Environment $Environment -EnvironmentFile $EnvironmentFile
    $sello = Get-SiteDeployInfo -Destination $target.destination
    if (-not $sello -or -not $sello.commitFull) {
        throw ("El site '$($target.destination)' no tiene sello deploy-info.json con commit. " +
               "Un hotfix necesita saber contra que commit calcular el delta: publica una vez con Publish.")
    }

    # La base es siempre el ultimo commit PUBLICADO, no el del hotfix anterior: asi
    # dos hotfixes seguidos no se pisan (el segundo reaplica lo del primero, que ya
    # sera identico y se descartara por hash).
    $base = [string]$sello.commitFull
    $delta = Get-HotfixDelta -Repo $target.repo -BaseCommit $base -Committed:$Committed

    if (-not $Force) {
        if ($sello.branch -and $delta.branch -and $sello.branch -ne $delta.branch) {
            throw ("El site sirve '$($sello.branch)' y el origen esta en '$($delta.branch)'. " +
                   "Un hotfix no cambia de rama: publica, o repite con -Force si sabes lo que haces.")
        }
        if (-not $delta.baseIsAncestor) {
            throw ("El commit publicado ($($sello.commit)) no es ancestro de HEAD: el origen ha divergido " +
                   "(rebase, o rama reescrita). Publica en vez de parchear.")
        }
    }

    $plan = Resolve-HotfixPlan -Path $delta.changed -Removed $delta.removed -ProjectPrefix $target.projectPrefix

    # Lo identico se descarta antes de decidir nada: copiar un fichero igual no es
    # inofensivo, porque tocar bin\ dispara un reciclado del AppDomain para nada.
    $aCopiar = New-Object Collections.ArrayList
    $sinCambios = New-Object Collections.ArrayList
    foreach ($rel in $plan.copy) {
        $relWin = $rel -replace '/', '\'
        $origen = Join-Path $target.origin $relWin
        $destino = Join-Path $target.destination $relWin
        if (-not (Test-Path $origen)) { continue }
        if (Test-SameFileContent -A $origen -B $destino) {
            [void]$sinCambios.Add($rel)
            continue
        }
        [void]$aCopiar.Add([pscustomobject]@{ rel = $rel; source = $origen; target = $destino })
    }

    $vistas = @($aCopiar | Where-Object { $_.rel.ToLowerInvariant().EndsWith('.cshtml') }).Count
    # El reciclado se decide sobre lo que se va a aplicar DE VERDAD, no sobre el
    # plan: un Global.asax identico se descarta por hash y entonces no recicla nada.
    $reciclaPorCopia = @($aCopiar | Where-Object {
        $b = $_.rel.ToLowerInvariant(); $b -eq 'global.asax' -or $b.StartsWith('bin/')
    }).Count -gt 0
    $recicla = $plan.needsBuild -or $reciclaPorCopia

    $bloqueos = @()
    if ($plan.unknown.Count) {
        $bloqueos += ("no se sabe como llegan al site: " + (@($plan.unknown) -join ', '))
    }
    if ($plan.needsBuild -and -not $IncludeBuild) {
        $bloqueos += ("$($plan.build.Count) fichero(s) solo llegan compilados (" +
                      ((@($plan.build) | Select-Object -First 3) -join ', ') +
                      "): repite con -IncludeBuild, o publica")
    }

    Write-Host "== Plan de hotfix: $($target.environment) ==" -ForegroundColor Cyan
    Write-Host ("  site        " + $target.destination) -ForegroundColor Gray
    Write-Host ("  sirve       " + $sello.branch + "@" + $sello.commit + "  (publicado " + $sello.publishDate + ")") -ForegroundColor Gray
    $etiquetaOrigen = "$($delta.branch)@$($delta.headShort)"
    if ($delta.dirty -and -not $Committed) { $etiquetaOrigen += ' + cambios sin commitear' }
    Write-Host ("  origen      " + $etiquetaOrigen) -ForegroundColor Gray
    Write-Host ("  copiar      {0} fichero(s){1}" -f $aCopiar.Count, $(if ($vistas) { " ($vistas vista(s))" } else { '' })) -ForegroundColor Gray
    if ($plan.needsBuild -and $IncludeBuild) {
        Write-Host ("  compilar    {0} fichero(s) -> el delta de bin sale de la compilacion" -f $plan.build.Count) -ForegroundColor Gray
    }
    if ($sinCambios.Count) { Write-Host ("  sin cambios {0} (identicos en el site)" -f $sinCambios.Count) -ForegroundColor DarkGray }
    if ($plan.removed.Count) {
        $queHace = if ($IncludeRemovals) { 'se quitan del site' } else { 'NO se tocan (usa -IncludeRemovals)' }
        Write-Host ("  borrados    {0} -> {1}" -f $plan.removed.Count, $queHace) -ForegroundColor DarkYellow
    }
    if ($plan.config.Count) { Write-Host ("  excluidos   {0} de configuracion del entorno" -f $plan.config.Count) -ForegroundColor DarkGray }
    if ($plan.ignored.Count) {
        Write-Host ("  no viajan   " + ((@($plan.ignored) | Select-Object -First 4) -join ', ')) -ForegroundColor DarkGray
    }
    Write-Host ("  AppDomain   " + $(if ($recicla) { 'SE RECICLA (sesiones InProc perdidas + warm-up)' } else { 'intacto' })) `
        -ForegroundColor $(if ($recicla) { 'Yellow' } else { 'Green' })

    $vistasPrevias = 0
    if ($sello.PSObject.Properties['hotfix'] -and $sello.hotfix) {
        foreach ($h in @($sello.hotfix)) { $vistasPrevias += [int]$h.views }
    }
    if (($vistasPrevias + $vistas) -ge 12) {
        Write-Warning ("Van $($vistasPrevias + $vistas) vistas recompiladas desde el ultimo Publish. " +
                       "ASP.NET recicla el AppDomain al llegar a numRecompilesBeforeAppRestart (15 por defecto).")
    }

    $resultado = [pscustomobject]@{
        environment = $target.environment
        destination = $target.destination
        base        = $sello.commit
        head        = $delta.headShort
        branch      = $delta.branch
        plan        = $plan
        build       = $null
        toCopy      = @($aCopiar | ForEach-Object { $_.rel })
        unchanged   = @($sinCambios)
        recycles    = $recicla
        blocked     = @($bloqueos)
        applied     = @()
        removed     = @()
        backup      = $null
        warmup      = $null
        status      = 'plan'
        elapsedMs   = 0
    }

    if ($bloqueos.Count) {
        foreach ($b in $bloqueos) { Write-Host ("  BLOQUEA     " + $b) -ForegroundColor Red }
        $resultado.status = 'blocked'
        if ($Execute) { throw ("El hotfix no puede aplicarse entero: " + ($bloqueos -join ' | ')) }
        return $resultado
    }

    if (-not $Execute) {
        Write-Host "DRY-RUN: no se ha tocado el site. Repite con -Execute para aplicarlo." -ForegroundColor Yellow
        return $resultado
    }

    $vaACompilar = $IncludeBuild -and $plan.needsBuild
    if (-not $aCopiar.Count -and -not $vaACompilar -and -not ($IncludeRemovals -and $plan.removed.Count)) {
        Write-Host "Nada que aplicar: el site ya esta al dia." -ForegroundColor Green
        $resultado.status = 'nochange'
        $reloj.Stop(); $resultado.elapsedMs = [int]$reloj.ElapsedMilliseconds
        return $resultado
    }

    if (-not (Test-HotfixWritable -Destination $target.destination)) {
        throw ("Sin permiso de escritura en '$($target.destination)'. El hotfix no eleva a proposito: " +
               "abre la consola con una cuenta que pueda escribir en el site.")
    }

    # La compilacion va ANTES de tocar el site: si MSBuild falla, el site se queda
    # exactamente como estaba y no hay nada que deshacer.
    if ($vaACompilar) {
        $resultado.build = Invoke-HotfixBuild -ProjectPath $target.origin -Configuration $Configuration `
            -Restore:(@($plan.build) -contains 'packages.config')
        foreach ($ensamblado in (Get-HotfixBinDelta -ProjectPath $target.origin -Destination $target.destination)) {
            [void]$aCopiar.Add($ensamblado)
        }
        $recicla = $true
        $resultado.recycles = $true
        Write-Host ("Ensamblados que cambian: {0}" -f @($aCopiar | Where-Object { $_.rel.StartsWith('bin/') }).Count) -ForegroundColor Gray
    }

    if (-not $aCopiar.Count -and -not ($IncludeRemovals -and $plan.removed.Count)) {
        Write-Host "Compilado, pero ningun fichero del site cambia: ya estaba al dia." -ForegroundColor Green
        $resultado.status = 'nochange'
        $reloj.Stop(); $resultado.elapsedMs = [int]$reloj.ElapsedMilliseconds
        return $resultado
    }

    $siteName = Split-Path $target.destination -Leaf
    $parent = Split-Path $target.destination -Parent
    $marca = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backupDir = Join-Path (Join-Path $parent "${siteName}_hotfixes") $marca
    New-Item -ItemType Directory -Force -Path $backupDir | Out-Null

    $aplicados = New-Object Collections.ArrayList
    $quitados = New-Object Collections.ArrayList
    try {
        foreach ($f in $aCopiar) {
            $carpeta = Split-Path $f.target -Parent
            if (-not (Test-Path $carpeta)) { New-Item -ItemType Directory -Force -Path $carpeta | Out-Null }
            $existia = Test-Path $f.target
            if ($existia) {
                $copia = Join-Path $backupDir ($f.rel -replace '/', '\')
                New-Item -ItemType Directory -Force -Path (Split-Path $copia -Parent) | Out-Null
                Copy-Item $f.target $copia -Force
            }
            Copy-Item $f.source $f.target -Force
            [void]$aplicados.Add([pscustomobject]@{ rel = $f.rel; existed = $existia })
        }

        if ($IncludeRemovals) {
            foreach ($rel in $plan.removed) {
                $destino = Join-Path $target.destination ($rel -replace '/', '\')
                if (-not (Test-Path $destino)) { continue }
                $copia = Join-Path $backupDir ($rel -replace '/', '\')
                New-Item -ItemType Directory -Force -Path (Split-Path $copia -Parent) | Out-Null
                Copy-Item $destino $copia -Force
                Remove-Item $destino -Force
                [void]$aplicados.Add([pscustomobject]@{ rel = $rel; existed = $true })
                [void]$quitados.Add($rel)
            }
        }
    }
    catch {
        Write-Host "Fallo aplicando el hotfix; reponiendo lo ya copiado..." -ForegroundColor Red
        $repuestos = Restore-HotfixFiles -Destination $target.destination -BackupDir $backupDir -Files @($aplicados)
        Write-Host "Repuestos $repuestos fichero(s). El site queda como estaba." -ForegroundColor Yellow
        throw
    }

    $quien = if ($RequestedBy) { $RequestedBy } else { Get-RequesterIdentity }
    $entrada = [pscustomobject]@{
        at        = (Get-Date).ToString('o')
        by        = $quien
        base      = $sello.commit
        commit    = $delta.headShort
        branch    = $delta.branch
        dirty     = [bool]$delta.dirty
        views     = $vistas
        recycled  = [bool]$recicla
        backup    = $backupDir
        files     = @($aplicados | ForEach-Object { $_.rel })
        removed   = @($quitados)
    }
    [pscustomobject]@{
        at = $entrada.at; by = $quien; environment = $target.environment
        base = $sello.commitFull; head = $delta.head; branch = $delta.branch
        files = @($aplicados); removed = @($quitados)
    } | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $backupDir 'hotfix-manifest.json') -Encoding UTF8

    Update-DeployInfoHotfix -Destination $target.destination -Entry $entrada | Out-Null

    Write-Host ("Aplicados {0} fichero(s). Copia de seguridad en {1}" -f $aplicados.Count, $backupDir) -ForegroundColor Green

    if (-not $SkipWarmup) {
        $warm = Invoke-SiteWarmup -Url $target.siteUrl
        if ($warm) {
            $color = if ($warm.status -eq 'ok') { 'Green' } else { 'Red' }
            Write-Host ("Warm-up {0}: {1} ({2} ms)" -f $warm.url, $warm.status, $warm.ms) -ForegroundColor $color
            $resultado.warmup = $warm
        }
    }

    $reloj.Stop()
    $resultado.applied = @($aplicados | ForEach-Object { $_.rel })
    $resultado.removed = @($quitados)
    $resultado.backup = $backupDir
    $resultado.status = 'ok'
    $resultado.elapsedMs = [int]$reloj.ElapsedMilliseconds
    Write-Host ("Hotfix completado en {0:N1} s" -f ($reloj.Elapsed.TotalSeconds)) -ForegroundColor Cyan
    $resultado
}

function Undo-Hotfix {
    <#
    .SYNOPSIS
        Deshace el ultimo hotfix de un entorno reponiendo su copia de seguridad.

    .DESCRIPTION
        Repone lo que el hotfix sustituyo y borra lo que anadio, segun el manifiesto
        del backup, y quita esa entrada del sello (si no quedan, el site deja de
        estar `dirty`). Deshacer no reconstruye nada: para volver de verdad a la
        rama publicada, publica.

    .EXAMPLE
        Undo-Hotfix -Environment dev-joaquim-local -Execute
    #>
    [CmdletBinding()]
    param(
        [string]$Environment,
        [string]$EnvironmentFile,
        # Backup concreto a reponer; por defecto, el mas reciente.
        [string]$BackupDir,
        [switch]$Execute,
        [switch]$SkipWarmup
    )

    $ErrorActionPreference = 'Stop'
    $target = Get-HotfixTarget -Environment $Environment -EnvironmentFile $EnvironmentFile

    if (-not $BackupDir) {
        $siteName = Split-Path $target.destination -Leaf
        $raizBackups = Join-Path (Split-Path $target.destination -Parent) "${siteName}_hotfixes"
        if (-not (Test-Path $raizBackups)) { throw "No hay hotfixes que deshacer en '$raizBackups'." }
        $ultimo = Get-ChildItem $raizBackups -Directory | Sort-Object Name -Descending | Select-Object -First 1
        if (-not $ultimo) { throw "No hay hotfixes que deshacer en '$raizBackups'." }
        $BackupDir = $ultimo.FullName
    }

    $manifiesto = Join-Path $BackupDir 'hotfix-manifest.json'
    if (-not (Test-Path $manifiesto)) { throw "El backup '$BackupDir' no tiene hotfix-manifest.json." }
    $man = (Get-Content $manifiesto -Raw -Encoding UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json

    Write-Host "== Deshacer hotfix: $($target.environment) ==" -ForegroundColor Cyan
    Write-Host ("  backup      " + $BackupDir) -ForegroundColor Gray
    Write-Host ("  aplicado    " + $man.at + " por " + $man.by) -ForegroundColor Gray
    Write-Host ("  ficheros    " + @($man.files).Count) -ForegroundColor Gray

    if (-not $Execute) {
        Write-Host "DRY-RUN: no se ha tocado el site. Repite con -Execute." -ForegroundColor Yellow
        return [pscustomobject]@{ status = 'plan'; backup = $BackupDir; files = @($man.files | ForEach-Object { $_.rel }) }
    }

    $repuestos = Restore-HotfixFiles -Destination $target.destination -BackupDir $BackupDir -Files @($man.files)
    Update-DeployInfoHotfix -Destination $target.destination -RemoveLast | Out-Null
    Write-Host ("Repuestos $repuestos fichero(s).") -ForegroundColor Green

    $warm = $null
    if (-not $SkipWarmup) { $warm = Invoke-SiteWarmup -Url $target.siteUrl }

    [pscustomobject]@{
        status = 'ok'; environment = $target.environment; backup = $BackupDir
        restored = $repuestos; warmup = $warm
    }
}

Set-Alias -Name Publish-Update -Value Update-PublishToIIS

Export-ModuleMember -Function Publish, Grant-RuntimeFolderWrite, Invoke-HotfixBuild, Get-HotfixBinDelta, Test-SameFileContent, Invoke-Hotfix, Undo-Hotfix, Get-HotfixTarget, Invoke-SiteWarmup, Update-DeployInfoHotfix, Restore-HotfixFiles, Test-HotfixWritable, Get-SiteDeployInfo, Resolve-HotfixPlan, Get-HotfixDelta, Get-MSBuild, Get-NuGetExe, Restore-NuGetPackages, Get-PublishConfig, Update-PublishToIIS, Protect-ProductionWebConfig, New-DeployInfo, Invoke-DeployOrder, Read-PublishOrder, Write-PublishOrder, Read-AdHocEnvironment, Wait-PublishResult, Request-Publish, Get-PublishToIISRepo, Register-PublishTask, New-DeployEndpointToken, Get-DeployEndpointToken, Invoke-DeployEndpointRequest, Start-DeployEndpoint, Request-RemotePublish, Add-DeployQueueItem, Get-DeployQueue, Get-DeployResult, Invoke-DeployQueueDrain, Register-DeployEndpoint, Test-DeployEndpoint, Register-DeployProxySite, Set-DeployToken, Get-DeployToken, Get-DeployServerUrl, Register-Dashboard, Initialize-IisSite, Set-ConnectionStringCatalog, Write-UpdateOrder, Request-ModuleUpdate, Get-PublishToIISVersionInfo, Get-RemoteDeployVersion, Get-RemoteSiteConfig, Get-RemoteSiteFiles, Get-RemoteSiteFile, Test-RemoteSiteManifest, New-DeployManifest, Get-SiteFileManifest, Request-RemoteUpdate, Write-RecycleOrder, Invoke-RecycleOrder, Request-Recycle, Request-RemoteRecycle, Resolve-DbRefreshPlan, Invoke-DbRefreshOrder, Write-DbRefreshOrder, Request-DbRefresh, Request-RemoteDbRefresh, Get-Lane, Get-DbRefreshLock, New-DbRefreshSnapshot, Start-DbRefreshDryRun, Get-DbRefreshDryRunLogPath, Get-XdtAssemblyPath, Get-WebConfigPatch, Invoke-EnvironmentWebConfigPatch, Invoke-WebConfigPatch, Set-PublishSecret, Get-PublishSecretNames, Set-RemotePublishSecret, Get-RemotePublishSecretNames, Stop-DeployQueueItem, Clear-DeployQueue, Stop-RemotePublish, Clear-RemoteQueue -Alias Publish-Update
