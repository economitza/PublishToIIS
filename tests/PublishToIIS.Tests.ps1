Import-Module -Name (Join-Path $PSScriptRoot '..\PublishToIIS.psd1') -Force

Describe 'Encoding de los scripts' {
    # Windows PowerShell 5.1 lee un .ps1 UTF-8 SIN BOM como ANSI: los acentos
    # salen como mojibake (la a con tilde se convierte en dos caracteres raros)
    # en pantalla y en cualquier texto que el script componga. Como el registro
    # de la tarea y el Install los ejecuta
    # powershell.exe (5.1), todo fichero con acentos tiene que llevar BOM.
    It 'todo .ps1/.psm1/.psd1 con caracteres no ASCII lleva BOM UTF-8' {
        $root = Split-Path $PSScriptRoot -Parent
        $sinBom = Get-ChildItem -Path $root -Recurse -Include *.ps1, *.psm1, *.psd1 -File |
            Where-Object { $_.FullName -notmatch '\\\.git\\' } |
            Where-Object {
                $bytes = [IO.File]::ReadAllBytes($_.FullName)
                $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
                $noAscii = @($bytes | Where-Object { $_ -gt 127 }).Count -gt 0
                $noAscii -and -not $bom
            } |
            ForEach-Object { $_.FullName.Replace("$root\", '') }

        $sinBom -join ', ' | Should -BeNullOrEmpty
    }

    It 'ningún script arrastra mojibake ya escrito' {
        $root = Split-Path $PSScriptRoot -Parent
        # El patrón se compone por código: escrito literal, este fichero se
        # detectaría a sí mismo.
        $mojibake = "$([char]0xC3).|$([char]0xE2)$([char]0x82)|$([char]0xE2)$([char]0x80)"
        $malos = Get-ChildItem -Path $root -Recurse -Include *.ps1, *.psm1, *.psd1 -File |
            Where-Object { $_.FullName -notmatch '\\\.git\\' } |
            Where-Object { (Get-Content $_.FullName -Raw) -match $mojibake } |
            ForEach-Object { $_.FullName.Replace("$root\", '') }

        $malos -join ', ' | Should -BeNullOrEmpty
    }
}

Describe 'Restore-NuGetPackages' {
    It 'no hace nada si el proyecto no tiene packages.config' {
        $proj = Join-Path $TestDrive 'Sin\Sin.csproj'
        New-Item -ItemType Directory -Force -Path (Split-Path $proj) | Out-Null
        Set-Content -Path $proj -Value '<Project />'
        Mock -ModuleName PublishToIIS Get-NuGetExe { throw 'no debe buscar nuget' }
        { Restore-NuGetPackages -ProjectFile $proj } | Should -Not -Throw
    }

    It 'con packages.config y sin nuget.exe avisa y no lanza' {
        $proj = Join-Path $TestDrive 'Con\Con.csproj'
        New-Item -ItemType Directory -Force -Path (Split-Path $proj) | Out-Null
        Set-Content -Path $proj -Value '<Project />'
        Set-Content -Path (Join-Path (Split-Path $proj) 'packages.config') -Value '<packages />'
        Mock -ModuleName PublishToIIS Get-NuGetExe { $null }
        { Restore-NuGetPackages -ProjectFile $proj -WarningAction SilentlyContinue } | Should -Not -Throw
        Should -Invoke -ModuleName PublishToIIS Get-NuGetExe -Times 1 -Exactly
    }
}
Describe 'Get-PublishConfig' {
    It 'loads a defined environment config' {
        $cfg = Get-PublishConfig -Environment 'dev-joaquim-local'
        $cfg | Should -Not -BeNullOrEmpty
        $cfg.destination | Should -Match 'economitza_espana'
    }

    It 'falls back to the default environment when none is given' {
        $cfg = Get-PublishConfig
        $cfg | Should -Not -BeNullOrEmpty
        $cfg.destination | Should -Match 'economitza_espana'
    }

    It 'throws for missing environment' {
        { Get-PublishConfig -Environment 'missing_env' } | Should -Throw
    }
}

Describe 'New-DeployInfo' {
    BeforeEach {
        $script:tmp = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_di_" + [Guid]::NewGuid())
        $script:repoDir = Join-Path $script:tmp 'repo'
        $script:outDir = Join-Path $script:tmp 'releasing'
        New-Item -ItemType Directory -Path $script:repoDir | Out-Null
        New-Item -ItemType Directory -Path $script:outDir | Out-Null
        # Working copy git mínima con un commit en una rama conocida
        git -C $script:repoDir init --quiet --initial-branch=test-branch
        git -C $script:repoDir -c user.email=t@t -c user.name=t commit --allow-empty -m 'init' --quiet
    }

    AfterEach {
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'writes deploy-info.json with branch, commit and metadata from the working copy' {
        $info = New-DeployInfo -ProjectPath $script:repoDir -OutputDir $script:outDir -Environment 'devecoand2'
        $file = Join-Path $script:outDir 'deploy-info.json'
        Test-Path $file | Should -BeTrue
        $json = Get-Content $file -Raw | ConvertFrom-Json
        $json.branch | Should -Be 'test-branch'
        $json.commit | Should -Match '^[0-9a-f]{7,}$'
        $json.commitDate | Should -Not -BeNullOrEmpty
        $json.publishDate | Should -Not -BeNullOrEmpty
        $json.environment | Should -Be 'devecoand2'
        $json.publishedBy | Should -Be "$env:USERNAME@$env:COMPUTERNAME"
        # Sin -RequestedBy (publicación a mano) pide y ejecuta el mismo
        $json.requestedBy | Should -Be "$env:COMPUTERNAME\$env:USERNAME"
        $info.commit | Should -Be $json.commit
    }

    It 'anota en requestedBy quién pidió el deploy cuando viene de la orden' {
        $json = New-DeployInfo -ProjectPath $script:repoDir -OutputDir $script:outDir -Environment 'e' -RequestedBy 'PC-ANA\ana'
        $json.requestedBy | Should -Be 'PC-ANA\ana'
        (Get-Content (Join-Path $script:outDir 'deploy-info.json') -Raw | ConvertFrom-Json).requestedBy | Should -Be 'PC-ANA\ana'
        # publishedBy sigue siendo quien ejecuta: son dos hechos distintos
        $json.publishedBy | Should -Be "$env:USERNAME@$env:COMPUTERNAME"
    }

    It 'resolves git info from a subdirectory of the working copy (project inside repo)' {
        $sub = Join-Path $script:repoDir 'CentralCompres'
        New-Item -ItemType Directory -Path $sub | Out-Null
        $json = New-DeployInfo -ProjectPath $sub -OutputDir $script:outDir -Environment 'e'
        $json.branch | Should -Be 'test-branch'
    }

    It 'still writes the stamp (with null branch/commit) when the path is not a git repo' {
        $noRepo = Join-Path $script:tmp 'norepo'
        New-Item -ItemType Directory -Path $noRepo | Out-Null
        $json = New-DeployInfo -ProjectPath $noRepo -OutputDir $script:outDir -Environment 'e' -WarningAction SilentlyContinue
        $file = Join-Path $script:outDir 'deploy-info.json'
        Test-Path $file | Should -BeTrue
        $json.branch | Should -BeNullOrEmpty
        $json.commit | Should -BeNullOrEmpty
        $json.publishDate | Should -Not -BeNullOrEmpty
    }
}

Describe 'Invoke-DeployOrder (dry-run)' {
    It 'resuelve el plan sin efectos para un entorno válido' {
        $plan = Invoke-DeployOrder -Environment 'devecoand2' -Branch 'main_deploy-20260720a' -WarningAction SilentlyContinue
        $plan.mode | Should -Be 'DRY-RUN'
        $plan.environment | Should -Be 'devecoand2'
        $plan.branch | Should -Be 'main_deploy-20260720a'
        # repo = carpeta padre del origin (…\CentralCompres → raíz del repo)
        $plan.repo | Should -Not -Match 'CentralCompres$'
        $plan.destination | Should -Not -BeNullOrEmpty
    }

    It 'rechaza un entorno fuera de la lista blanca' {
        { Invoke-DeployOrder -Environment 'devecoand2' -AllowedEnvironments @('devecoesp1') } | Should -Throw '*no permitido*'
    }

    It 'excluye prod de la lista blanca por defecto' {
        { Invoke-DeployOrder -Environment 'prod' } | Should -Throw '*no permitido*'
    }

    It 'rechaza ramas con formato inválido (inyección)' {
        { Invoke-DeployOrder -Environment 'devecoand2' -Branch 'main; rm -rf /' } | Should -Throw '*formato inválido*'
    }
}

Describe 'Read-PublishOrder' {
    BeforeEach {
        $script:orderPath = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_order_" + [Guid]::NewGuid() + ".json")
    }

    AfterEach {
        Remove-Item $script:orderPath -Force -ErrorAction SilentlyContinue
    }

    It 'lee una orden completa' {
        '{"environment":"dev-joaquim-local","branch":"main_deploy-20260720a","execute":true,"overrideWebconfig":false,"requestedBy":"PC-ANA\\ana"}' |
            Set-Content $script:orderPath -Encoding UTF8
        $order = Read-PublishOrder -Path $script:orderPath
        $order.environment | Should -Be 'dev-joaquim-local'
        $order.branch | Should -Be 'main_deploy-20260720a'
        $order.execute | Should -BeTrue
        $order.overrideWebconfig | Should -BeFalse
        $order.requestedBy | Should -Be 'PC-ANA\ana'
    }

    It 'execute es false (dry-run) si la orden no lo indica' {
        '{"environment":"dev-joaquim-local","branch":"main"}' | Set-Content $script:orderPath -Encoding UTF8
        (Read-PublishOrder -Path $script:orderPath).execute | Should -BeFalse
    }

    It 'requestedBy queda vacío si la orden no lo trae (orden de una versión anterior)' {
        '{"environment":"dev-joaquim-local","branch":"main"}' | Set-Content $script:orderPath -Encoding UTF8
        (Read-PublishOrder -Path $script:orderPath).requestedBy | Should -BeNullOrEmpty
    }

    It 'rechaza órdenes sin environment o sin branch' {
        '{"branch":"main"}' | Set-Content $script:orderPath -Encoding UTF8
        { Read-PublishOrder -Path $script:orderPath } | Should -Throw "*environment*"
        '{"environment":"dev-joaquim-local"}' | Set-Content $script:orderPath -Encoding UTF8
        { Read-PublishOrder -Path $script:orderPath } | Should -Throw "*branch*"
    }

    It 'rechaza ramas con formato inválido (inyección)' {
        '{"environment":"dev-joaquim-local","branch":"main; rm -rf /"}' | Set-Content $script:orderPath -Encoding UTF8
        { Read-PublishOrder -Path $script:orderPath } | Should -Throw '*formato inválido*'
    }

    It 'falla con mensaje claro si no hay orden' {
        { Read-PublishOrder -Path $script:orderPath } | Should -Throw '*No hay orden*'
    }
}

Describe 'Write-PublishOrder' {
    BeforeEach {
        $script:dataDir = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_wo_" + [Guid]::NewGuid())
    }

    AfterEach {
        Remove-Item $script:dataDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'escribe la orden y la deja legible por Read-PublishOrder' {
        $written = Write-PublishOrder -Environment 'devecoand1' -Branch 'main_deploy-20260730' -Execute -DataDir $script:dataDir
        Test-Path $written.path | Should -BeTrue
        $order = Read-PublishOrder -Path $written.path
        $order.environment | Should -Be 'devecoand1'
        $order.branch | Should -Be 'main_deploy-20260730'
        $order.execute | Should -BeTrue
        $order.runId | Should -Be $written.runId
    }

    It 'conserva -RequestedBy en la orden; sin él anota EQUIPO\usuario del proceso' {
        $w = Write-PublishOrder -Environment 'devecoand1' -Branch 'main' -DataDir $script:dataDir -RequestedBy 'PC-ANA\ana'
        (Read-PublishOrder -Path $w.path).requestedBy | Should -Be 'PC-ANA\ana'
        $w = Write-PublishOrder -Environment 'devecoand1' -Branch 'main' -DataDir $script:dataDir
        (Read-PublishOrder -Path $w.path).requestedBy | Should -Be "$env:COMPUTERNAME\$env:USERNAME"
    }

    It 'da un runId distinto a cada orden' {
        $a = Write-PublishOrder -Environment 'devecoand1' -Branch 'main' -DataDir $script:dataDir
        $b = Write-PublishOrder -Environment 'devecoand1' -Branch 'main' -DataDir $script:dataDir
        $a.runId | Should -Not -BeNullOrEmpty
        $a.runId | Should -Not -Be $b.runId
    }

    It 'crea el directorio de datos si no existe' {
        Test-Path $script:dataDir | Should -BeFalse
        Write-PublishOrder -Environment 'devecoand1' -Branch 'main' -DataDir $script:dataDir | Out-Null
        Test-Path $script:dataDir | Should -BeTrue
    }

    It 'sin -Execute la orden es dry-run' {
        $written = Write-PublishOrder -Environment 'devecoand1' -Branch 'main' -DataDir $script:dataDir
        (Read-PublishOrder -Path $written.path).execute | Should -BeFalse
    }

    It 'rechaza ramas con formato inválido (inyección) antes de escribir nada' {
        { Write-PublishOrder -Environment 'devecoand1' -Branch 'main; rm -rf /' -DataDir $script:dataDir } |
            Should -Throw '*formato inválido*'
        Test-Path (Join-Path $script:dataDir 'publish-order.json') | Should -BeFalse
    }

    It 'rechaza entornos fuera de la lista blanca (prod)' {
        { Write-PublishOrder -Environment 'prod' -Branch 'main' -DataDir $script:dataDir } | Should -Throw '*no permitido*'
    }

    It 'descarta el resultado de una ejecución anterior' {
        $resultPath = Join-Path $script:dataDir 'publish-order.result.json'
        New-Item -ItemType Directory -Path $script:dataDir | Out-Null
        '{"status":"ok"}' | Set-Content $resultPath -Encoding UTF8
        Write-PublishOrder -Environment 'devecoand1' -Branch 'main' -DataDir $script:dataDir | Out-Null
        Test-Path $resultPath | Should -BeFalse
    }
}

Describe 'Entornos ad hoc (worktrees efimeros)' {
    BeforeEach {
        $script:dataDir = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_adhoc_" + [Guid]::NewGuid())
        $script:envFile = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_env_" + [Guid]::NewGuid() + ".json")
        @{
            name        = 'wt-prueba-esp'
            origin      = 'C:\claude-worktrees\repo\wt\CentralCompres\'
            destination = 'C:\inetpub\wwwroot\economitza_espana'
            appPool     = 'economitza_espana'
            siteUrl     = 'https://esp.emkt.test'
        } | ConvertTo-Json | Set-Content $script:envFile -Encoding UTF8
    }

    AfterEach {
        Remove-Item $script:dataDir -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item $script:envFile -Force -ErrorAction SilentlyContinue
    }

    It 'Read-AdHocEnvironment lee una definición válida' {
        $def = Read-AdHocEnvironment -Path $script:envFile
        $def.name | Should -Be 'wt-prueba-esp'
        $def.origin | Should -Be 'C:\claude-worktrees\repo\wt\CentralCompres\'
    }

    It 'Read-AdHocEnvironment exige name, origin y destination' {
        '{"name":"x","origin":"C:\\a"}' | Set-Content $script:envFile -Encoding UTF8
        { Read-AdHocEnvironment -Path $script:envFile } | Should -Throw "*destination*"
    }

    It 'Read-AdHocEnvironment rechaza nombres que colisionan con la config central' {
        '{"name":"devecoand1","origin":"C:\\a","destination":"C:\\b"}' | Set-Content $script:envFile -Encoding UTF8
        { Read-AdHocEnvironment -Path $script:envFile } | Should -Throw '*colisiona*'
    }

    It 'Read-AdHocEnvironment rechaza prod/staging' {
        '{"name":"prod","origin":"C:\\a","destination":"C:\\b"}' | Set-Content $script:envFile -Encoding UTF8
        { Read-AdHocEnvironment -Path $script:envFile } | Should -Throw '*no permitido*'
    }

    It 'la orden lleva environmentDef y sobrevive al roundtrip con Read-PublishOrder' {
        $w = Write-PublishOrder -EnvironmentFile $script:envFile -Branch 'main_rebranding' -Execute -DataDir $script:dataDir
        $order = Read-PublishOrder -Path $w.path
        $order.environment | Should -Be 'wt-prueba-esp'
        $order.environmentDef.origin | Should -Be 'C:\claude-worktrees\repo\wt\CentralCompres\'
        $order.environmentDef.destination | Should -Be 'C:\inetpub\wwwroot\economitza_espana'
    }

    It 'Write-PublishOrder rechaza -Environment que no coincide con el name del fichero' {
        { Write-PublishOrder -Environment 'otro' -EnvironmentFile $script:envFile -Branch 'main' -DataDir $script:dataDir } |
            Should -Throw '*no coincide*'
    }

    It 'Write-PublishOrder sin -Environment ni -EnvironmentFile falla con mensaje claro' {
        { Write-PublishOrder -Branch 'main' -DataDir $script:dataDir } | Should -Throw '*-EnvironmentFile*'
    }

    It 'Read-PublishOrder rechaza environmentDef incompleto o incoherente' {
        $orderPath = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_order_" + [Guid]::NewGuid() + ".json")
        try {
            '{"environment":"x","branch":"main","environmentDef":{"name":"x","origin":"C:\\a"}}' | Set-Content $orderPath -Encoding UTF8
            { Read-PublishOrder -Path $orderPath } | Should -Throw "*destination*"
            '{"environment":"x","branch":"main","environmentDef":{"name":"y","origin":"C:\\a","destination":"C:\\b"}}' | Set-Content $orderPath -Encoding UTF8
            { Read-PublishOrder -Path $orderPath } | Should -Throw '*incoherente*'
        } finally { Remove-Item $orderPath -Force -ErrorAction SilentlyContinue }
    }

    It 'Invoke-DeployOrder (dry-run) resuelve el plan desde la definición ad hoc' {
        $def = Read-AdHocEnvironment -Path $script:envFile
        $plan = Invoke-DeployOrder -Environment 'wt-prueba-esp' -Branch 'main_rebranding' -EnvironmentDef $def
        $plan.origin | Should -Be 'C:\claude-worktrees\repo\wt\CentralCompres\'
        $plan.destination | Should -Be 'C:\inetpub\wwwroot\economitza_espana'
        $plan.mode | Should -Be 'DRY-RUN'
    }

    It 'Invoke-DeployOrder rechaza una definición ad hoc que colisiona con la config central' {
        $def = [pscustomobject]@{ name = 'devecoand1'; origin = 'C:\a'; destination = 'C:\b' }
        { Invoke-DeployOrder -Environment 'devecoand1' -Branch 'main' -EnvironmentDef $def } | Should -Throw '*colisiona*'
    }
}

Describe 'Wait-PublishResult' {
    BeforeEach {
        $script:dataDir = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_wr_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:dataDir | Out-Null
    }

    AfterEach {
        Remove-Item $script:dataDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'devuelve el resultado en cuanto aparece el fichero' {
        '{"status":"ok","environment":"devecoand1","branch":"main","message":"hecho"}' |
            Set-Content (Join-Path $script:dataDir 'publish-order.result.json') -Encoding UTF8
        $r = Wait-PublishResult -DataDir $script:dataDir -TimeoutSeconds 5
        $r.status | Should -Be 'ok'
        $r.environment | Should -Be 'devecoand1'
    }

    It 'lanza timeout si no aparece resultado' {
        { Wait-PublishResult -DataDir $script:dataDir -TimeoutSeconds 1 -PollSeconds 1 } | Should -Throw '*Timeout*'
    }

    It 'con -RunId ignora el resultado de otra ejecución' {
        '{"status":"ok","message":"otra ejecución","runId":"aaaa"}' |
            Set-Content (Join-Path $script:dataDir 'publish-order.result.json') -Encoding UTF8
        { Wait-PublishResult -DataDir $script:dataDir -RunId 'bbbb' -TimeoutSeconds 1 -PollSeconds 1 } |
            Should -Throw '*Timeout*'
    }

    It 'con -RunId acepta el resultado propio' {
        '{"status":"ok","message":"la mía","runId":"bbbb"}' |
            Set-Content (Join-Path $script:dataDir 'publish-order.result.json') -Encoding UTF8
        (Wait-PublishResult -DataDir $script:dataDir -RunId 'bbbb' -TimeoutSeconds 5).message | Should -Be 'la mía'
    }

    It 'vuelca solo lo nuevo del log, no lo que ya estaba' {
        $log = Join-Path $script:dataDir 'publish-order.log'
        'RESTOS DE AYER' | Set-Content $log -Encoding UTF8

        $salida = InModuleScope PublishToIIS -Parameters @{ log = $log } {
            param($log)
            # tal como arranca Wait-PublishResult: posición y marca del log actual
            $pos = (Get-Item $log).Length
            $st = (Get-Item $log).CreationTimeUtc
            Add-Content $log 'LINEA DE ESTA EJECUCION' -Encoding UTF8
            (Write-PublishLogTail -Path $log -Position $pos -Stamp ([ref]$st) 6>&1) | Out-String
        }
        $salida | Should -Match 'LINEA DE ESTA EJECUCION'
        $salida | Should -Not -Match 'RESTOS DE AYER'
    }

    It 'si la tarea recrea el transcript, lo lee desde el principio' {
        $log = Join-Path $script:dataDir 'publish-order.log'
        'RESTOS DE AYER, un log largo que ocupa mucho mas que el nuevo' | Set-Content $log -Encoding UTF8

        $salida = InModuleScope PublishToIIS -Parameters @{ log = $log } {
            param($log)
            $pos = (Get-Item $log).Length
            $st = (Get-Item $log).CreationTimeUtc
            'NUEVO' | Set-Content $log -Encoding UTF8   # transcript recreado, mas corto
            (Write-PublishLogTail -Path $log -Position $pos -Stamp ([ref]$st) 6>&1) | Out-String
        }
        $salida | Should -Match 'NUEVO'
    }

    It 'con -Quiet no vuelca el log' {
        'no deberia verse' | Set-Content (Join-Path $script:dataDir 'publish-order.log') -Encoding UTF8
        '{"status":"ok","runId":"dddd"}' |
            Set-Content (Join-Path $script:dataDir 'publish-order.result.json') -Encoding UTF8

        $salida = Wait-PublishResult -DataDir $script:dataDir -RunId 'dddd' -TimeoutSeconds 5 -Quiet 6>&1
        ($salida | Out-String) | Should -Not -Match 'no deberia verse'
    }

    It 'con -Since ignora el resultado de una ejecución anterior' {
        # El proceso sin privilegios no siempre puede borrar el result.json que
        # escribió la tarea elevada: hay que descartarlo por fecha, no por borrado.
        ('{"status":"ok","message":"lo de ayer","finishedAt":"' + (Get-Date).AddHours(-2).ToString('o') + '"}') |
            Set-Content (Join-Path $script:dataDir 'publish-order.result.json') -Encoding UTF8
        { Wait-PublishResult -DataDir $script:dataDir -Since (Get-Date) -TimeoutSeconds 1 -PollSeconds 1 } |
            Should -Throw '*Timeout*'
    }

    It 'con -Since acepta el resultado de esta ejecución' {
        $since = (Get-Date).AddSeconds(-5)
        ('{"status":"ok","message":"recién hecho","finishedAt":"' + (Get-Date).ToString('o') + '"}') |
            Set-Content (Join-Path $script:dataDir 'publish-order.result.json') -Encoding UTF8
        (Wait-PublishResult -DataDir $script:dataDir -Since $since -TimeoutSeconds 5).message | Should -Be 'recién hecho'
    }
}

Describe 'Request-Publish (camino directo, sin cola)' {
    BeforeEach {
        $script:dataDir = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_rp_" + [Guid]::NewGuid())
    }

    AfterEach {
        Remove-Item $script:dataDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'escribe la orden, dispara la tarea y devuelve el resultado' {
        Mock -ModuleName PublishToIIS Start-PublishTask {
            param($TaskName, $DataDir)
            # La tarea real hace eco del runId de la orden: aquí, igual.
            $runId = (Get-Content (Join-Path $DataDir 'publish-order.json') -Raw | ConvertFrom-Json).runId
            "{`"status`":`"ok`",`"runId`":`"$runId`",`"environment`":`"devecoand1`",`"branch`":`"main_deploy-20260730`"}" |
                Set-Content (Join-Path $DataDir 'publish-order.result.json') -Encoding UTF8
        }

        $r = Request-Publish -Environment 'devecoand1' -Branch 'main_deploy-20260730' -Execute -Direct `
            -DataDir $script:dataDir -TimeoutSeconds 5
        $r.status | Should -Be 'ok'
        $r.branch | Should -Be 'main_deploy-20260730'
        Should -Invoke -ModuleName PublishToIIS Start-PublishTask -Times 1
    }

    It 'no devuelve el resultado de la ejecución anterior aunque siga en disco' {
        New-Item -ItemType Directory -Path $script:dataDir | Out-Null
        '{"status":"error","message":"lo de ayer","runId":"de-ayer"}' |
            Set-Content (Join-Path $script:dataDir 'publish-order.result.json') -Encoding UTF8

        Mock -ModuleName PublishToIIS Start-PublishTask {
            param($TaskName, $DataDir)
            $runId = (Get-Content (Join-Path $DataDir 'publish-order.json') -Raw | ConvertFrom-Json).runId
            "{`"status`":`"ok`",`"message`":`"lo de ahora`",`"runId`":`"$runId`"}" |
                Set-Content (Join-Path $DataDir 'publish-order.result.json') -Encoding UTF8
        }

        (Request-Publish -Environment 'devecoand1' -Branch 'main' -Direct -DataDir $script:dataDir -TimeoutSeconds 10).message |
            Should -Be 'lo de ahora'
    }

    It 'con -NoWait no espera resultado y devuelve la orden escrita' {
        Mock -ModuleName PublishToIIS Start-PublishTask { }
        $r = Request-Publish -Environment 'devecoand1' -Branch 'main' -Direct -DataDir $script:dataDir -NoWait
        $r.status | Should -Be 'triggered'
        Test-Path (Join-Path $script:dataDir 'publish-order.json') | Should -BeTrue
    }

    It 'no dispara la tarea si la orden es inválida' {
        Mock -ModuleName PublishToIIS Start-PublishTask { }
        { Request-Publish -Environment 'devecoand1' -Branch 'bad;branch' -Direct -DataDir $script:dataDir } |
            Should -Throw '*formato inválido*'
        Should -Invoke -ModuleName PublishToIIS Start-PublishTask -Times 0
    }
}

Describe 'Endpoint de despliegue' {
    BeforeEach {
        $script:dataDir = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_ep_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:dataDir | Out-Null
        $script:token = 'a' * 64
    }

    AfterEach {
        Remove-Item $script:dataDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    Context 'token' {
        It 'genera un token de 64 hex y lo persiste' {
            $t = New-DeployEndpointToken -DataDir $script:dataDir
            $t | Should -Match '^[0-9a-f]{64}$'
            (Get-DeployEndpointToken -DataDir $script:dataDir) | Should -Be $t
        }

        It 'no sobrescribe un token existente sin -Force' {
            New-DeployEndpointToken -DataDir $script:dataDir | Out-Null
            { New-DeployEndpointToken -DataDir $script:dataDir } | Should -Throw '*Ya existe*'
        }

        It 'con -Force rota el token' {
            $a = New-DeployEndpointToken -DataDir $script:dataDir
            $b = New-DeployEndpointToken -DataDir $script:dataDir -Force
            $a | Should -Not -Be $b
        }

        It 'valida el token correcto y rechaza el incorrecto (y el vacío)' {
            InModuleScope PublishToIIS {
                (Test-DeployEndpointToken -Presented 'secreto' -Expected 'secreto') | Should -BeTrue
                (Test-DeployEndpointToken -Presented 'malo' -Expected 'secreto') | Should -BeFalse
                (Test-DeployEndpointToken -Presented '' -Expected 'secreto') | Should -BeFalse
            }
        }
    }

    Context 'Invoke-DeployEndpointRequest' {
        It '/health responde 200 sin token' {
            $r = Invoke-DeployEndpointRequest -Method GET -Path '/health' -DataDir $script:dataDir
            $r.status | Should -Be 200
            $r.body.ok | Should -BeTrue
        }

        It 'rechaza con 401 cualquier ruta protegida sin token válido' {
            $r = Invoke-DeployEndpointRequest -Method GET -Path '/api/environments' `
                -Token 'malo' -ExpectedToken $script:token -DataDir $script:dataDir
            $r.status | Should -Be 401
        }

        It 'lista los entornos permitidos con token válido' {
            $r = Invoke-DeployEndpointRequest -Method GET -Path '/api/environments' `
                -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
            $r.status | Should -Be 200
            $r.body.environments | Should -Contain 'devecoesp1'
            $r.body.environments | Should -Not -Contain 'prod'
        }

        It 'POST /api/publish encola, devuelve 202 queued con runId y posición 1' {
            $body = '{"environment":"devecoesp1","branch":"main_deploy-20260901","execute":true}'
            $r = Invoke-DeployEndpointRequest -Method POST -Path '/api/publish' -Body $body `
                -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
            $r.status | Should -Be 202
            $r.body.status | Should -Be 'queued'
            $r.body.runId | Should -Not -BeNullOrEmpty
            $r.body.position | Should -Be 1
            $r.body.execute | Should -BeTrue
            @(Get-DeployQueue -DataDir $script:dataDir).Count | Should -Be 1
        }

        It 'POST /api/publish conserva requestedBy en la orden encolada, saneado a texto plano' {
            $body = '{"environment":"devecoesp1","branch":"main","execute":true,"requestedBy":"PC-ANA\\ana<script>"}'
            $r = Invoke-DeployEndpointRequest -Method POST -Path '/api/publish' -Body $body `
                -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
            $r.status | Should -Be 202
            (Get-DeployQueue -DataDir $script:dataDir)[0].requestedBy | Should -Be 'PC-ANA\anascript'
        }

        It 'POST /api/publish sin requestedBy encola con la cuenta del proceso' {
            $body = '{"environment":"devecoesp1","branch":"main","execute":true}'
            Invoke-DeployEndpointRequest -Method POST -Path '/api/publish' -Body $body `
                -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir | Out-Null
            (Get-DeployQueue -DataDir $script:dataDir)[0].requestedBy | Should -Be "$env:COMPUTERNAME\$env:USERNAME"
        }

        It 'un execute que no es booleano degrada a dry-run' {
            $body = '{"environment":"devecoesp1","branch":"main","execute":"true"}'
            $r = Invoke-DeployEndpointRequest -Method POST -Path '/api/publish' -Body $body `
                -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
            $r.body.execute | Should -BeFalse
            (Get-DeployQueue -DataDir $script:dataDir)[0].execute | Should -BeFalse
        }

        It 'rechaza con 400 una rama con formato inválido, sin encolar nada' {
            $body = '{"environment":"devecoesp1","branch":"main;otra"}'
            $r = Invoke-DeployEndpointRequest -Method POST -Path '/api/publish' -Body $body `
                -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
            $r.status | Should -Be 400
            @(Get-DeployQueue -DataDir $script:dataDir).Count | Should -Be 0
        }

        It 'rechaza con 400 un entorno fuera de la lista blanca (prod), sin encolar' {
            $body = '{"environment":"prod","branch":"main"}'
            $r = Invoke-DeployEndpointRequest -Method POST -Path '/api/publish' -Body $body `
                -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
            $r.status | Should -Be 400
            @(Get-DeployQueue -DataDir $script:dataDir).Count | Should -Be 0
        }

        It 'una segunda orden NO se rechaza: se encola en posición 2' {
            $body = '{"environment":"devecoesp1","branch":"main"}'
            Invoke-DeployEndpointRequest -Method POST -Path '/api/publish' -Body $body `
                -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir | Out-Null
            $r = Invoke-DeployEndpointRequest -Method POST -Path '/api/publish' -Body $body `
                -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
            $r.status | Should -Be 202
            $r.body.position | Should -Be 2
            @(Get-DeployQueue -DataDir $script:dataDir).Count | Should -Be 2
        }

        It '/api/queue lista la cola pendiente en orden' {
            Add-DeployQueueItem -Environment 'devecoesp1' -Branch 'rama-a' -DataDir $script:dataDir | Out-Null
            Add-DeployQueueItem -Environment 'devecoand1' -Branch 'rama-b' -DataDir $script:dataDir | Out-Null
            $r = Invoke-DeployEndpointRequest -Method GET -Path '/api/queue' `
                -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
            $r.status | Should -Be 200
            $r.body.queue[0].branch | Should -Be 'rama-a'
            $r.body.queue[1].branch | Should -Be 'rama-b'
        }

        It '/api/result devuelve el resultado terminado por runId' {
            New-Item -ItemType Directory -Path (Join-Path $script:dataDir 'results') -Force | Out-Null
            '{"status":"ok","runId":"xyz","message":"hecho"}' |
                Set-Content (Join-Path $script:dataDir 'results\xyz.json') -Encoding UTF8
            $r = Invoke-DeployEndpointRequest -Method GET -Path '/api/result' -Query @{ runId = 'xyz' } `
                -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
            $r.status | Should -Be 200
            $r.body.message | Should -Be 'hecho'
        }

        It '/api/result devuelve queued si la orden sigue en la cola' {
            $item = Add-DeployQueueItem -Environment 'devecoesp1' -Branch 'main' -DataDir $script:dataDir
            $r = Invoke-DeployEndpointRequest -Method GET -Path '/api/result' -Query @{ runId = $item.runId } `
                -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
            $r.status | Should -Be 200
            $r.body.status | Should -Be 'queued'
            $r.body.position | Should -Be 1
        }

        It '/api/result devuelve 404 para un runId desconocido' {
            $r = Invoke-DeployEndpointRequest -Method GET -Path '/api/result' -Query @{ runId = 'nada' } `
                -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
            $r.status | Should -Be 404
        }

        It 'una ruta desconocida devuelve 404' {
            $r = Invoke-DeployEndpointRequest -Method GET -Path '/api/loquesea' `
                -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
            $r.status | Should -Be 404
        }
    }

    Context 'cola FIFO (Add / Get / Drain)' {
        It 'Add valida entorno y rama antes de encolar' {
            { Add-DeployQueueItem -Environment 'prod' -Branch 'main' -DataDir $script:dataDir } | Should -Throw '*no permitido*'
            { Add-DeployQueueItem -Environment 'devecoesp1' -Branch 'main;otra' -DataDir $script:dataDir } | Should -Throw '*inválido*'
            @(Get-DeployQueue -DataDir $script:dataDir).Count | Should -Be 0
        }

        It 'conserva el orden de llegada (FIFO) aunque se encolen seguidas' {
            foreach ($b in 'a', 'b', 'c', 'd', 'e') {
                Add-DeployQueueItem -Environment 'devecoesp1' -Branch $b -DataDir $script:dataDir | Out-Null
            }
            (Get-DeployQueue -DataDir $script:dataDir).branch | Should -Be @('a', 'b', 'c', 'd', 'e')
        }

        It 'Drain procesa la cola de una en una, escribe resultados y la vacía' {
            Mock -ModuleName PublishToIIS Request-Publish { [pscustomobject]@{ status = 'ok'; message = 'mock' } }
            # Tres entornos: dos publicaciones del mismo entorno se sustituyen (ver «Sustituir, cancelar y vaciar»).
            $ids = @()
            foreach ($e in 'devecoesp1', 'devecoand1', 'devecoesp2') {
                $ids += (Add-DeployQueueItem -Environment $e -Branch 'main' -Execute -DataDir $script:dataDir).runId
            }
            $n = Invoke-DeployQueueDrain -DataDir $script:dataDir
            $n | Should -Be 3
            @(Get-DeployQueue -DataDir $script:dataDir).Count | Should -Be 0
            Should -Invoke -ModuleName PublishToIIS Request-Publish -Times 3
            foreach ($id in $ids) {
                (Get-DeployResult -RunId $id -DataDir $script:dataDir).status | Should -Be 'ok'
            }
        }

        It 'Drain pasa el requestedBy de la orden a Request-Publish y lo deja en el resultado' {
            Mock -ModuleName PublishToIIS Request-Publish { [pscustomobject]@{ status = 'ok'; message = 'mock' } }
            $id = (Add-DeployQueueItem -Environment 'devecoesp1' -Branch 'main' -Execute -RequestedBy 'PC-ANA\ana' -DataDir $script:dataDir).runId
            Invoke-DeployQueueDrain -DataDir $script:dataDir | Out-Null
            Should -Invoke -ModuleName PublishToIIS Request-Publish -Times 1 -ParameterFilter { $RequestedBy -eq 'PC-ANA\ana' }
            (Get-DeployResult -RunId $id -DataDir $script:dataDir).requestedBy | Should -Be 'PC-ANA\ana'
        }

        It 'Drain marca error el runId si la publicación lanza, y sigue con el resto' {
            Mock -ModuleName PublishToIIS Request-Publish { throw 'boom' }
            $id = (Add-DeployQueueItem -Environment 'devecoesp1' -Branch 'x' -Execute -DataDir $script:dataDir).runId
            Invoke-DeployQueueDrain -DataDir $script:dataDir | Out-Null
            $res = Get-DeployResult -RunId $id -DataDir $script:dataDir
            $res.status | Should -Be 'error'
            $res.message | Should -Be 'boom'
            @(Get-DeployQueue -DataDir $script:dataDir).Count | Should -Be 0
        }

        It 'Drain aparta una orden ilegible a .bad sin atascarse' {
            Mock -ModuleName PublishToIIS Request-Publish { [pscustomobject]@{ status = 'ok'; message = 'mock' } }
            $qdir = Join-Path $script:dataDir 'queue'
            New-Item -ItemType Directory -Path $qdir -Force | Out-Null
            'esto no es json' | Set-Content (Join-Path $qdir '000000000001-corrupta.json') -Encoding UTF8
            $good = (Add-DeployQueueItem -Environment 'devecoesp1' -Branch 'buena' -Execute -DataDir $script:dataDir).runId
            Invoke-DeployQueueDrain -DataDir $script:dataDir | Out-Null
            (Get-ChildItem $qdir -Filter '*.bad').Count | Should -Be 1
            (Get-DeployResult -RunId $good -DataDir $script:dataDir).status | Should -Be 'ok'
        }
    }
}

Describe 'Sustituir, cancelar y vaciar la cola' {
    BeforeEach {
        $script:dataDir = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_cancel_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:dataDir | Out-Null
        $script:token = 'a' * 64
        # Que una orden esté en marcha lo dice su resultado, que el drenador escribe al cogerla.
        $script:enMarcha = {
            param([string]$RunId)
            $rdir = Join-Path $script:dataDir 'results'
            New-Item -ItemType Directory -Path $rdir -Force | Out-Null
            "{`"status`":`"running`",`"runId`":`"$RunId`"}" | Set-Content (Join-Path $rdir "$RunId.json") -Encoding UTF8
        }
    }

    AfterEach {
        Remove-Item Env:PUBLISHTOIIS_RUNID -ErrorAction SilentlyContinue
        Remove-Item $script:dataDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    Context 'sustituir' {
        It 'una publicación sustituye a la que espera para el mismo entorno, que acaba como superseded' {
            $vieja = Add-DeployQueueItem -Environment 'devecoesp1' -Branch 'main_SI-1' -Execute -DataDir $script:dataDir
            $nueva = Add-DeployQueueItem -Environment 'devecoesp1' -Branch 'next' -Execute -DataDir $script:dataDir
            @($nueva.superseded) | Should -Be @($vieja.runId)
            $nueva.position | Should -Be 1
            (Get-DeployQueue -DataDir $script:dataDir).runId | Should -Be @($nueva.runId)
            $r = Get-DeployResult -RunId $vieja.runId -DataDir $script:dataDir
            $r.status | Should -Be 'error'
            $r.outcome | Should -Be 'superseded'
            $r.supersededBy | Should -Be $nueva.runId
            $r.message | Should -BeLike "*'next'*"
        }

        It 'no sustituye a la de otro entorno, a una que ya corre ni con un dry-run' {
            $otra = Add-DeployQueueItem -Environment 'devecoand1' -Branch 'main' -Execute -DataDir $script:dataDir
            $corre = Add-DeployQueueItem -Environment 'devecoesp1' -Branch 'main' -Execute -DataDir $script:dataDir
            & $script:enMarcha $corre.runId
            $espera = Add-DeployQueueItem -Environment 'devecoesp1' -Branch 'next' -Execute -DataDir $script:dataDir
            @($espera.superseded) | Should -BeNullOrEmpty
            $seco = Add-DeployQueueItem -Environment 'devecoesp1' -Branch 'otra' -DataDir $script:dataDir
            @($seco.superseded) | Should -BeNullOrEmpty
            @(Get-DeployQueue -DataDir $script:dataDir).Count | Should -Be 4
            (Get-DeployResult -RunId $otra.runId -DataDir $script:dataDir).status | Should -Be 'queued'
        }

        It 'POST /api/publish dice en su respuesta a cuál ha sustituido' {
            $body = '{"environment":"devecoesp1","branch":"main","execute":true}'
            $a = Invoke-DeployEndpointRequest -Method POST -Path '/api/publish' -Body $body -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
            $b = Invoke-DeployEndpointRequest -Method POST -Path '/api/publish' -Body $body -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
            @($b.body.superseded) | Should -Be @($a.body.runId)
        }
    }

    Context 'cancelar' {
        It 'una orden en cola sale de la cola y acaba como cancelled' {
            $item = Add-DeployQueueItem -Environment 'devecoesp1' -Branch 'main' -Execute -DataDir $script:dataDir
            $r = Stop-DeployQueueItem -RunId $item.runId -RequestedBy 'PC-ANA\ana' -DataDir $script:dataDir
            $r.state | Should -Be 'cancelled'
            @(Get-DeployQueue -DataDir $script:dataDir).Count | Should -Be 0
            $res = Get-DeployResult -RunId $item.runId -DataDir $script:dataDir
            $res.status | Should -Be 'error'
            $res.outcome | Should -Be 'cancelled'
            $res.message | Should -BeLike '*PC-ANA\ana*'
        }

        It 'una en marcha deja la marca y para los procesos de la publicación' {
            Mock -ModuleName PublishToIIS Stop-PublishOrderChildren { 'MSBuild.exe (123)' }
            $item = Add-DeployQueueItem -Environment 'devecoesp1' -Branch 'main' -Execute -DataDir $script:dataDir
            & $script:enMarcha $item.runId
            $r = Stop-DeployQueueItem -RunId $item.runId -RequestedBy 'PC-ANA\ana' -DataDir $script:dataDir
            $r.state | Should -Be 'cancelling'
            @($r.stopped) | Should -Be @('MSBuild.exe (123)')
            Test-Path (Join-Path $script:dataDir "cancel\$($item.runId)") | Should -BeTrue
            Should -Invoke -ModuleName PublishToIIS Stop-PublishOrderChildren -Times 1 -ParameterFilter { $Lane -eq 'publish' }
        }

        It 'en pleno cambio de versión del site no se corta' {
            Mock -ModuleName PublishToIIS Stop-PublishOrderChildren { }
            $item = Add-DeployQueueItem -Environment 'devecoesp1' -Branch 'main' -Execute -DataDir $script:dataDir
            & $script:enMarcha $item.runId
            'x' | Set-Content (Join-Path $script:dataDir 'publish-swap.lock')
            $r = Stop-DeployQueueItem -RunId $item.runId -DataDir $script:dataDir
            $r.state | Should -Be 'swapping'
            Test-Path (Join-Path $script:dataDir "cancel\$($item.runId)") | Should -BeFalse
            Should -Invoke -ModuleName PublishToIIS Stop-PublishOrderChildren -Times 0
        }

        It 'un refresco de BD en marcha no se corta' {
            Mock -ModuleName PublishToIIS Stop-PublishOrderChildren { }
            $r = InModuleScope PublishToIIS -Parameters @{ d = $script:dataDir } {
                param($d)
                Stop-RunningDeploy -RunId 'abcdef12-0000' -Lane dbrefresh -RequestedBy 'x' -DataDir $d
            }
            $r.state | Should -Be 'refused'
            Should -Invoke -ModuleName PublishToIIS Stop-PublishOrderChildren -Times 0
        }

        It 'un runId terminado o desconocido lo dice, y uno con otro formato se rechaza' {
            $rdir = Join-Path $script:dataDir 'results'
            New-Item -ItemType Directory -Path $rdir -Force | Out-Null
            '{"status":"ok","runId":"aaaaaaaa-1111","message":"hecho"}' | Set-Content (Join-Path $rdir 'aaaaaaaa-1111.json') -Encoding UTF8
            (Stop-DeployQueueItem -RunId 'aaaaaaaa-1111' -DataDir $script:dataDir).state | Should -Be 'finished'
            (Stop-DeployQueueItem -RunId 'bbbbbbbb-2222' -DataDir $script:dataDir).state | Should -Be 'unknown'
            { Stop-DeployQueueItem -RunId '*' -DataDir $script:dataDir } | Should -Throw '*formato*'
        }

        It 'Start-PublishPhase para la publicación con la marca de su orden, salvo con -NoCancelCheck' {
            $env:PUBLISHTOIIS_RUNID = 'cccccccc-3333'
            New-Item -ItemType Directory -Path (Join-Path $script:dataDir 'cancel') -Force | Out-Null
            'ana' | Set-Content (Join-Path $script:dataDir 'cancel\cccccccc-3333')
            InModuleScope PublishToIIS -Parameters @{ d = $script:dataDir } {
                param($d)
                { Start-PublishPhase -Name 'msbuild' -DataDir $d } | Should -Throw "*'msbuild'*"
                { Start-PublishPhase -Name 'limpieza' -DataDir $d -NoCancelCheck } | Should -Not -Throw
                { Start-PublishPhase -Name 'fin' -DataDir $d } | Should -Not -Throw
            }
            Remove-Item Env:PUBLISHTOIIS_RUNID
            InModuleScope PublishToIIS -Parameters @{ d = $script:dataDir } {
                param($d)
                { Start-PublishPhase -Name 'msbuild' -DataDir $d } | Should -Not -Throw
                Start-PublishPhase -Name 'fin' -DataDir $d
            }
        }

        It 'el drenador pasa el outcome de la tarea a su resultado y borra la marca' {
            Mock -ModuleName PublishToIIS Request-Publish { [pscustomobject]@{ status = 'error'; outcome = 'cancelled'; message = 'Cancelada por ana' } }
            $item = Add-DeployQueueItem -Environment 'devecoesp1' -Branch 'main' -Execute -DataDir $script:dataDir
            New-Item -ItemType Directory -Path (Join-Path $script:dataDir 'cancel') -Force | Out-Null
            'ana' | Set-Content (Join-Path $script:dataDir "cancel\$($item.runId)")
            Invoke-DeployQueueDrain -DataDir $script:dataDir | Out-Null
            $res = Get-DeployResult -RunId $item.runId -DataDir $script:dataDir
            $res.outcome | Should -Be 'cancelled'
            $res.status | Should -Be 'error'
            Test-Path (Join-Path $script:dataDir "cancel\$($item.runId)") | Should -BeFalse
        }
    }

    Context 'vaciar' {
        It 'sin -IncludeRunning cancela lo que espera y deja la que corre' {
            Mock -ModuleName PublishToIIS Stop-PublishOrderChildren { }
            $corre = Add-DeployQueueItem -Environment 'devecoesp1' -Branch 'main' -Execute -DataDir $script:dataDir
            & $script:enMarcha $corre.runId
            $a = Add-DeployQueueItem -Environment 'devecoand1' -Branch 'main' -Execute -DataDir $script:dataDir
            $b = Add-DeployQueueItem -Environment 'devecoesp2' -Branch 'main' -Execute -DataDir $script:dataDir
            $r = Clear-DeployQueue -DataDir $script:dataDir
            ($r.results | Where-Object state -eq 'cancelled').runId | Should -Be @($a.runId, $b.runId)
            ($r.results | Where-Object runId -eq $corre.runId).state | Should -Be 'running'
            Should -Invoke -ModuleName PublishToIIS Stop-PublishOrderChildren -Times 0
        }

        It 'con -IncludeRunning aborta también la que corre' {
            Mock -ModuleName PublishToIIS Stop-PublishOrderChildren { }
            $corre = Add-DeployQueueItem -Environment 'devecoesp1' -Branch 'main' -Execute -DataDir $script:dataDir
            & $script:enMarcha $corre.runId
            $r = Clear-DeployQueue -IncludeRunning -DataDir $script:dataDir
            ($r.results | Where-Object runId -eq $corre.runId).state | Should -Be 'cancelling'
        }
    }

    Context 'endpoint' {
        It 'POST /api/cancel con runId cancela; desconocido 404; sin runId válido 400' {
            $item = Add-DeployQueueItem -Environment 'devecoesp1' -Branch 'main' -Execute -DataDir $script:dataDir
            $r = Invoke-DeployEndpointRequest -Method POST -Path '/api/cancel' -Body "{`"runId`":`"$($item.runId)`",`"requestedBy`":`"PC-ANA\\ana`"}" `
                -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
            $r.status | Should -Be 200
            $r.body.state | Should -Be 'cancelled'
            $r = Invoke-DeployEndpointRequest -Method POST -Path '/api/cancel' -Body '{"runId":"dddddddd-4444"}' `
                -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
            $r.status | Should -Be 404
            $r = Invoke-DeployEndpointRequest -Method POST -Path '/api/cancel' -Body '{"runId":"*"}' `
                -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
            $r.status | Should -Be 400
        }

        It 'POST /api/cancel en pleno cambio de versión responde 409' {
            $item = Add-DeployQueueItem -Environment 'devecoesp1' -Branch 'main' -Execute -DataDir $script:dataDir
            & $script:enMarcha $item.runId
            'x' | Set-Content (Join-Path $script:dataDir 'publish-swap.lock')
            $r = Invoke-DeployEndpointRequest -Method POST -Path '/api/cancel' -Body "{`"runId`":`"$($item.runId)`"}" `
                -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
            $r.status | Should -Be 409
            $r.body.state | Should -Be 'swapping'
        }

        It 'POST /api/cancel con all vacía la cola' {
            Add-DeployQueueItem -Environment 'devecoesp1' -Branch 'main' -Execute -DataDir $script:dataDir | Out-Null
            Add-DeployQueueItem -Environment 'devecoand1' -Branch 'main' -Execute -DataDir $script:dataDir | Out-Null
            $r = Invoke-DeployEndpointRequest -Method POST -Path '/api/cancel' -Body '{"all":true}' `
                -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
            $r.status | Should -Be 200
            @($r.body.results).Count | Should -Be 2
            @(Get-DeployQueue -DataDir $script:dataDir).Count | Should -Be 0
        }

        It 'POST /api/cancel exige token' {
            $r = Invoke-DeployEndpointRequest -Method POST -Path '/api/cancel' -Body '{"all":true}' `
                -Token 'malo' -ExpectedToken $script:token -DataDir $script:dataDir
            $r.status | Should -Be 401
        }
    }

    Context 'clientes' {
        It 'Stop-RemotePublish manda runId y requestedBy a /api/cancel' {
            Mock -ModuleName PublishToIIS Invoke-RestMethod { [pscustomobject]@{ runId = 'r1'; state = 'cancelled' } }
            $r = Stop-RemotePublish -Url 'http://ep.test' -Token 't' -RunId 'eeeeeeee-5555' -RequestedBy 'PC-ANA\ana'
            $r.state | Should -Be 'cancelled'
            Should -Invoke -ModuleName PublishToIIS Invoke-RestMethod -Times 1 -ParameterFilter {
                $Uri -eq 'http://ep.test/api/cancel' -and ([Text.Encoding]::UTF8.GetString($Body) -like '*"runId":"eeeeeeee-5555"*') -and
                ([Text.Encoding]::UTF8.GetString($Body) -like '*"requestedBy":"PC-ANA\\ana"*')
            }
        }

        It 'Clear-RemoteQueue -IncludeRunning manda all e includeRunning' {
            Mock -ModuleName PublishToIIS Invoke-RestMethod { [pscustomobject]@{ results = @([pscustomobject]@{ runId = 'r1'; state = 'cancelled' }) } }
            $r = Clear-RemoteQueue -Url 'http://ep.test' -Token 't' -IncludeRunning
            @($r).Count | Should -Be 1
            Should -Invoke -ModuleName PublishToIIS Invoke-RestMethod -Times 1 -ParameterFilter {
                ([Text.Encoding]::UTF8.GetString($Body) -like '*"all":true*') -and ([Text.Encoding]::UTF8.GetString($Body) -like '*"includeRunning":true*')
            }
        }

        It 'Wait-RemoteResult termina con una orden sustituida y la devuelve con su outcome' {
            Mock -ModuleName PublishToIIS Invoke-RestMethod { [pscustomobject]@{ status = 'error'; outcome = 'superseded'; message = 'Sustituida' } }
            Mock -ModuleName PublishToIIS Start-Sleep { }
            $r = InModuleScope PublishToIIS { Wait-RemoteResult -Url 'http://ep.test' -Headers @{} -RunId 'r1' -PollSeconds 0 }
            $r.outcome | Should -Be 'superseded'
        }
    }
}

Describe 'Request-RemotePublish' {
    It 'manda requestedBy en la orden: el indicado, o EQUIPO\usuario del proceso' {
        Mock -ModuleName PublishToIIS Invoke-RestMethod { [pscustomobject]@{ runId = 'r1'; position = 1 } }
        Request-RemotePublish -Url 'http://ep.test' -Token 't' -Environment 'devecoesp1' -Branch 'main' -NoWait -RequestedBy 'PC-ANA\ana' | Out-Null
        Should -Invoke -ModuleName PublishToIIS Invoke-RestMethod -Times 1 -ParameterFilter {
            $Method -eq 'Post' -and ([Text.Encoding]::UTF8.GetString($Body) -like '*"requestedBy":"PC-ANA\\ana"*')
        }
        Request-RemotePublish -Url 'http://ep.test' -Token 't' -Environment 'devecoesp1' -Branch 'main' -NoWait | Out-Null
        $propio = "$env:COMPUTERNAME\\$env:USERNAME"
        Should -Invoke -ModuleName PublishToIIS Invoke-RestMethod -Times 1 -ParameterFilter {
            $Method -eq 'Post' -and ([Text.Encoding]::UTF8.GetString($Body) -like "*`"requestedBy`":`"$propio`"*")
        }
    }
}

Describe 'Wait-RemoteResult' {
    # Dos publicaciones dieron «Timeout» con el límite gastado en la cola del endpoint (detrás de builds de 20
    # minutos) y terminaron bien después: el límite de ejecución cuenta desde que la orden empieza a correr.
    BeforeEach {
        $script:polls = 0
        $script:inicio = Get-Date
        Mock -ModuleName PublishToIIS Start-Sleep { }
        # Cada sondeo «avanza» 10 s el reloj del módulo
        Mock -ModuleName PublishToIIS Get-Date { $script:inicio.AddSeconds(10 * $script:polls) }
    }

    It 'no cuenta la espera en cola contra el límite de ejecución' {
        Mock -ModuleName PublishToIIS Invoke-RestMethod {
            $script:polls++
            if ($script:polls -le 4) { [pscustomobject]@{ status = 'queued'; position = 2 } }
            elseif ($script:polls -le 6) { [pscustomobject]@{ status = 'running' } }
            else { [pscustomobject]@{ status = 'ok'; message = 'Publicado' } }
        }
        $r = InModuleScope PublishToIIS { Wait-RemoteResult -Url 'http://ep.test' -Headers @{} -RunId 'r1' -TimeoutSeconds 25 -QueueTimeoutSeconds 3600 -PollSeconds 1 }
        $r.status | Should -Be 'ok'
    }

    It 'corta si la ejecución pasa de su límite' {
        Mock -ModuleName PublishToIIS Invoke-RestMethod { $script:polls++; [pscustomobject]@{ status = 'running' } }
        { InModuleScope PublishToIIS { Wait-RemoteResult -Url 'http://ep.test' -Headers @{} -RunId 'r1' -TimeoutSeconds 25 -QueueTimeoutSeconds 3600 -PollSeconds 1 } } |
            Should -Throw '*desde que empezó a correr*'
    }

    It 'corta si la orden no sale de la cola en su tope' {
        Mock -ModuleName PublishToIIS Invoke-RestMethod { $script:polls++; [pscustomobject]@{ status = 'queued'; position = 3 } }
        { InModuleScope PublishToIIS { Wait-RemoteResult -Url 'http://ep.test' -Headers @{} -RunId 'r1' -TimeoutSeconds 25 -QueueTimeoutSeconds 60 -PollSeconds 1 } } |
            Should -Throw '*en cola*'
    }
}

Describe 'Get-PublishToIISRepo' {
    BeforeEach {
        $script:tmp = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_repo_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path (Join-Path $script:tmp '.git') -Force | Out-Null
        $script:prevEnv = $env:PUBLISHTOIIS_REPO
    }

    AfterEach {
        $env:PUBLISHTOIIS_REPO = $script:prevEnv
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'usa -RepoPath cuando se le pasa' {
        Get-PublishToIISRepo -RepoPath $script:tmp | Should -Be (Resolve-Path $script:tmp).Path
    }

    It 'usa PUBLISHTOIIS_REPO si no se le pasa ruta' {
        $env:PUBLISHTOIIS_REPO = $script:tmp
        Get-PublishToIISRepo | Should -Be (Resolve-Path $script:tmp).Path
    }

    It 'cae en el propio repo del módulo si no hay variable' {
        $env:PUBLISHTOIIS_REPO = $null
        # Los tests corren sobre la copia de trabajo, así que debe resolverla
        Get-PublishToIISRepo | Should -Match 'PublishToIIS$'
    }

    It 'rechaza una ruta que no es copia de trabajo git' {
        $noRepo = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_norepo_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path $noRepo | Out-Null
        try {
            # Sin .git no la acepta: cae al siguiente candidato, nunca la devuelve
            Get-PublishToIISRepo -RepoPath $noRepo | Should -Not -Be $noRepo
        }
        finally { Remove-Item $noRepo -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Register-PublishTask' {
    It 'falla con mensaje accionable si no encuentra el repo' {
        Mock -ModuleName PublishToIIS Get-PublishToIISRepo { throw 'No se encontró la copia de trabajo git del módulo.' }
        { Register-PublishTask } | Should -Throw '*copia de trabajo git*'
    }
}

Describe 'Register-DeployEndpoint' {
    It 'localiza el repo y ejecuta el script de registro del endpoint' {
        $fakeRepo = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_ep_reg_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path (Join-Path $fakeRepo 'tools') -Force | Out-Null
        # Un script sonda que solo escribe que lo llamaron (no eleva ni registra nada).
        $marker = Join-Path $fakeRepo 'called.txt'
        Set-Content (Join-Path $fakeRepo 'tools\Register-DeployEndpointTask.ps1') `
            "param([int]`$Port,[string]`$TaskName,[string]`$DrainerTaskName,[string]`$PublishTaskName) 'called ' + `$Port | Set-Content '$marker'"
        try {
            Mock -ModuleName PublishToIIS Get-PublishToIISRepo { $fakeRepo }
            Register-DeployEndpoint -Port 8799
            Test-Path $marker | Should -BeTrue
            (Get-Content $marker -Raw).Trim() | Should -Be 'called 8799'
        }
        finally { Remove-Item $fakeRepo -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'falla con mensaje accionable si el repo no trae las tools del endpoint' {
        $bareRepo = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_ep_bare_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path $bareRepo -Force | Out-Null
        try {
            Mock -ModuleName PublishToIIS Get-PublishToIISRepo { $bareRepo }
            { Register-DeployEndpoint } | Should -Throw '*Update-PublishToIIS*'
        }
        finally { Remove-Item $bareRepo -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Register-DeployProxySite' {
    It 'localiza el repo y ejecuta el script del site pasando el hostname' {
        $fakeRepo = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_ps_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path (Join-Path $fakeRepo 'tools') -Force | Out-Null
        $marker = Join-Path $fakeRepo 'called.txt'
        Set-Content (Join-Path $fakeRepo 'tools\Register-DeployProxySite.ps1') `
            "param([string]`$HostName,[int]`$Port,[string]`$SiteName,[string]`$RestrictToIp,[string]`$CertThumbprint,[string]`$FromSite,[switch]`$DryRun,[switch]`$NonInteractive) `$HostName + '|' + `$Port | Set-Content '$marker'"
        try {
            Mock -ModuleName PublishToIIS Get-PublishToIISRepo { $fakeRepo }
            Register-DeployProxySite -HostName 'deployments-76.economitza.com' -DryRun
            (Get-Content $marker -Raw).Trim() | Should -Be 'deployments-76.economitza.com|8770'
        }
        finally { Remove-Item $fakeRepo -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'falla con mensaje accionable si el repo no trae el script del site' {
        $bareRepo = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_ps_bare_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path $bareRepo -Force | Out-Null
        try {
            Mock -ModuleName PublishToIIS Get-PublishToIISRepo { $bareRepo }
            { Register-DeployProxySite -HostName 'x.economitza.com' } | Should -Throw '*Update-PublishToIIS*'
        }
        finally { Remove-Item $bareRepo -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Tokens por servidor y Get-DeployServerUrl' {
    BeforeEach {
        $script:dataDir = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_tok_" + [Guid]::NewGuid())
    }
    AfterEach { Remove-Item $script:dataDir -Recurse -Force -ErrorAction SilentlyContinue }

    It 'Set/Get-DeployToken guarda y lee cada token por nombre de servidor' {
        Set-DeployToken -Server 'srvA' -Token 'tok-A' -DataDir $script:dataDir
        Set-DeployToken -Server 'srvB' -Token 'tok-B' -DataDir $script:dataDir
        Get-DeployToken -Server 'srvA' -DataDir $script:dataDir | Should -Be 'tok-A'
        Get-DeployToken -Server 'srvB' -DataDir $script:dataDir | Should -Be 'tok-B'
    }

    It 'Get-DeployToken sin registro y sin variable devuelve null' {
        $prev = $env:PUBLISHTOIIS_API_TOKEN
        $env:PUBLISHTOIIS_API_TOKEN = $null
        try { Get-DeployToken -Server 'noexiste' -DataDir $script:dataDir | Should -BeNullOrEmpty }
        finally { $env:PUBLISHTOIIS_API_TOKEN = $prev }
    }

    It 'Get-DeployServerUrl resuelve el endpointUrl del config' {
        Get-DeployServerUrl -Server 'deployments-76' | Should -Be 'https://deployments-76.economitza.com'
        Get-DeployServerUrl -Server 'portatil' | Should -Be 'http://127.0.0.1:8770'
    }

    It 'Get-DeployServerUrl falla si el servidor no existe en el config' {
        { Get-DeployServerUrl -Server 'inventado' } | Should -Throw '*no está en la sección*'
    }
}

Describe 'Cliente remoto en Linux (sin ProgramData ni COMPUTERNAME)' {
    BeforeEach {
        $script:prev = @{}
        foreach ($v in 'ProgramData', 'COMPUTERNAME', 'USERNAME', 'XDG_DATA_HOME') {
            $script:prev[$v] = [Environment]::GetEnvironmentVariable($v)
        }
    }
    AfterEach {
        foreach ($v in $script:prev.Keys) { [Environment]::SetEnvironmentVariable($v, $script:prev[$v]) }
    }

    It 'Get-PublishDataDir usa ProgramData cuando existe' {
        $env:ProgramData = 'C:\PD'
        InModuleScope PublishToIIS { Get-PublishDataDir } | Should -Be (Join-Path 'C:\PD' 'PublishToIIS')
    }

    It 'Get-PublishDataDir cae a XDG_DATA_HOME, y si no a ~/.local/share' {
        $env:ProgramData = $null
        $env:XDG_DATA_HOME = Join-Path $TestDrive 'xdg'
        InModuleScope PublishToIIS { Get-PublishDataDir } | Should -Be (Join-Path (Join-Path $TestDrive 'xdg') 'PublishToIIS')
        $env:XDG_DATA_HOME = $null
        InModuleScope PublishToIIS { Get-PublishDataDir } | Should -Be (Join-Path (Join-Path $HOME '.local/share') 'PublishToIIS')
    }

    It 'Get-RequesterIdentity cae al nombre de la máquina y del usuario del proceso' {
        $env:COMPUTERNAME = $null
        $env:USERNAME = $null
        InModuleScope PublishToIIS { Get-RequesterIdentity } |
            Should -Be "$([Environment]::MachineName)\$([Environment]::UserName)"
    }

    It 'Get-DeployToken lee el token del registro de la carpeta de datos por defecto' {
        $env:ProgramData = $null
        $env:XDG_DATA_HOME = Join-Path $TestDrive 'xdg-tok'
        Set-DeployToken -Server 'srvL' -Token 'tok-L'
        Get-DeployToken -Server 'srvL' | Should -Be 'tok-L'
        Test-Path (Join-Path $TestDrive 'xdg-tok/PublishToIIS/tokens/srvL.txt') | Should -BeTrue
    }
}

Describe 'Register-Dashboard' {
    It 'localiza el repo y ejecuta el script de registro del dashboard' {
        $fakeRepo = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_dash_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path (Join-Path $fakeRepo 'tools') -Force | Out-Null
        $marker = Join-Path $fakeRepo 'called.txt'
        Set-Content (Join-Path $fakeRepo 'tools\Register-DashboardTask.ps1') `
            "param([int]`$Port,[string]`$TaskName,[string]`$PythonExe) 'called ' + `$Port | Set-Content '$marker'"
        try {
            Mock -ModuleName PublishToIIS Get-PublishToIISRepo { $fakeRepo }
            Register-Dashboard -Port 8799
            (Get-Content $marker -Raw).Trim() | Should -Be 'called 8799'
        }
        finally { Remove-Item $fakeRepo -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'falla con mensaje accionable si el repo no trae el script del dashboard' {
        $bareRepo = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_dash_bare_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path $bareRepo -Force | Out-Null
        try {
            Mock -ModuleName PublishToIIS Get-PublishToIISRepo { $bareRepo }
            { Register-Dashboard } | Should -Throw '*Update-PublishToIIS*'
        }
        finally { Remove-Item $bareRepo -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Set-WebConfigSiteHost' {
    # Los enlaces de los correos del e-market salen de urlWeb: en un site de prueba tienen que
    # apuntar a ese site y no al localhost:56006 de la plantilla.
    BeforeEach {
        $script:tmp = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:tmp | Out-Null
        $script:cfg = Join-Path $script:tmp 'web.config'
    }

    AfterEach {
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'pone el host del site en urlWeb y deja el resto como estaba' {
        Set-Content $script:cfg -Encoding UTF8 -Value '<configuration><appSettings><add key="urlWeb" value="localhost:56006" /><add key="otra" value="x" /></appSettings></configuration>'
        $cambiado = InModuleScope PublishToIIS -Parameters @{ cfg = $script:cfg } { Set-WebConfigSiteHost -WebConfigPath $cfg -HostName 'devecoesp1.economitza.com' }
        $cambiado | Should -BeTrue
        $xml = [xml](Get-Content $script:cfg -Raw)
        $xml.SelectSingleNode("//add[@key='urlWeb']").value | Should -Be 'devecoesp1.economitza.com'
        $xml.SelectSingleNode("//add[@key='otra']").value | Should -Be 'x'
    }

    It 'no toca nada si ya es ese host o si el web.config no tiene urlWeb' {
        Set-Content $script:cfg -Encoding UTF8 -Value '<configuration><appSettings><add key="urlWeb" value="esp.emkt.test" /></appSettings></configuration>'
        InModuleScope PublishToIIS -Parameters @{ cfg = $script:cfg } { Set-WebConfigSiteHost -WebConfigPath $cfg -HostName 'esp.emkt.test' } | Should -BeFalse
        Set-Content $script:cfg -Encoding UTF8 -Value '<configuration><appSettings /></configuration>'
        InModuleScope PublishToIIS -Parameters @{ cfg = $script:cfg } { Set-WebConfigSiteHost -WebConfigPath $cfg -HostName 'esp.emkt.test' } | Should -BeFalse
        (Get-Content $script:cfg -Raw) | Should -Not -Match 'urlWeb'
    }
}

Describe 'Set-WebConfigApiUrl' {
    # La API que llama un site sale de su entrada de environments.json, no de la plantilla de la que se sembró.
    BeforeEach {
        $script:tmp = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:tmp | Out-Null
        $script:cfg = Join-Path $script:tmp 'web.config'
    }

    AfterEach {
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'pone la API del entorno en UrlApiEconomitza y deja el resto como estaba' {
        Set-Content $script:cfg -Encoding UTF8 -Value '<configuration><appSettings><add key="UrlApiEconomitza" value="https://testapidevecoesp.economitza.com" /><add key="urlWeb" value="x" /></appSettings></configuration>'
        $cambiado = InModuleScope PublishToIIS -Parameters @{ cfg = $script:cfg } { Set-WebConfigApiUrl -WebConfigPath $cfg -ApiUrl 'https://devecoesp1api.economitza.com' }
        $cambiado | Should -BeTrue
        $xml = [xml](Get-Content $script:cfg -Raw)
        $xml.SelectSingleNode("//add[@key='UrlApiEconomitza']").value | Should -Be 'https://devecoesp1api.economitza.com'
        $xml.SelectSingleNode("//add[@key='urlWeb']").value | Should -Be 'x'
    }

    It 'no toca nada si ya es esa API o si el web.config no tiene UrlApiEconomitza' {
        Set-Content $script:cfg -Encoding UTF8 -Value '<configuration><appSettings><add key="UrlApiEconomitza" value="https://devecoesp1api.economitza.com" /></appSettings></configuration>'
        InModuleScope PublishToIIS -Parameters @{ cfg = $script:cfg } { Set-WebConfigApiUrl -WebConfigPath $cfg -ApiUrl 'https://devecoesp1api.economitza.com' } | Should -BeFalse
        Set-Content $script:cfg -Encoding UTF8 -Value '<configuration><appSettings /></configuration>'
        InModuleScope PublishToIIS -Parameters @{ cfg = $script:cfg } { Set-WebConfigApiUrl -WebConfigPath $cfg -ApiUrl 'https://devecoesp1api.economitza.com' } | Should -BeFalse
        (Get-Content $script:cfg -Raw) | Should -Not -Match 'UrlApiEconomitza'
    }

    It 'rechaza una API que no sea una URL http(s)' {
        Set-Content $script:cfg -Encoding UTF8 -Value '<configuration><appSettings><add key="UrlApiEconomitza" value="https://a" /></appSettings></configuration>'
        { InModuleScope PublishToIIS -Parameters @{ cfg = $script:cfg } { Set-WebConfigApiUrl -WebConfigPath $cfg -ApiUrl 'devecoesp1api' } } | Should -Throw
    }
}

Describe 'Protect-ProductionWebConfig' {
    BeforeEach {
        $script:tmp = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:tmp | Out-Null
        $script:targetCfg = Join-Path $script:tmp 'target_web.config'
        $script:releasingCfg = Join-Path $script:tmp 'releasing_web.config'
        Set-Content $script:targetCfg '<production/>'
        Set-Content $script:releasingCfg '<repo/>'
    }

    AfterEach {
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'by default preserves the production web.config over the published one' {
        $result = Protect-ProductionWebConfig -TargetWebConfig $script:targetCfg -ReleasingWebConfig $script:releasingCfg
        $result | Should -Be 'preserved'
        Get-Content $script:releasingCfg | Should -Be '<production/>'
    }

    It 'with -Override keeps the repo web.config and saves production copy as .previous' {
        $result = Protect-ProductionWebConfig -TargetWebConfig $script:targetCfg -ReleasingWebConfig $script:releasingCfg -Override
        $result | Should -Be 'overridden'
        Get-Content $script:releasingCfg | Should -Be '<repo/>'
        Get-Content "$($script:releasingCfg).previous" | Should -Be '<production/>'
    }

    It 'does nothing when there is no production web.config' {
        Remove-Item $script:targetCfg
        $result = Protect-ProductionWebConfig -TargetWebConfig $script:targetCfg -ReleasingWebConfig $script:releasingCfg
        $result | Should -Be 'no-production-webconfig'
        Get-Content $script:releasingCfg | Should -Be '<repo/>'
    }
}

Describe 'Protect-ProductionWebConfig: lo ligado a los binarios viaja con el build' {
    # Las redirecciones de ensamblados (<runtime>) y los ensamblados de compilacion de Razor
    # dependen de las DLL del build, no del entorno: conservarlas del servidor rompia el site
    # cada vez que el build cambiaba de version una DLL (System.Memory de NPOI 2.7.6, 07/10/2026).
    BeforeEach {
        $script:tmp = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:tmp | Out-Null
        $script:targetCfg = Join-Path $script:tmp 'target_web.config'
        $script:releasingCfg = Join-Path $script:tmp 'releasing_web.config'
        Set-Content $script:targetCfg -Encoding UTF8 -Value @'
<?xml version="1.0" encoding="utf-8"?>
<configuration>
  <appSettings>
    <add key="UrlApiEconomitza" value="https://servidor.example/" />
  </appSettings>
  <system.web>
    <compilation debug="false" targetFramework="4.8">
      <assemblies>
        <add assembly="System.Web.Abstractions, Version=4.0.0.0, Culture=neutral, PublicKeyToken=31BF3856AD364E35" />
      </assemblies>
    </compilation>
  </system.web>
  <runtime>
    <assemblyBinding xmlns="urn:schemas-microsoft-com:asm.v1">
      <dependentAssembly>
        <assemblyIdentity name="System.Memory" publicKeyToken="cc7b13ffcd2ddd51" culture="neutral" />
        <bindingRedirect oldVersion="0.0.0.0-4.0.1.1" newVersion="4.0.1.1" />
      </dependentAssembly>
    </assemblyBinding>
  </runtime>
</configuration>
'@
        Set-Content $script:releasingCfg -Encoding UTF8 -Value @'
<?xml version="1.0" encoding="utf-8"?>
<configuration>
  <appSettings>
    <add key="UrlApiEconomitza" value="https://repo.example/" />
  </appSettings>
  <system.web>
    <compilation debug="true" targetFramework="4.8">
      <assemblies>
        <add assembly="System.Web.Abstractions, Version=4.0.0.0, Culture=neutral, PublicKeyToken=31BF3856AD364E35" />
        <add assembly="netstandard, Version=2.0.0.0, Culture=neutral, PublicKeyToken=cc7b13ffcd2ddd51" />
      </assemblies>
    </compilation>
  </system.web>
  <runtime>
    <assemblyBinding xmlns="urn:schemas-microsoft-com:asm.v1">
      <dependentAssembly>
        <assemblyIdentity name="System.Memory" publicKeyToken="cc7b13ffcd2ddd51" culture="neutral" />
        <bindingRedirect oldVersion="0.0.0.0-4.0.1.2" newVersion="4.0.1.2" />
      </dependentAssembly>
    </assemblyBinding>
  </runtime>
</configuration>
'@
    }

    AfterEach {
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'conserva la configuracion del servidor y toma <runtime> del build' {
        $result = Protect-ProductionWebConfig -TargetWebConfig $script:targetCfg -ReleasingWebConfig $script:releasingCfg
        $result | Should -Be 'preserved'
        [xml]$merged = Get-Content $script:releasingCfg -Raw
        $merged.configuration.appSettings.add.value | Should -Be 'https://servidor.example/'
        $merged.configuration.'system.web'.compilation.debug | Should -Be 'false'
        $merged.configuration.runtime.assemblyBinding.dependentAssembly.bindingRedirect.newVersion | Should -Be '4.0.1.2'
    }

    It 'anade los ensamblados de compilacion que solo trae el build sin quitar los del servidor' {
        Protect-ProductionWebConfig -TargetWebConfig $script:targetCfg -ReleasingWebConfig $script:releasingCfg | Out-Null
        [xml]$merged = Get-Content $script:releasingCfg -Raw
        $assemblies = @($merged.configuration.'system.web'.compilation.assemblies.add | ForEach-Object { $_.assembly })
        $assemblies.Count | Should -Be 2
        ($assemblies -like 'netstandard,*').Count | Should -Be 1
    }

    It 'pone el <runtime> del build aunque el servidor no tuviera ninguno' {
        [xml]$server = Get-Content $script:targetCfg -Raw
        $null = $server.configuration.RemoveChild($server.configuration.runtime)
        $server.Save($script:targetCfg)
        Protect-ProductionWebConfig -TargetWebConfig $script:targetCfg -ReleasingWebConfig $script:releasingCfg | Out-Null
        [xml]$merged = Get-Content $script:releasingCfg -Raw
        $merged.configuration.runtime.assemblyBinding.dependentAssembly.bindingRedirect.newVersion | Should -Be '4.0.1.2'
        $merged.configuration.appSettings.add.value | Should -Be 'https://servidor.example/'
    }

    It 'deja el build como esta si el servidor no tiene <runtime> que sustituir ni el build lo trae' {
        [xml]$build = Get-Content $script:releasingCfg -Raw
        $null = $build.configuration.RemoveChild($build.configuration.runtime)
        $build.Save($script:releasingCfg)
        Protect-ProductionWebConfig -TargetWebConfig $script:targetCfg -ReleasingWebConfig $script:releasingCfg | Out-Null
        [xml]$merged = Get-Content $script:releasingCfg -Raw
        $merged.configuration.runtime.assemblyBinding.dependentAssembly.bindingRedirect.newVersion | Should -Be '4.0.1.1'
    }
}

Describe 'Publish preserva connections.config como el web.config' {
    It 'Protect-ProductionWebConfig sirve para connections.config: preserva el del site sobre el del build' {
        $tmp = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_conn_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path (Join-Path $tmp 'site') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $tmp 'rel') -Force | Out-Null
        try {
            'SITE' | Set-Content (Join-Path $tmp 'site\connections.config')
            'BUILD' | Set-Content (Join-Path $tmp 'rel\connections.config')
            $r = Protect-ProductionWebConfig -TargetWebConfig (Join-Path $tmp 'site\connections.config') -ReleasingWebConfig (Join-Path $tmp 'rel\connections.config')
            $r | Should -Be 'preserved'
            (Get-Content (Join-Path $tmp 'rel\connections.config') -Raw).Trim() | Should -Be 'SITE'
            # y si el build no trae el fichero (gitignored en el repo), el del site igualmente viaja
            Remove-Item (Join-Path $tmp 'rel\connections.config')
            Protect-ProductionWebConfig -TargetWebConfig (Join-Path $tmp 'site\connections.config') -ReleasingWebConfig (Join-Path $tmp 'rel\connections.config') | Should -Be 'preserved'
            Test-Path (Join-Path $tmp 'rel\connections.config') | Should -BeTrue
        }
        finally { Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Aprovisionamiento de sites (Initialize-IisSite y piezas)' {
    BeforeEach {
        $script:tmp = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_prov_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:tmp | Out-Null
    }
    AfterEach { Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue }

    It 'Test-CertCoversHost acepta el nombre exacto y el wildcard de un nivel, y rechaza el resto' {
        InModuleScope PublishToIIS {
            (Test-CertCoversHost -DnsNames @('*.economitza.com') -Target 'devecoesp3.economitza.com') | Should -BeTrue
            (Test-CertCoversHost -DnsNames @('devecoesp3.economitza.com') -Target 'devecoesp3.economitza.com') | Should -BeTrue
            (Test-CertCoversHost -DnsNames @('*.economitza.com') -Target 'a.b.economitza.com') | Should -BeFalse
            (Test-CertCoversHost -DnsNames @('*.emkt.test') -Target 'devecoesp3.economitza.com') | Should -BeFalse
        }
    }

    Context 'Set-ConnectionStringCatalog' {
        It 'cambia el catálogo en el connections.config al que apunta el Web.config por configSource' {
            $web = Join-Path $script:tmp 'Web.config'
            $conn = Join-Path $script:tmp 'connections.config'
            '<configuration><connectionStrings configSource="connections.config"/></configuration>' | Set-Content $web -Encoding UTF8
            @'
<connectionStrings>
  <add name="cc" connectionString="Data Source=localhost;Initial Catalog=CCEspana;Integrated Security=True" providerName="System.Data.SqlClient" />
  <add name="otra" connectionString="Data Source=MBM\SQL2014;Initial Catalog=CCGenericos;User ID=u;Password=p" providerName="System.Data.SqlClient" />
</connectionStrings>
'@ | Set-Content $conn -Encoding UTF8

            $n = Set-ConnectionStringCatalog -WebConfigPath $web -DatabaseMap @{ CCEspana = 'CCEspana_esp3' }
            $n | Should -Be 1
            $txt = Get-Content $conn -Raw
            $txt | Should -Match 'Initial Catalog=CCEspana_esp3;Integrated'
            $txt | Should -Match 'Initial Catalog=CCGenericos;'
        }

        It 'cambia el catálogo en un Web.config con las cadenas inline (Database= también) y no toca el resto' {
            $web = Join-Path $script:tmp 'Web.config'
            @'
<configuration>
  <connectionStrings>
    <add name="a" connectionString="Server=.;Database=CCAndorra;Trusted_Connection=True" />
    <add name="b" connectionString="Server=.;Database=Logs;Trusted_Connection=True" />
  </connectionStrings>
</configuration>
'@ | Set-Content $web -Encoding UTF8
            (Set-ConnectionStringCatalog -WebConfigPath $web -DatabaseMap @{ ccandorra = 'CCAndorra_and3' }) | Should -Be 1
            $txt = Get-Content $web -Raw
            $txt | Should -Match 'Database=CCAndorra_and3;'
            $txt | Should -Match 'Database=Logs;'
        }

        It 'devuelve 0 si el mapa no casa con ninguna cadena o no hay fichero' {
            $web = Join-Path $script:tmp 'Web.config'
            '<configuration><connectionStrings><add name="a" connectionString="Server=.;Database=X" /></connectionStrings></configuration>' | Set-Content $web -Encoding UTF8
            (Set-ConnectionStringCatalog -WebConfigPath $web -DatabaseMap @{ Y = 'Z' }) | Should -Be 0
            (Set-ConnectionStringCatalog -WebConfigPath (Join-Path $script:tmp 'no.config') -DatabaseMap @{ Y = 'Z' }) | Should -Be 0
        }
    }

    It 'Get-LocalIntegratedSqlServers sigue el configSource y solo devuelve instancias locales con Integrated Security' {
        $web = Join-Path $script:tmp 'Web.config'
        $conn = Join-Path $script:tmp 'connections.config'
        '<configuration><connectionStrings configSource="connections.config"/></configuration>' | Set-Content $web -Encoding UTF8
        @'
<connectionStrings>
  <add name="local" connectionString="Data Source=localhost;Initial Catalog=CCEspana;Integrated Security=True" />
  <add name="remota" connectionString="Data Source=MBM\SQL2014;Initial Catalog=CCGenericos;User ID=u;Password=p" />
  <add name="localsql" connectionString="Data Source=.\SQLEXPRESS;Initial Catalog=X;User ID=u;Password=p" />
</connectionStrings>
'@ | Set-Content $conn -Encoding UTF8
        InModuleScope PublishToIIS -Parameters @{ web = $web } {
            $srv = Get-LocalIntegratedSqlServers -WebConfigPath $web
            @($srv) | Should -Be @('localhost')
        }
    }

    It 'ConvertTo-DatabaseMap acepta hashtable y PSCustomObject (del JSON) y devuelve null si está vacío' {
        InModuleScope PublishToIIS {
            $h = ConvertTo-DatabaseMap ([pscustomobject]@{ CCEspana = 'CCEspana_esp3' })
            $h | Should -BeOfType [hashtable]
            $h['CCEspana'] | Should -Be 'CCEspana_esp3'
            (ConvertTo-DatabaseMap @{ a = 'b' })['a'] | Should -Be 'b'
            ConvertTo-DatabaseMap $null | Should -BeNullOrEmpty
            ConvertTo-DatabaseMap ([pscustomobject]@{}) | Should -BeNullOrEmpty
        }
    }

    It 'Initialize-IisSite exige administrador (o IIS): sin elevación lanza antes de tocar nada' {
        $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        if ($isAdmin) { Set-ItResult -Skipped -Because 'la sesión de tests está elevada' ; return }
        { Initialize-IisSite -Name 'p2iis-test' -Destination (Join-Path $script:tmp 'site') -HostName 'p2iis.test' } |
            Should -Throw '*administrador*'
        Test-Path (Join-Path $script:tmp 'site') | Should -BeFalse
    }

    It 'Invoke-DeployOrder (dry-run) con entorno ad hoc que declara templateSite lo refleja en el plan sin tocar IIS' {
        $def = [pscustomobject]@{
            name = 'p2iis-adhoc-prov'; origin = 'C:\x\repo\Proj'; destination = 'C:\x\www\site'
            siteUrl = 'https://p2iis-adhoc.test'; templateSite = 'devecoesp1'; databaseMap = [pscustomobject]@{ CCEspana = 'CCEspana_x' }
        }
        $plan = Invoke-DeployOrder -Environment 'p2iis-adhoc-prov' -Branch 'main' -EnvironmentDef $def 6>$null
        $plan.provision | Should -Match "plantilla 'devecoesp1'"
        $plan.mode | Should -Be 'DRY-RUN'
    }

    It 'Invoke-DeployOrder (dry-run) sin templateSite deja provision en "-"' {
        $plan = Invoke-DeployOrder -Environment 'devecoesp1' -Branch 'main' 6>$null
        $plan.provision | Should -Be '-'
    }
}

Describe 'Órdenes de actualización del módulo (kind=update)' {
    BeforeEach {
        $script:dataDir = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_upd_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:dataDir | Out-Null
        $script:token = 'b' * 64
    }
    AfterEach { Remove-Item $script:dataDir -Recurse -Force -ErrorAction SilentlyContinue }

    Context 'orden local' {
        It 'Write-UpdateOrder escribe kind=update con runId y requestedBy, y Read-PublishOrder la lee sin exigir entorno ni rama' {
            $o = Write-UpdateOrder -DataDir $script:dataDir -RequestedBy 'PC-ANA\ana'
            $o.runId | Should -Not -BeNullOrEmpty
            $raw = Get-Content $o.path -Raw | ConvertFrom-Json
            $raw.kind | Should -Be 'update'
            $raw.requestedBy | Should -Be 'PC-ANA\ana'

            $leida = Read-PublishOrder -Path $o.path
            $leida.kind | Should -Be 'update'
            $leida.runId | Should -Be $o.runId
            $leida.execute | Should -BeTrue
            $leida.environment | Should -BeNullOrEmpty
        }

        It 'Read-PublishOrder sigue exigiendo entorno y rama en las órdenes de publicación y rechaza tipos desconocidos' {
            $p = Join-Path $script:dataDir 'publish-order.json'
            '{"kind":"publish","runId":"r"}' | Set-Content $p -Encoding UTF8
            { Read-PublishOrder -Path $p } | Should -Throw "*'environment'*"
            '{"kind":"reboot","runId":"r"}' | Set-Content $p -Encoding UTF8
            { Read-PublishOrder -Path $p } | Should -Throw '*desconocido*'
            '{"environment":"devecoesp1","branch":"main","runId":"r"}' | Set-Content $p -Encoding UTF8
            (Read-PublishOrder -Path $p).kind | Should -Be 'publish'
        }

        It 'Request-ModuleUpdate deja la orden, dispara la tarea y devuelve el resultado con su runId' {
            Mock -ModuleName PublishToIIS Start-PublishTask {
                # simula la tarea elevada: consume la orden y deja el resultado
                $orden = Get-Content (Join-Path $DataDir 'publish-order.json') -Raw | ConvertFrom-Json
                [pscustomobject]@{ status = 'ok'; message = 'Módulo actualizado: 0.4.7 -> 0.5.0'; runId = $orden.runId; kind = $orden.kind } |
                    ConvertTo-Json | Set-Content (Join-Path $DataDir 'publish-order.result.json') -Encoding UTF8
            }
            $res = Request-ModuleUpdate -DataDir $script:dataDir -TimeoutSeconds 10 -Quiet 6>$null
            $res.status | Should -Be 'ok'
            $res.kind | Should -Be 'update'
            Should -Invoke -ModuleName PublishToIIS Start-PublishTask -Times 1 -ParameterFilter { $TaskName -eq 'Publish Local' }
        }
    }

    Context 'cola y drenador' {
        It 'Add-DeployQueueItem -Kind update encola sin entorno ni rama y la cola lo muestra' {
            $item = Add-DeployQueueItem -Kind update -RequestedBy 'PC-ANA\ana' -DataDir $script:dataDir
            $q = @(Get-DeployQueue -DataDir $script:dataDir)
            $q.Count | Should -Be 1
            $q[0].kind | Should -Be 'update'
            $q[0].runId | Should -Be $item.runId
            (Get-DeployResult -RunId $item.runId -DataDir $script:dataDir).kind | Should -Be 'update'
        }

        It 'una orden de publicación sin entorno o rama sigue rechazándose' {
            { Add-DeployQueueItem -Environment 'devecoesp1' -DataDir $script:dataDir } | Should -Throw "*'environment' y 'branch'*"
        }

        It 'el drenador no pasa la siguiente orden a Publish Local mientras la tarea sigue en marcha' {
            $script:estados = [Collections.Generic.Queue[string]]::new([string[]]@('Running', 'Running', 'Ready'))
            Mock -ModuleName PublishToIIS Get-ScheduledTask { [pscustomobject]@{ State = $script:estados.Dequeue() } }
            Mock -ModuleName PublishToIIS Start-Sleep { }
            Mock -ModuleName PublishToIIS Request-ModuleUpdate {
                # la orden solo se despacha con la tarea ya libre
                $script:estados.Count | Should -Be 0
                [pscustomobject]@{ status = 'ok'; message = 'upd' }
            }
            Add-DeployQueueItem -Kind update -DataDir $script:dataDir | Out-Null
            Invoke-DeployQueueDrain -DataDir $script:dataDir | Should -Be 1
            Should -Invoke -ModuleName PublishToIIS Get-ScheduledTask -Times 3 -ParameterFilter { $TaskName -eq 'Publish Local' }
            Should -Invoke -ModuleName PublishToIIS Request-ModuleUpdate -Times 1
        }

        It 'al arrancar el listener se despierta al drenador solo si hay órdenes varadas en la cola' {
            Mock -ModuleName PublishToIIS Start-PublishTask { }
            InModuleScope PublishToIIS -Parameters @{ d = $script:dataDir } {
                param($d)
                Resume-StrandedQueue -DataDir $d | Should -BeFalse
                Add-DeployQueueItem -Kind update -DataDir $d | Out-Null
                Resume-StrandedQueue -DataDir $d | Should -BeTrue
            }
            Should -Invoke -ModuleName PublishToIIS Start-PublishTask -Times 1 -ParameterFilter { $TaskName -eq 'Publish Queue Drainer' }
        }

        It 'Drain ejecuta la actualización con Request-ModuleUpdate y las publicaciones con Request-Publish, en orden de llegada' {
            Mock -ModuleName PublishToIIS Request-Publish { [pscustomobject]@{ status = 'ok'; message = 'pub' } }
            Mock -ModuleName PublishToIIS Request-ModuleUpdate { [pscustomobject]@{ status = 'ok'; message = 'upd' } }
            $pub = (Add-DeployQueueItem -Environment 'devecoesp1' -Branch 'main' -Execute -DataDir $script:dataDir).runId
            $upd = (Add-DeployQueueItem -Kind update -DataDir $script:dataDir).runId
            $n = Invoke-DeployQueueDrain -DataDir $script:dataDir
            $n | Should -Be 2
            Should -Invoke -ModuleName PublishToIIS Request-Publish -Times 1
            Should -Invoke -ModuleName PublishToIIS Request-ModuleUpdate -Times 1
            $r = Get-DeployResult -RunId $upd -DataDir $script:dataDir
            $r.status | Should -Be 'ok'
            $r.kind | Should -Be 'update'
            $r.message | Should -Be 'upd'
            (Get-DeployResult -RunId $pub -DataDir $script:dataDir).kind | Should -Be 'publish'
        }
    }

    Context 'endpoint' {
        It 'POST /api/update encola (202) con kind update, la versión actual y sin necesitar cuerpo' {
            $r = Invoke-DeployEndpointRequest -Method POST -Path '/api/update' `
                -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
            $r.status | Should -Be 202
            $r.body.status | Should -Be 'queued'
            $r.body.kind | Should -Be 'update'
            $r.body.runId | Should -Not -BeNullOrEmpty
            $r.body.current.version | Should -Match '^\d+\.\d+\.\d+$'
            @(Get-DeployQueue -DataDir $script:dataDir)[0].kind | Should -Be 'update'
        }

        It 'POST /api/update conserva requestedBy saneado' {
            $r = Invoke-DeployEndpointRequest -Method POST -Path '/api/update' -Body '{"requestedBy":"PC-ANA\\ana <x>"}' `
                -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
            $r.status | Should -Be 202
            @(Get-DeployQueue -DataDir $script:dataDir)[0].requestedBy | Should -Be 'PC-ANA\ana x'
        }

        It 'GET /api/version devuelve la versión del manifiesto y exige token' {
            $sin = Invoke-DeployEndpointRequest -Method GET -Path '/api/version' -DataDir $script:dataDir
            $sin.status | Should -Be 401
            $r = Invoke-DeployEndpointRequest -Method GET -Path '/api/version' `
                -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
            $r.status | Should -Be 200
            $esperada = [regex]::Match((Get-Content (Join-Path $PSScriptRoot '..\PublishToIIS.psd1') -Raw), "ModuleVersion\s*=\s*'([^']+)'").Groups[1].Value
            $r.body.version | Should -Be $esperada
            $r.body.host | Should -Be $env:COMPUTERNAME
        }
    }

    Context 'cliente remoto' {
        It 'Request-RemoteUpdate hace POST a /api/update con requestedBy y con -NoWait devuelve el 202' {
            Mock -ModuleName PublishToIIS Invoke-RestMethod {
                [pscustomobject]@{ runId = 'u1'; position = 1; kind = 'update'; current = [pscustomobject]@{ version = '0.4.7'; commit = 'abc' } }
            }
            $r = Request-RemoteUpdate -Url 'http://ep.test' -Token 't' -NoWait -RequestedBy 'PC-ANA\ana' 6>$null
            $r.runId | Should -Be 'u1'
            Should -Invoke -ModuleName PublishToIIS Invoke-RestMethod -Times 1 -ParameterFilter {
                $Method -eq 'Post' -and $Uri -eq 'http://ep.test/api/update' -and
                ([Text.Encoding]::UTF8.GetString($Body) -like '*"requestedBy":"PC-ANA\\ana"*')
            }
        }

        It 'Request-RemoteUpdate espera como una publicación: la cola no cuenta contra su límite' {
            Mock -ModuleName PublishToIIS Invoke-RestMethod {
                [pscustomobject]@{ runId = 'u1'; position = 2; kind = 'update'; current = [pscustomobject]@{ version = '0.4.7'; commit = 'abc' } }
            }
            Mock -ModuleName PublishToIIS Wait-RemoteResult { [pscustomobject]@{ status = 'error'; message = 'x' } }
            $r = Request-RemoteUpdate -Url 'http://ep.test' -Token 't' -TimeoutSeconds 300 6>$null
            $r.status | Should -Be 'error'
            Should -Invoke -ModuleName PublishToIIS Wait-RemoteResult -Times 1 -ParameterFilter { $RunId -eq 'u1' -and $TimeoutSeconds -eq 300 }
        }

        It 'Get-RemoteDeployVersion consulta /api/version con el token' {
            Mock -ModuleName PublishToIIS Invoke-RestMethod { [pscustomobject]@{ version = '0.5.0' } }
            (Get-RemoteDeployVersion -Url 'http://ep.test/' -Token 't').version | Should -Be '0.5.0'
            Should -Invoke -ModuleName PublishToIIS Invoke-RestMethod -Times 1 -ParameterFilter {
                $Uri -eq 'http://ep.test/api/version' -and $Headers['X-Api-Token'] -eq 't'
            }
        }
    }
}

Describe 'Reciclado del app pool de un entorno (kind=recycle)' {
    BeforeEach {
        $script:dataDir = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_rec_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:dataDir | Out-Null
        $script:token = 'c' * 64
    }
    AfterEach { Remove-Item $script:dataDir -Recurse -Force -ErrorAction SilentlyContinue }

    It 'Write-RecycleOrder escribe kind=recycle con el entorno y Read-PublishOrder la lee sin exigir rama' {
        $o = Write-RecycleOrder -Environment 'devecoesp1' -DataDir $script:dataDir -RequestedBy 'PC-ANA\ana'
        $leida = Read-PublishOrder -Path $o.path
        $leida.kind | Should -Be 'recycle'
        $leida.environment | Should -Be 'devecoesp1'
        $leida.runId | Should -Be $o.runId
        $leida.execute | Should -BeTrue
        $leida.branch | Should -BeNullOrEmpty
    }

    It 'una orden de reciclado sin entorno o con uno fuera de la lista blanca se rechaza' {
        $p = Join-Path $script:dataDir 'publish-order.json'
        '{"kind":"recycle","runId":"r"}' | Set-Content $p -Encoding UTF8
        { Read-PublishOrder -Path $p } | Should -Throw "*'environment'*"
        { Write-RecycleOrder -Environment 'prod' -DataDir $script:dataDir } | Should -Throw '*no permitido*'
        { Add-DeployQueueItem -Kind recycle -Environment 'no-existe' -DataDir $script:dataDir } | Should -Throw '*no permitido*'
    }

    It 'Add-DeployQueueItem -Kind recycle encola en el carril de las publicaciones y el drenador lo pasa a Request-Recycle' {
        Mock -ModuleName PublishToIIS Request-Recycle { [pscustomobject]@{ status = 'ok'; message = 'reciclado' } }
        $item = Add-DeployQueueItem -Kind recycle -Environment 'devecoesp1' -DataDir $script:dataDir
        $item.lane | Should -Be 'publish'
        @(Get-DeployQueue -DataDir $script:dataDir)[0].kind | Should -Be 'recycle'
        Invoke-DeployQueueDrain -DataDir $script:dataDir | Should -Be 1
        Should -Invoke -ModuleName PublishToIIS Request-Recycle -Times 1 -ParameterFilter { $Environment -eq 'devecoesp1' -and $Direct }
        $r = Get-DeployResult -RunId $item.runId -DataDir $script:dataDir
        $r.status | Should -Be 'ok'
        $r.kind | Should -Be 'recycle'
    }

    It 'POST /api/recycle encola (202) y exige entorno de la lista blanca' {
        $r = Invoke-DeployEndpointRequest -Method POST -Path '/api/recycle' -Body '{"environment":"devecoesp1","requestedBy":"PC-ANA\\ana"}' `
            -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
        $r.status | Should -Be 202
        $r.body.kind | Should -Be 'recycle'
        @(Get-DeployQueue -DataDir $script:dataDir)[0].environment | Should -Be 'devecoesp1'

        $mal = Invoke-DeployEndpointRequest -Method POST -Path '/api/recycle' -Body '{"environment":"prod"}' `
            -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
        $mal.status | Should -Be 400
        $sin = Invoke-DeployEndpointRequest -Method POST -Path '/api/recycle' -Body '{}' `
            -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir
        $sin.status | Should -Be 400
    }

    It 'Request-RemoteRecycle hace POST a /api/recycle con el entorno y con -NoWait devuelve el 202' {
        Mock -ModuleName PublishToIIS Invoke-RestMethod { [pscustomobject]@{ runId = 'r1'; position = 1; kind = 'recycle' } }
        $r = Request-RemoteRecycle -Url 'http://ep.test' -Token 't' -Environment 'devecoandapi1' -NoWait -RequestedBy 'PC-ANA\ana' 6>$null
        $r.runId | Should -Be 'r1'
        Should -Invoke -ModuleName PublishToIIS Invoke-RestMethod -Times 1 -ParameterFilter {
            $Method -eq 'Post' -and $Uri -eq 'http://ep.test/api/recycle' -and
            ([Text.Encoding]::UTF8.GetString($Body) -like '*"environment":"devecoandapi1"*')
        }
    }
}

Describe 'Refresco de BD (kind=dbrefresh)' {
    BeforeEach {
        $script:root = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_db_" + [Guid]::NewGuid())
        $script:dataDir = Join-Path $script:root 'data'
        $script:repo = Join-Path $script:root 'repo'
        New-Item -ItemType Directory -Path $script:dataDir, (Join-Path $script:repo 'CentralCompres'), (Join-Path $script:repo 'tools\db-refresh') -Force | Out-Null
        Set-Content (Join-Path $script:repo 'tools\db-refresh\Sync-TestDatabase.ps1') 'exit 0'
        Set-Content (Join-Path $script:repo 'tools\db-refresh\replica.connection.json') '{}'

        function New-TestSite([string]$Name, [string]$ConnectionString, [switch]$ConfigSource) {
            $dir = Join-Path $script:root $Name
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            $add = "<add name=`"centralcompresConnectionString`" connectionString=`"$ConnectionString`" providerName=`"System.Data.SqlClient`" />"
            if ($ConfigSource) {
                "<configuration><connectionStrings configSource=`"connections.config`" /></configuration>" | Set-Content (Join-Path $dir 'Web.config')
                "<connectionStrings>$add</connectionStrings>" | Set-Content (Join-Path $dir 'connections.config')
            }
            else {
                "<configuration><connectionStrings>$add</connectionStrings></configuration>" | Set-Content (Join-Path $dir 'Web.config')
            }
            $dir
        }
        # Sin IIS de verdad: el pool es el de la convención y todos existen, salvo que el test diga otra cosa
        Mock -ModuleName PublishToIIS Get-SiteAppPool { $Fallback }
        Mock -ModuleName PublishToIIS Test-IISAppPoolExists { $true }
        $script:esp1 = New-TestSite 'esp1' 'Data Source=localhost;Initial Catalog=CCEspana;Integrated Security=True' -ConfigSource
        $script:esp3 = New-TestSite 'esp3' "Data Source=$env:COMPUTERNAME;Initial Catalog=ccespana;Integrated Security=True"
        $script:esp2 = New-TestSite 'esp2' 'Data Source=localhost;Initial Catalog=CCEspana_esp2;Integrated Security=True'
        $script:cfg = [pscustomobject]@{ server = 's76'; origin = (Join-Path $script:repo 'CentralCompres'); destination = $script:esp1; siteUrl = 'https://esp1.test' }
        $script:otros = @{
            devecoesp3 = [pscustomobject]@{ server = 's76'; destination = $script:esp3; appPool = 'pool3'; siteUrl = 'https://esp3.test' }
            devecoesp2 = [pscustomobject]@{ server = 's76'; destination = $script:esp2 }
            otroserver = [pscustomobject]@{ server = 'otro'; destination = $script:esp3 }
        }
    }
    AfterEach { Remove-Item $script:root -Recurse -Force -ErrorAction SilentlyContinue }

    Context 'plan' {
        It 'lee la BD del Web.config del site (siguiendo configSource) y para también los sites del mismo servidor que la comparten' {
            $p = Resolve-DbRefreshPlan -Environment devecoesp1 -TestEmail 'it@economitza.com' -Config $script:cfg -OtherEnvironments $script:otros -DataDir $script:dataDir
            $p.database | Should -Be 'CCEspana'
            $p.webConfig | Should -Be (Join-Path $script:esp1 'Web.config')
            $p.script | Should -Be (Join-Path $script:repo 'tools\db-refresh\Sync-TestDatabase.ps1')
            $p.replicaCredentials | Should -Be (Join-Path $script:repo 'tools\db-refresh\replica.connection.json')
            # localhost y el nombre de la máquina son la misma instancia; otra BD u otro servidor, no
            @($p.sites.environment) | Should -Be @('devecoesp1', 'devecoesp3')
            @($p.sites.appPool) | Should -Be @('devecoesp1', 'pool3')
        }

        It 'toma el buzón del entorno si no se pasa, y sin ninguno se niega' {
            $cfg = $script:cfg | Select-Object *; $cfg | Add-Member testEmail 'test@economitza.com'
            (Resolve-DbRefreshPlan -Environment devecoesp1 -Config $cfg -OtherEnvironments @{} -DataDir $script:dataDir).testEmail | Should -Be 'test@economitza.com'
            { Resolve-DbRefreshPlan -Environment devecoesp1 -Config $script:cfg -OtherEnvironments @{} -DataDir $script:dataDir } | Should -Throw '*TestEmail*'
        }

        It 'sin credenciales en el checkout usa las de la carpeta de datos, y sin ninguna se niega' {
            Remove-Item (Join-Path $script:repo 'tools\db-refresh\replica.connection.json')
            { Resolve-DbRefreshPlan -Environment devecoesp1 -TestEmail 'it@economitza.com' -Config $script:cfg -OtherEnvironments @{} -DataDir $script:dataDir } | Should -Throw '*credenciales de la réplica*'
            Set-Content (Join-Path $script:dataDir 'replica.connection.json') '{}'
            (Resolve-DbRefreshPlan -Environment devecoesp1 -TestEmail 'it@economitza.com' -Config $script:cfg -OtherEnvironments @{} -DataDir $script:dataDir).replicaCredentials |
                Should -Be (Join-Path $script:dataDir 'replica.connection.json')
        }

        It 'rechaza tablas con nombres raros, un checkout sin el script y un entorno fuera de la lista blanca' {
            { Resolve-DbRefreshPlan -Environment devecoesp1 -TestEmail 'it@economitza.com' -Tables 'Articles;DROP' -Config $script:cfg -OtherEnvironments @{} -DataDir $script:dataDir } | Should -Throw '*tabla inválido*'
            { Resolve-DbRefreshPlan -Environment prod -TestEmail 'it@economitza.com' } | Should -Throw '*no permitido*'
            Remove-Item (Join-Path $script:repo 'tools\db-refresh\Sync-TestDatabase.ps1')
            { Resolve-DbRefreshPlan -Environment devecoesp1 -TestEmail 'it@economitza.com' -Config $script:cfg -OtherEnvironments @{} -DataDir $script:dataDir } | Should -Throw '*Sync-TestDatabase.ps1*'
        }
    }

    Context 'ejecución' {
        It 'en dry-run llama al script sin -Execute, con el Web.config del site, y no para ningún pool' {
            Mock -ModuleName PublishToIIS Invoke-DbRefreshScript { 0 }
            Mock -ModuleName PublishToIIS New-DbRefreshSnapshot {
                [pscustomobject]@{ root = $Destination; script = 'C:\copia\tools\db-refresh\Sync-TestDatabase.ps1'; commit = 'abc123' }
            }
            Mock -ModuleName PublishToIIS Stop-IISAppPool { }
            $p = Invoke-DbRefreshOrder -Environment devecoesp1 -TestEmail 'it@economitza.com' -Tables 'Articles,Families' `
                -Config $script:cfg -OtherEnvironments $script:otros -DataDir $script:dataDir 6>$null
            $p.mode | Should -Be 'DRY-RUN'
            $esperado = Join-Path $script:esp1 'Web.config'
            Should -Invoke -ModuleName PublishToIIS Invoke-DbRefreshScript -Times 1 -ParameterFilter {
                # se ejecuta la copia fija, no el script del checkout compartido
                $Script -eq 'C:\copia\tools\db-refresh\Sync-TestDatabase.ps1' -and
                ($Arguments -join ' ') -like "*-ConnectionsConfig $esperado*" -and
                ($Arguments -join ' ') -like '*-Tables Articles,Families*' -and $Arguments -notcontains '-Execute'
            }
            Should -Invoke -ModuleName PublishToIIS Stop-IISAppPool -Times 0
        }

        It 'con -Execute para y arranca los pools de todos los sites de la BD aunque el script falle, con el candado solo mientras refresca' {
            Mock -ModuleName PublishToIIS Test-ProcessElevated { $true }
            $locks = Join-Path $script:dataDir 'dbrefresh-locks'
            $script:candadoDuranteElScript = $null
            $script:candadosAlArrancar = @()
            Mock -ModuleName PublishToIIS Invoke-DbRefreshScript { $script:candadoDuranteElScript = @(Get-ChildItem $locks -Filter *.json -ErrorAction SilentlyContinue).Count; 1 }
            Mock -ModuleName PublishToIIS Stop-IISAppPool { }
            Mock -ModuleName PublishToIIS Start-IISAppPool { $script:candadosAlArrancar += @(Get-ChildItem $locks -Filter *.json -ErrorAction SilentlyContinue).Count }
            Mock -ModuleName PublishToIIS New-DbRefreshSnapshot {
                [pscustomobject]@{ root = $Destination; script = 'C:\copia\tools\db-refresh\Sync-TestDatabase.ps1'; commit = 'abc123' }
            }
            Mock -ModuleName PublishToIIS Invoke-SiteWarmup { }
            { Invoke-DbRefreshOrder -Environment devecoesp1 -TestEmail 'it@economitza.com' -Execute `
                -Config $script:cfg -OtherEnvironments $script:otros -DataDir $script:dataDir 6>$null } | Should -Throw '*código 1*'
            Should -Invoke -ModuleName PublishToIIS Invoke-DbRefreshScript -Times 1 -ParameterFilter { $Arguments -contains '-Execute' }
            Should -Invoke -ModuleName PublishToIIS Stop-IISAppPool -Times 2
            Should -Invoke -ModuleName PublishToIIS Start-IISAppPool -Times 1 -ParameterFilter { $Name -eq 'devecoesp1' }
            Should -Invoke -ModuleName PublishToIIS Start-IISAppPool -Times 1 -ParameterFilter { $Name -eq 'pool3' }
            $script:candadoDuranteElScript | Should -Be 1
            # el candado se quita ANTES de arrancar: si no, una publicación entre medias dejaría su pool parado para siempre
            @($script:candadosAlArrancar | Where-Object { $_ -ne 0 }).Count | Should -Be 0
        }

        It 'el script hijo que escribe en stderr y sale con error no corta la salida ni pierde el código (Windows PowerShell 5.1)' {
            $hijo = Join-Path $script:root 'hijo.ps1'
            Set-Content $hijo -Encoding UTF8 -Value @(
                '[Console]::Error.WriteLine("primera linea de error")'
                'Write-Output "linea final"'
                'exit 3'
            )
            $psd1 = Join-Path $PSScriptRoot '..\PublishToIIS.psd1'
            # Es el intérprete de la tarea Publish Local: en pwsh 7 el stderr nativo ya no lanza.
            $cmd = "`$env:PSModulePath = [Environment]::GetEnvironmentVariable('PSModulePath','Machine'); Import-Module '$psd1'; " +
                   "`$ErrorActionPreference = 'Stop'; `$c = & (Get-Module PublishToIIS) { Invoke-DbRefreshScript -Script '$hijo' }; 'CODIGO=' + `$c"
            $salida = (& powershell.exe -NoProfile -NonInteractive -Command $cmd 2>&1 | ForEach-Object { [string]$_ }) -join "`n"
            $salida | Should -Match 'linea final'
            $salida | Should -Match 'CODIGO=3'
        }

        It 'el origen declarado en el entorno (sourceDatabase) llega al script como -SourceDatabase' {
            Mock -ModuleName PublishToIIS Invoke-DbRefreshScript { 0 }
            Mock -ModuleName PublishToIIS New-DbRefreshSnapshot {
                [pscustomobject]@{ root = $Destination; script = 'C:\\copia\\tools\\db-refresh\\Sync-TestDatabase.ps1'; commit = 'abc123' }
            }
            $cfg = $script:cfg | Select-Object *; $cfg | Add-Member sourceDatabase 'CCAndorra'
            (Invoke-DbRefreshOrder -Environment devecoand1 -TestEmail 'it@economitza.com' -Config $cfg -OtherEnvironments @{} -DataDir $script:dataDir 6>$null).sourceDatabase |
                Should -Be 'CCAndorra'
            Should -Invoke -ModuleName PublishToIIS Invoke-DbRefreshScript -Times 1 -ParameterFilter { ($Arguments -join ' ') -like '*-SourceDatabase CCAndorra*' }
        }

        It 'un site de la BD cuyo pool no está en el IIS se salta con aviso y no aborta el refresco' {
            Mock -ModuleName PublishToIIS Test-ProcessElevated { $true }
            Mock -ModuleName PublishToIIS Test-IISAppPoolExists { $Name -ne 'pool3' }
            Mock -ModuleName PublishToIIS Invoke-DbRefreshScript { 0 }
            Mock -ModuleName PublishToIIS Stop-IISAppPool { }
            Mock -ModuleName PublishToIIS Start-IISAppPool { }
            Mock -ModuleName PublishToIIS Invoke-SiteWarmup { }
            Mock -ModuleName PublishToIIS New-DbRefreshSnapshot {
                [pscustomobject]@{ root = $Destination; script = 'C:\copia\tools\db-refresh\Sync-TestDatabase.ps1'; commit = 'abc123' }
            }
            Invoke-DbRefreshOrder -Environment devecoesp1 -TestEmail 'it@economitza.com' -Execute `
                -Config $script:cfg -OtherEnvironments $script:otros -DataDir $script:dataDir -WarningVariable avisos -WarningAction SilentlyContinue 6>$null | Out-Null
            Should -Invoke -ModuleName PublishToIIS Invoke-DbRefreshScript -Times 1
            Should -Invoke -ModuleName PublishToIIS Stop-IISAppPool -Times 1 -ParameterFilter { $Name -eq 'devecoesp1' }
            Should -Invoke -ModuleName PublishToIIS Stop-IISAppPool -Times 0 -ParameterFilter { $Name -eq 'pool3' }
            ($avisos -join ' ') | Should -Match 'pool3'
        }

        It 'con -Execute y sin elevación no toca nada' {
            Mock -ModuleName PublishToIIS Test-ProcessElevated { $false }
            Mock -ModuleName PublishToIIS Invoke-DbRefreshScript { 0 }
            Mock -ModuleName PublishToIIS New-DbRefreshSnapshot {
                [pscustomobject]@{ root = $Destination; script = 'C:\copia\tools\db-refresh\Sync-TestDatabase.ps1'; commit = 'abc123' }
            }
            { Invoke-DbRefreshOrder -Environment devecoesp1 -TestEmail 'it@economitza.com' -Execute `
                -Config $script:cfg -OtherEnvironments @{} -DataDir $script:dataDir 6>$null } | Should -Throw '*elevado*'
            Should -Invoke -ModuleName PublishToIIS Invoke-DbRefreshScript -Times 0
        }
    }

    Context 'órdenes, cola y endpoint' {
        It 'Write-DbRefreshOrder escribe kind=dbrefresh y Read-PublishOrder la lee sin exigir rama' {
            $o = Write-DbRefreshOrder -Environment devecoesp1 -TestEmail 'it@economitza.com' -Tables 'A,B' -Execute -DataDir $script:dataDir -RequestedBy 'PC\ana'
            $l = Read-PublishOrder -Path $o.path
            $l.kind | Should -Be 'dbrefresh'
            $l.environment | Should -Be 'devecoesp1'
            $l.testEmail | Should -Be 'it@economitza.com'
            @($l.tables) | Should -Be @('A', 'B')
            $l.execute | Should -BeTrue
            $l.runId | Should -Be $o.runId
        }

        It 'la cola valida entorno, correo y tablas antes de encolar' {
            { Add-DeployQueueItem -Kind dbrefresh -DataDir $script:dataDir } | Should -Throw "*'environment'*"
            { Add-DeployQueueItem -Kind dbrefresh -Environment prod -DataDir $script:dataDir } | Should -Throw '*no permitido*'
            { Add-DeployQueueItem -Kind dbrefresh -Environment devecoesp1 -TestEmail 'no-es-correo' -DataDir $script:dataDir } | Should -Throw '*TestEmail*'
            { Add-DeployQueueItem -Kind dbrefresh -Environment devecoesp1 -Tables 'x y' -DataDir $script:dataDir } | Should -Throw '*tabla*'
            $item = Add-DeployQueueItem -Kind dbrefresh -Environment devecoesp1 -TestEmail 'it@economitza.com' -Tables 'A' -DataDir $script:dataDir
            $q = @(Get-DeployQueue -DataDir $script:dataDir)
            $q[0].kind | Should -Be 'dbrefresh'
            $raw = Get-Content $item.path -Raw | ConvertFrom-Json
            $raw.testEmail | Should -Be 'it@economitza.com'
            @($raw.tables) | Should -Be @('A')
        }

        It 'el drenador despacha el refresco a Request-DbRefresh directo y con espera larga' {
            Mock -ModuleName PublishToIIS Request-DbRefresh { [pscustomobject]@{ status = 'ok'; message = 'refrescada' } }
            $id = (Add-DeployQueueItem -Kind dbrefresh -Environment devecoesp1 -TestEmail 'it@economitza.com' -Execute -DataDir $script:dataDir).runId
            Invoke-DeployQueueDrain -DataDir $script:dataDir | Should -Be 1
            Should -Invoke -ModuleName PublishToIIS Request-DbRefresh -Times 1 -ParameterFilter {
                $Direct -and $Execute -and $Environment -eq 'devecoesp1' -and $TestEmail -eq 'it@economitza.com' -and $TimeoutSeconds -ge 3600
            }
            $r = Get-DeployResult -RunId $id -DataDir $script:dataDir
            $r.kind | Should -Be 'dbrefresh'
            $r.message | Should -Be 'refrescada'
        }

        It 'POST /api/dbrefresh: solo un booleano JSON de verdad ejecuta, y el dry-run se lanza ya, sin cola ni drenador' {
            Mock -ModuleName PublishToIIS Start-DbRefreshDryRunProcess { }
            $t = 'c' * 64
            $r = Invoke-DeployEndpointRequest -Method POST -Path '/api/dbrefresh' -Token $t -ExpectedToken $t -DataDir $script:dataDir `
                -Body '{"environment":"devecoesp1","testEmail":"it@economitza.com","tables":["A"],"execute":"true"}'
            $r.status | Should -Be 202
            $r.body.kind | Should -Be 'dbrefresh'
            $r.body.execute | Should -BeFalse
            $r.body.lane | Should -Be 'dryrun'
            $r.drainer | Should -Be ''
            @(Get-DeployQueue -DataDir $script:dataDir).Count | Should -Be 0
            (Get-DeployResult -RunId $r.body.runId -DataDir $script:dataDir).status | Should -Be 'running'
            Should -Invoke -ModuleName PublishToIIS Start-DbRefreshDryRunProcess -Times 1 -ParameterFilter {
                ($Arguments -join ' ') -like "*-RunId $($r.body.runId)*" -and ($Arguments -join ' ') -like '*-Tables A*' -and
                ($Arguments -join ' ') -like '*-TestEmail it@economitza.com*'
            }
            $log = Get-DbRefreshDryRunLogPath -RunId $r.body.runId -DataDir $script:dataDir
            New-Item -ItemType Directory -Path (Split-Path $log -Parent) -Force | Out-Null
            Set-Content $log 'plan de tablas'
            (Invoke-DeployEndpointRequest -Method GET -Path '/api/log' -Query @{ runId = $r.body.runId } -Token $t -ExpectedToken $t -DataDir $script:dataDir).text |
                Should -Match 'plan de tablas'
            (Invoke-DeployEndpointRequest -Method POST -Path '/api/dbrefresh' -Token $t -ExpectedToken $t -DataDir $script:dataDir -Body '{}').status | Should -Be 400
            (Invoke-DeployEndpointRequest -Method POST -Path '/api/dbrefresh' -Token $t -ExpectedToken $t -DataDir $script:dataDir -Body '{"environment":"prod"}').status | Should -Be 400
        }

        It 'el script del dry-run remoto deja su resultado y su log aunque el refresco falle (Windows PowerShell 5.1, sin el módulo cargado)' {
            # Es lo que lanza el endpoint en un proceso aparte: solo puede usar lo que el módulo exporta.
            $script = Join-Path $PSScriptRoot '..\tools\Invoke-DbRefreshDryRun.ps1'
            $cmd = "`$env:PSModulePath = [Environment]::GetEnvironmentVariable('PSModulePath','Machine'); & '$script' -RunId 'r-script' -Environment 'prod' -DataDir '$($script:dataDir)'"
            & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $cmd *> $null
            $resultado = Join-Path $script:dataDir 'results\r-script.json'
            Test-Path $resultado | Should -BeTrue
            $r = Get-Content $resultado -Raw | ConvertFrom-Json
            $r.status | Should -Be 'error'
            $r.message | Should -Match 'no permitido'
            Test-Path (Get-DbRefreshDryRunLogPath -RunId 'r-script' -DataDir $script:dataDir) | Should -BeTrue
        }

        It 'Request-DbRefresh sin -Execute se ejecuta al momento: ni cola ni tarea elevada' {
            Mock -ModuleName PublishToIIS Invoke-DbRefreshOrder {
                [pscustomobject]@{ database = 'CCEspana'; dataSource = 'sql1'; sites = @([pscustomobject]@{ environment = 'devecoesp1' }) }
            }
            Mock -ModuleName PublishToIIS Add-DeployQueueItem { }
            Mock -ModuleName PublishToIIS Start-PublishTask { }
            $r = Request-DbRefresh -Environment devecoesp1 -TestEmail 'it@economitza.com' -DataDir $script:dataDir 6>$null
            $r.status | Should -Be 'ok'
            $r.message | Should -Match 'DRY-RUN'
            Should -Invoke -ModuleName PublishToIIS Invoke-DbRefreshOrder -Times 1 -ParameterFilter { -not $Execute }
            Should -Invoke -ModuleName PublishToIIS Add-DeployQueueItem -Times 0
            Should -Invoke -ModuleName PublishToIIS Start-PublishTask -Times 0
        }

        It 'Request-RemoteDbRefresh hace POST a /api/dbrefresh con el cuerpo de la orden' {
            Mock -ModuleName PublishToIIS Invoke-RestMethod { [pscustomobject]@{ runId = 'd1'; position = 1 } }
            (Request-RemoteDbRefresh -Url 'http://ep.test' -Token 't' -Environment devecoesp1 -TestEmail 'it@economitza.com' -Execute -NoWait 6>$null).runId | Should -Be 'd1'
            Should -Invoke -ModuleName PublishToIIS Invoke-RestMethod -Times 1 -ParameterFilter {
                $b = [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json
                $Uri -eq 'http://ep.test/api/dbrefresh' -and $b.environment -eq 'devecoesp1' -and $b.execute -eq $true -and $b.testEmail -eq 'it@economitza.com'
            }
        }
    }
}

Describe 'Carril de refresco, candado por BD e instantánea de las herramientas' {
    BeforeEach {
        $script:root = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_lane_" + [Guid]::NewGuid())
        $script:dataDir = Join-Path $script:root 'data'
        New-Item -ItemType Directory -Path $script:dataDir -Force | Out-Null
        $script:token = 'd' * 64
    }
    AfterEach { Remove-Item $script:root -Recurse -Force -ErrorAction SilentlyContinue }

    Context 'carriles' {
        It 'cada carril tiene su cola, su ranura y sus tareas' {
            $p = Get-Lane -Lane publish -DataDir $script:dataDir
            $d = Get-Lane -Lane dbrefresh -DataDir $script:dataDir
            $p.task | Should -Be 'Publish Local'
            $d.task | Should -Be 'Publish DbRefresh'
            $d.drainer | Should -Be 'Publish DbRefresh Drainer'
            $d.queue | Should -Not -Be $p.queue
            $d.order | Should -Be (Join-Path $script:dataDir 'dbrefresh-order.json')
            $p.order | Should -Be (Join-Path $script:dataDir 'publish-order.json')
        }

        It 'con el carril registrado, el refresco va a su cola y el drenador de publicaciones no lo ve' {
            Mock -ModuleName PublishToIIS Get-DbRefreshLane { 'dbrefresh' }
            Mock -ModuleName PublishToIIS Request-Publish { [pscustomobject]@{ status = 'ok'; message = 'pub' } }
            Mock -ModuleName PublishToIIS Request-DbRefresh { [pscustomobject]@{ status = 'ok'; message = 'refrescada' } }
            $ref = Add-DeployQueueItem -Kind dbrefresh -Environment devecoesp1 -TestEmail 'it@economitza.com' -DataDir $script:dataDir
            $pub = Add-DeployQueueItem -Environment devecoesp1 -Branch main -Execute -DataDir $script:dataDir
            $ref.lane | Should -Be 'dbrefresh'
            $ref.path | Should -BeLike "$((Get-Lane -Lane dbrefresh -DataDir $script:dataDir).queue)*"
            $q = @(Get-DeployQueue -DataDir $script:dataDir)
            @($q | ForEach-Object { "$($_.lane)/$($_.position)" }) | Should -Be @('publish/1', 'dbrefresh/1')
            (Get-DeployResult -RunId $ref.runId -DataDir $script:dataDir).status | Should -Be 'queued'

            Invoke-DeployQueueDrain -DataDir $script:dataDir | Should -Be 1
            Should -Invoke -ModuleName PublishToIIS Request-DbRefresh -Times 0
            Invoke-DeployQueueDrain -DataDir $script:dataDir -Lane dbrefresh | Should -Be 1
            Should -Invoke -ModuleName PublishToIIS Request-DbRefresh -Times 1 -ParameterFilter {
                $Direct -and $Lane -eq 'dbrefresh' -and $TaskName -eq 'Publish DbRefresh'
            }
            (Get-DeployResult -RunId $pub.runId -DataDir $script:dataDir).status | Should -Be 'ok'
        }

        It 'sin el carril registrado, el refresco sigue yendo por la cola de publicaciones' {
            Mock -ModuleName PublishToIIS Get-DbRefreshLane { 'publish' }
            (Add-DeployQueueItem -Kind dbrefresh -Environment devecoesp1 -TestEmail 'it@economitza.com' -DataDir $script:dataDir).lane |
                Should -Be 'publish'
        }

        It 'el carril de refresco no admite publicaciones' {
            { Add-DeployQueueItem -Environment devecoesp1 -Branch main -Lane dbrefresh -DataDir $script:dataDir } | Should -Throw '*solo admite*'
        }

        It 'POST /api/dbrefresh devuelve el drenador de su carril para que el listener lo despierte, y /api/log lee su transcript' {
            Mock -ModuleName PublishToIIS Get-DbRefreshLane { 'dbrefresh' }
            $r = Invoke-DeployEndpointRequest -Method POST -Path '/api/dbrefresh' -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir `
                -Body '{"environment":"devecoesp1","testEmail":"it@economitza.com","execute":true}'
            $r.status | Should -Be 202
            $r.drainer | Should -Be 'Publish DbRefresh Drainer'
            $r.body.lane | Should -Be 'dbrefresh'
            Set-Content (Join-Path $script:dataDir 'dbrefresh-order.log') 'transcript del refresco'
            Set-Content (Join-Path $script:dataDir 'publish-order.log') 'transcript de la publicacion'
            (Invoke-DeployEndpointRequest -Method GET -Path '/api/log' -Query @{ lane = 'dbrefresh' } -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir).text |
                Should -Match 'refresco'
            (Invoke-DeployEndpointRequest -Method GET -Path '/api/log' -Token $script:token -ExpectedToken $script:token -DataDir $script:dataDir).text |
                Should -Match 'publicacion'
        }

        It 'al arrancar el listener despierta el drenador de cada carril que tenga órdenes' {
            Mock -ModuleName PublishToIIS Get-DbRefreshLane { 'dbrefresh' }
            Mock -ModuleName PublishToIIS Start-PublishTask { }
            Add-DeployQueueItem -Kind dbrefresh -Environment devecoesp1 -DataDir $script:dataDir | Out-Null
            InModuleScope PublishToIIS -Parameters @{ d = $script:dataDir } { param($d) Resume-StrandedQueue -DataDir $d | Should -BeTrue }
            Should -Invoke -ModuleName PublishToIIS Start-PublishTask -Times 1 -ParameterFilter { $TaskName -eq 'Publish DbRefresh Drainer' }
            Should -Invoke -ModuleName PublishToIIS Start-PublishTask -Times 0 -ParameterFilter { $TaskName -eq 'Publish Queue Drainer' }
        }
    }

    Context 'candado por BD' {
        It 'con el candado puesto no entra otro refresco de la misma BD, y un candado de un proceso muerto está libre' {
            InModuleScope PublishToIIS -Parameters @{ d = $script:dataDir; k = '(LOCAL)\|CCESPANA' } {
                param($d, $k)
                Enter-DbRefreshLock -Key $k -RunId 'r1' -Database CCEspana -DataDir $d | Out-Null
                (Get-DbRefreshLock -Key $k -DataDir $d).runId | Should -Be 'r1'
                { Enter-DbRefreshLock -Key $k -RunId 'r2' -Database CCEspana -DataDir $d } | Should -Throw '*ya se está refrescando*'
                Exit-DbRefreshLock -Key $k -DataDir $d
                Get-DbRefreshLock -Key $k -DataDir $d | Should -BeNullOrEmpty
                # PID que no existe: el candado de un refresco muerto no bloquea
                '{"key":"x","runId":"viejo","pid":999999}' | Set-Content (Get-DbRefreshLockPath -Key $k -DataDir $d)
                Get-DbRefreshLock -Key $k -DataDir $d | Should -BeNullOrEmpty
            }
        }

        It 'una publicación deja parado el pool si su BD se está refrescando, y lo arranca si no' {
            $site = Join-Path $script:root 'site'
            New-Item -ItemType Directory -Path $site | Out-Null
            '<configuration><connectionStrings><add name="centralcompresConnectionString" connectionString="Data Source=localhost;Initial Catalog=CCEspana;Integrated Security=True" /></connectionStrings></configuration>' |
                Set-Content (Join-Path $site 'Web.config')
            Mock -ModuleName PublishToIIS Start-IISAppPool { }
            InModuleScope PublishToIIS -Parameters @{ d = $script:dataDir; s = $site } {
                param($d, $s)
                $key = (Get-SiteSqlTarget -WebConfigPath (Join-Path $s 'Web.config')).key
                Enter-DbRefreshLock -Key $key -RunId 'r1' -Database CCEspana -DataDir $d | Out-Null
                Start-SitePoolUnlessRefreshing -Destination $s -AppPoolName 'pool1' -DataDir $d 6>$null | Should -BeFalse
                Exit-DbRefreshLock -Key $key -DataDir $d
                Start-SitePoolUnlessRefreshing -Destination $s -AppPoolName 'pool1' -DataDir $d | Should -BeTrue
            }
            Should -Invoke -ModuleName PublishToIIS Start-IISAppPool -Times 1 -ParameterFilter { $Name -eq 'pool1' }
        }
    }

    Context 'instantánea de las herramientas' {
        BeforeEach {
            $script:repo = Join-Path $script:root 'repo'
            New-Item -ItemType Directory -Path (Join-Path $script:repo 'tools\db-refresh'), (Join-Path $script:repo 'docs'), (Join-Path $script:repo 'Scheduling\tools') -Force | Out-Null
            '{"sanitizeSqlFile":"docs/sanitize-test-db.sql","alignSqlFile":"Scheduling/tools/alinear.sql","testPasswordEnvFile":"tests/test.env"}' |
                Set-Content (Join-Path $script:repo 'tools\db-refresh\config.json')
            'exit 0' | Set-Content (Join-Path $script:repo 'tools\db-refresh\Sync-TestDatabase.ps1')
            'SANEADO $(TestEmail)' | Set-Content (Join-Path $script:repo 'docs\sanitize-test-db.sql')
            'ALINEADO' | Set-Content (Join-Path $script:repo 'Scheduling\tools\alinear.sql')
            'NO VIAJA' | Set-Content (Join-Path $script:repo 'docs\otro.sql')
            & git -C $script:repo init -q
            & git -C $script:repo add -A
            & git -C $script:repo -c user.name=t -c user.email=t@t commit -q -m inicial
            # Fuera de git, como en el servidor
            '{"server":"1.2.3.4"}' | Set-Content (Join-Path $script:repo 'tools\db-refresh\replica.connection.json')
        }

        It 'saca del commit las herramientas y los .sql que declara su config, y copia del árbol lo que no está en git' {
            # Un cambio sin commitear (una publicación a medio checkout) no entra en la copia
            'CAMBIADO A MEDIAS' | Set-Content (Join-Path $script:repo 'docs\sanitize-test-db.sql')
            $c = New-DbRefreshSnapshot -Repo $script:repo -Destination (Join-Path $script:root 'copia')
            $c.commit | Should -Match '^[0-9a-f]{40}$'
            Test-Path $c.script | Should -BeTrue
            (Get-Content (Join-Path $c.root 'docs\sanitize-test-db.sql') -Raw) | Should -Match 'SANEADO'
            Test-Path (Join-Path $c.root 'Scheduling\tools\alinear.sql') | Should -BeTrue
            Test-Path (Join-Path $c.root 'docs\otro.sql') | Should -BeFalse
            Test-Path (Join-Path $c.root 'tools\db-refresh\replica.connection.json') | Should -BeTrue
        }

        It 'lleva el modelo de la web, que la fase de IDENTITY lee, si el commit lo trae' {
            New-Item -ItemType Directory -Path (Join-Path $script:repo 'CentralCompres\Models\Model') -Force | Out-Null
            '<Database />' | Set-Content (Join-Path $script:repo 'CentralCompres\Models\Model\DCModel.dbml')
            'class X {}' | Set-Content (Join-Path $script:repo 'CentralCompres\Models\Entidad.cs')
            & git -C $script:repo add -A
            & git -C $script:repo -c user.name=t -c user.email=t@t commit -q -m modelo
            $c = New-DbRefreshSnapshot -Repo $script:repo -Destination (Join-Path $script:root 'copia')
            Test-Path (Join-Path $c.root 'CentralCompres\Models\Model\DCModel.dbml') | Should -BeTrue
            Test-Path (Join-Path $c.root 'CentralCompres\Models\Entidad.cs') | Should -BeTrue
        }

        It 'sin modelo en el commit la copia se hace igual' {
            $c = New-DbRefreshSnapshot -Repo $script:repo -Destination (Join-Path $script:root 'copia')
            Test-Path $c.script | Should -BeTrue
            Test-Path (Join-Path $c.root 'CentralCompres') | Should -BeFalse
        }

        It 'sin la sanitización en el commit no hay copia' {
            & git -C $script:repo rm -q docs/sanitize-test-db.sql
            & git -C $script:repo -c user.name=t -c user.email=t@t commit -q -m sin-sanitizar
            { New-DbRefreshSnapshot -Repo $script:repo -Destination (Join-Path $script:root 'copia') } | Should -Throw '*sanitización*'
        }
    }

    Context 'fallar rápido' {
        It 'si la tarea no recoge la orden, se vuelve a disparar una vez y después se abandona' {
            Mock -ModuleName PublishToIIS Start-PublishTask { }
            Mock -ModuleName PublishToIIS Wait-ScheduledTaskIdle { }
            $orden = Join-Path $script:dataDir 'publish-order.json'
            '{"runId":"r-colgada"}' | Set-Content $orden
            { Wait-PublishResult -DataDir $script:dataDir -RunId 'r-colgada' -OrderPath $orden -TaskName 'Publish Local' `
                -ConsumeTimeoutSeconds 1 -TimeoutSeconds 30 -PollSeconds 1 -Quiet 6>$null } | Should -Throw '*no ha recogido la orden*'
            Should -Invoke -ModuleName PublishToIIS Start-PublishTask -Times 1 -ParameterFilter { $TaskName -eq 'Publish Local' }
        }

        It 'una orden recogida no dispara nada y espera su resultado' {
            Mock -ModuleName PublishToIIS Start-PublishTask { }
            $orden = Join-Path $script:dataDir 'publish-order.json'
            Set-Content "$orden.consumed" '{"runId":"r-ok"}'
            '{"status":"ok","runId":"r-ok"}' | Set-Content (Join-Path $script:dataDir 'publish-order.result.json')
            (Wait-PublishResult -DataDir $script:dataDir -RunId 'r-ok' -OrderPath $orden -TaskName 'Publish Local' -ConsumeTimeoutSeconds 1 -Quiet).status |
                Should -Be 'ok'
            Should -Invoke -ModuleName PublishToIIS Start-PublishTask -Times 0
        }
    }
}

Describe 'Get-SiteDeployInfo' {
    It 'devuelve null si el site no tiene sello' {
        Get-SiteDeployInfo -Destination $TestDrive | Should -BeNullOrEmpty
    }

    It 'lee el sello aunque venga con BOM (lo escribe Set-Content -Encoding UTF8 en 5.1)' {
        $site = Join-Path $TestDrive 'site-bom'
        New-Item -ItemType Directory -Force -Path $site | Out-Null
        [pscustomobject]@{ branch = 'main_SI-1'; commitFull = 'abc123' } |
            ConvertTo-Json | Set-Content (Join-Path $site 'deploy-info.json') -Encoding UTF8

        $info = Get-SiteDeployInfo -Destination $site
        $info.branch | Should -Be 'main_SI-1'
        $info.commitFull | Should -Be 'abc123'
    }

    It 'devuelve null si el sello esta corrupto, sin lanzar' {
        $site = Join-Path $TestDrive 'site-roto'
        New-Item -ItemType Directory -Force -Path $site | Out-Null
        Set-Content (Join-Path $site 'deploy-info.json') -Value '{ esto no es json' -Encoding UTF8
        Get-SiteDeployInfo -Destination $site | Should -BeNullOrEmpty
    }
}

Describe 'Resolve-HotfixPlan' {
    It 'una vista se copia y no recicla el AppDomain' {
        $plan = Resolve-HotfixPlan -Path @('CentralCompres/Views/Home/Index.cshtml') -ProjectPrefix 'CentralCompres'
        $plan.copy | Should -Be 'Views/Home/Index.cshtml'
        $plan.needsBuild | Should -BeFalse
        $plan.recycles | Should -BeFalse
    }

    It 'un .cs exige compilar y recicla' {
        $plan = Resolve-HotfixPlan -Path @('CentralCompres/Controllers/HomeController.cs') -ProjectPrefix 'CentralCompres'
        $plan.build | Should -Be 'Controllers/HomeController.cs'
        $plan.copy | Should -BeNullOrEmpty
        $plan.needsBuild | Should -BeTrue
        $plan.recycles | Should -BeTrue
    }

    It 'la configuracion del entorno queda excluida, nunca viaja en un hotfix' {
        $plan = Resolve-HotfixPlan -ProjectPrefix 'CentralCompres' -Path @(
            'CentralCompres/Web.config', 'CentralCompres/connections.config', 'CentralCompres/log4net.config')
        $plan.config.Count | Should -Be 3
        $plan.copy | Should -BeNullOrEmpty
        $plan.build | Should -BeNullOrEmpty
    }

    It 'el Web.config de Views SI viaja: es routing MVC, no configuracion de entorno' {
        $plan = Resolve-HotfixPlan -Path @('CentralCompres/Views/Web.config') -ProjectPrefix 'CentralCompres'
        $plan.copy | Should -Be 'Views/Web.config'
        $plan.config | Should -BeNullOrEmpty
    }

    It 'lo que queda fuera del proyecto web no va al site' {
        $plan = Resolve-HotfixPlan -ProjectPrefix 'CentralCompres' -Path @(
            'tests/e2e/tests/favoritos.spec.ts', 'docs/70-development/checkpoint-revision.md')
        $plan.outside.Count | Should -Be 2
        $plan.copy | Should -BeNullOrEmpty
        $plan.unknown | Should -BeNullOrEmpty
    }

    It 'lo que vive en el proyecto pero no tiene destino en el site se lista y no bloquea' {
        $plan = Resolve-HotfixPlan -ProjectPrefix 'CentralCompres' -Path @(
            'CentralCompres/CHANGELOG.md', 'CentralCompres/Scheduling/tools/carga.py',
            'CentralCompres/scripts/alta-tabla.sql')
        @($plan.ignored).Count | Should -Be 3
        $plan.unknown | Should -BeNullOrEmpty
        $plan.copy | Should -BeNullOrEmpty
    }

    It 'un .dbml genera codigo: lo que llega al site es el ensamblado' {
        $plan = Resolve-HotfixPlan -Path @('CentralCompres/Models/Model/DCModel.dbml') -ProjectPrefix 'CentralCompres'
        $plan.build | Should -Be 'Models/Model/DCModel.dbml'
        $plan.unknown | Should -BeNullOrEmpty
    }

    It 'un .resx de App_GlobalResources se compila Y se copia: el site sirve los dos' {
        $plan = Resolve-HotfixPlan -ProjectPrefix 'CentralCompres' -Path @(
            'CentralCompres/App_GlobalResources/Featured_Partner/Res.es-ES.resx')
        $plan.build | Should -Be 'App_GlobalResources/Featured_Partner/Res.es-ES.resx'
        $plan.copy | Should -Be 'App_GlobalResources/Featured_Partner/Res.es-ES.resx'
    }

    It 'el Designer.cs de App_GlobalResources no se copia: es codigo fuente' {
        $plan = Resolve-HotfixPlan -ProjectPrefix 'CentralCompres' -Path @(
            'CentralCompres/App_GlobalResources/Featured_Partner/Res.Designer.cs')
        $plan.build | Should -Be 'App_GlobalResources/Featured_Partner/Res.Designer.cs'
        $plan.copy | Should -BeNullOrEmpty
    }

    It 'un .resx normal solo se compila' {
        $plan = Resolve-HotfixPlan -Path @('CentralCompres/Resources/Model.resx') -ProjectPrefix 'CentralCompres'
        $plan.build | Should -Be 'Resources/Model.resx'
        $plan.copy | Should -BeNullOrEmpty
    }

    It 'un fichero sin regla conocida cae en unknown y no se da por aplicado' {
        $plan = Resolve-HotfixPlan -Path @('CentralCompres/Datos/tarifas.dat') -ProjectPrefix 'CentralCompres'
        $plan.unknown | Should -Be 'Datos/tarifas.dat'
        $plan.copy | Should -BeNullOrEmpty
    }

    It 'bin y Global.asax se copian pero avisan de que reciclan' {
        $plan = Resolve-HotfixPlan -Path @('CentralCompres/Global.asax') -ProjectPrefix 'CentralCompres'
        $plan.copy | Should -Be 'Global.asax'
        $plan.needsBuild | Should -BeFalse
        $plan.recycles | Should -BeTrue
    }

    It 'un borrado copiable va a removed; uno compilable lo resuelve el build' {
        $plan = Resolve-HotfixPlan -ProjectPrefix 'CentralCompres' -Removed @(
            'CentralCompres/Views/Viejo.cshtml', 'CentralCompres/Models/Viejo.cs')
        $plan.removed | Should -Be 'Views/Viejo.cshtml'
        $plan.build | Should -Be 'Models/Viejo.cs'
        $plan.copy | Should -BeNullOrEmpty
    }

    It 'packages.config exige build (es el restore de NuGet)' {
        $plan = Resolve-HotfixPlan -Path @('CentralCompres/packages.config') -ProjectPrefix 'CentralCompres'
        $plan.build | Should -Be 'packages.config'
    }

    It 'acepta separadores de Windows y no repite ficheros' {
        $plan = Resolve-HotfixPlan -ProjectPrefix 'CentralCompres' -Path @(
            'CentralCompres\Scripts\ec-search-select.js', 'CentralCompres/Scripts/ec-search-select.js')
        @($plan.copy).Count | Should -Be 1
        $plan.copy | Should -Be 'Scripts/ec-search-select.js'
    }

    It 'sin prefijo el proyecto es la raiz del repo' {
        $plan = Resolve-HotfixPlan -Path @('Views/Home/Index.cshtml')
        $plan.copy | Should -Be 'Views/Home/Index.cshtml'
    }

    It 'un delta vacio no exige nada ni recicla' {
        $plan = Resolve-HotfixPlan -Path @() -ProjectPrefix 'CentralCompres'
        $plan.copy | Should -BeNullOrEmpty
        $plan.needsBuild | Should -BeFalse
        $plan.recycles | Should -BeFalse
    }
}

Describe 'Get-HotfixDelta' {
    BeforeAll {
        function New-RepoDePrueba {
            param([string]$Path)
            New-Item -ItemType Directory -Force -Path $Path | Out-Null
            & git -C $Path init -q
            & git -C $Path config user.email 'test@economitza.com'
            & git -C $Path config user.name 'Test'
            New-Item -ItemType Directory -Force -Path (Join-Path $Path 'Web\Views') | Out-Null
            Set-Content (Join-Path $Path 'Web\Views\Index.cshtml') -Value 'v1'
            Set-Content (Join-Path $Path 'Web\Prog.cs') -Value 'class A {}'
            & git -C $Path add -A
            & git -C $Path commit -q -m 'base'
            ("$(& git -C $Path rev-parse HEAD)").Trim()
        }
    }

    It 've los cambios sin commitear: es lo que permite iterar sin commits de prueba' {
        $repo = Join-Path $TestDrive 'repo-sucio'
        $base = New-RepoDePrueba -Path $repo
        Set-Content (Join-Path $repo 'Web\Views\Index.cshtml') -Value 'v2'

        $delta = Get-HotfixDelta -Repo $repo -BaseCommit $base
        $delta.changed | Should -Contain 'Web/Views/Index.cshtml'
        $delta.dirty | Should -BeTrue
        $delta.baseIsAncestor | Should -BeTrue
    }

    It 'incluye los ficheros nuevos sin trackear' {
        $repo = Join-Path $TestDrive 'repo-nuevo'
        $base = New-RepoDePrueba -Path $repo
        Set-Content (Join-Path $repo 'Web\Views\Nuevo.cshtml') -Value 'nuevo'

        (Get-HotfixDelta -Repo $repo -BaseCommit $base).changed | Should -Contain 'Web/Views/Nuevo.cshtml'
    }

    It 'separa los borrados de los cambios' {
        $repo = Join-Path $TestDrive 'repo-borrado'
        $base = New-RepoDePrueba -Path $repo
        Remove-Item (Join-Path $repo 'Web\Views\Index.cshtml')

        $delta = Get-HotfixDelta -Repo $repo -BaseCommit $base
        $delta.removed | Should -Contain 'Web/Views/Index.cshtml'
        $delta.changed | Should -Not -Contain 'Web/Views/Index.cshtml'
    }

    It 'con -Committed ignora lo que no esta commiteado' {
        $repo = Join-Path $TestDrive 'repo-committed'
        $base = New-RepoDePrueba -Path $repo
        Set-Content (Join-Path $repo 'Web\Views\Index.cshtml') -Value 'v2'

        (Get-HotfixDelta -Repo $repo -BaseCommit $base -Committed).changed | Should -BeNullOrEmpty
    }

    It 'sin cambios devuelve un delta vacio' {
        $repo = Join-Path $TestDrive 'repo-limpio'
        $base = New-RepoDePrueba -Path $repo

        $delta = Get-HotfixDelta -Repo $repo -BaseCommit $base
        $delta.changed | Should -BeNullOrEmpty
        $delta.removed | Should -BeNullOrEmpty
        $delta.dirty | Should -BeFalse
    }

    It 'si el commit publicado no existe en el repo, lo dice en vez de calcular un delta falso' {
        $repo = Join-Path $TestDrive 'repo-sinbase'
        New-RepoDePrueba -Path $repo | Out-Null
        { Get-HotfixDelta -Repo $repo -BaseCommit '0123456789abcdef0123456789abcdef01234567' } |
            Should -Throw '*no existe*'
    }

    It 'detecta que el origen ha divergido del commit publicado' {
        $repo = Join-Path $TestDrive 'repo-divergido'
        $base = New-RepoDePrueba -Path $repo
        Set-Content (Join-Path $repo 'Web\Views\Index.cshtml') -Value 'v2'
        & git -C $repo add -A
        & git -C $repo commit -q -m 'v2'
        & git -C $repo checkout -q -B otra $base
        Set-Content (Join-Path $repo 'Web\Views\Index.cshtml') -Value 'v3'
        & git -C $repo add -A
        & git -C $repo commit -q -m 'v3'
        $otro = ("$(& git -C $repo rev-parse HEAD)").Trim()
        & git -C $repo checkout -q -B tercera $base
        & git -C $repo commit -q --allow-empty -m 'tercera'

        (Get-HotfixDelta -Repo $repo -BaseCommit $otro).baseIsAncestor | Should -BeFalse
    }
}

BeforeAll {
    function New-EntornoHotfix {
        <#  Monta un repo con un proyecto web, un site "publicado" a partir de el y el
            fichero de entorno ad hoc que los une. #>
        param([string]$Raiz)

        $repo = Join-Path $Raiz 'repo'
        $proyecto = Join-Path $repo 'Web'
        $site = Join-Path $Raiz 'site'
        New-Item -ItemType Directory -Force -Path (Join-Path $proyecto 'Views') | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $proyecto 'Scripts') | Out-Null
        Set-Content (Join-Path $proyecto 'Views\Index.cshtml') -Value 'v1'
        Set-Content (Join-Path $proyecto 'Scripts\app.js') -Value 'js1'
        Set-Content (Join-Path $proyecto 'Controllers.cs') -Value 'class A {}'
        Set-Content (Join-Path $proyecto 'Web.config') -Value '<configuration />'
        Set-Content (Join-Path $repo '.gitignore') -Value "bin/`nobj/"

        & git -C $repo init -q
        & git -C $repo config user.email 'test@economitza.com'
        & git -C $repo config user.name 'Test'
        & git -C $repo add -A
        & git -C $repo commit -q -m 'base'
        $base = ("$(& git -C $repo rev-parse HEAD)").Trim()
        $rama = ("$(& git -C $repo rev-parse --abbrev-ref HEAD)").Trim()

        # El "site publicado": el arbol del proyecto mas su sello
        New-Item -ItemType Directory -Force -Path $site | Out-Null
        Copy-Item (Join-Path $proyecto '*') $site -Recurse -Force
        [pscustomobject]@{
            branch = $rama; commit = $base.Substring(0, 9); commitFull = $base
            publishDate = (Get-Date).ToString('o'); environment = 'wt-hotfix-test'
        } | ConvertTo-Json | Set-Content (Join-Path $site 'deploy-info.json') -Encoding UTF8

        $envFile = Join-Path $Raiz '.publish-env.json'
        [pscustomobject]@{ name = 'wt-hotfix-test'; origin = $proyecto; destination = $site } |
            ConvertTo-Json | Set-Content $envFile -Encoding UTF8

        [pscustomobject]@{ repo = $repo; project = $proyecto; site = $site; envFile = $envFile; base = $base; branch = $rama }
    }
}

Describe 'Update-DeployInfoHotfix' {
    BeforeEach {
        $script:site = Join-Path $TestDrive ('sello-' + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Force -Path $script:site | Out-Null
        [pscustomobject]@{ branch = 'main_SI-1'; commit = 'abc123456'; commitFull = 'abc123456def' } |
            ConvertTo-Json | Set-Content (Join-Path $script:site 'deploy-info.json') -Encoding UTF8
    }

    It 'marca el site como sucio y guarda lo aplicado' {
        Update-DeployInfoHotfix -Destination $script:site -Entry ([pscustomobject]@{ files = @('Views/A.cshtml'); views = 1 }) | Out-Null

        $info = Get-SiteDeployInfo -Destination $script:site
        $info.dirty | Should -BeTrue
        @($info.hotfix).Count | Should -Be 1
        $info.hotfix[0].files | Should -Be 'Views/A.cshtml'
    }

    It 'no toca branch ni commit: el sello no miente sobre lo que publico el swap' {
        Update-DeployInfoHotfix -Destination $script:site -Entry ([pscustomobject]@{ files = @('Views/A.cshtml') }) | Out-Null

        $info = Get-SiteDeployInfo -Destination $script:site
        $info.branch | Should -Be 'main_SI-1'
        $info.commitFull | Should -Be 'abc123456def'
    }

    It 'acumula hotfixes sucesivos' {
        Update-DeployInfoHotfix -Destination $script:site -Entry ([pscustomobject]@{ files = @('a') }) | Out-Null
        Update-DeployInfoHotfix -Destination $script:site -Entry ([pscustomobject]@{ files = @('b') }) | Out-Null

        @((Get-SiteDeployInfo -Destination $script:site).hotfix).Count | Should -Be 2
    }

    It 'al quitar el ultimo hotfix el site deja de estar sucio' {
        Update-DeployInfoHotfix -Destination $script:site -Entry ([pscustomobject]@{ files = @('a') }) | Out-Null
        Update-DeployInfoHotfix -Destination $script:site -RemoveLast | Out-Null

        $info = Get-SiteDeployInfo -Destination $script:site
        $info.dirty | Should -BeFalse
        @($info.hotfix).Count | Should -Be 0
    }
}

Describe 'Restore-HotfixFiles' {
    It 'repone lo sustituido y borra lo que el hotfix anadio' {
        $site = Join-Path $TestDrive 'site-restore'
        $backup = Join-Path $TestDrive 'backup-restore'
        New-Item -ItemType Directory -Force -Path (Join-Path $site 'Views') | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $backup 'Views') | Out-Null
        Set-Content (Join-Path $backup 'Views\Vieja.cshtml') -Value 'original'
        Set-Content (Join-Path $site 'Views\Vieja.cshtml') -Value 'parcheada'
        Set-Content (Join-Path $site 'Views\Nueva.cshtml') -Value 'anadida'

        $n = Restore-HotfixFiles -Destination $site -BackupDir $backup -Files @(
            [pscustomobject]@{ rel = 'Views/Vieja.cshtml'; existed = $true },
            [pscustomobject]@{ rel = 'Views/Nueva.cshtml'; existed = $false })

        $n | Should -Be 2
        (Get-Content (Join-Path $site 'Views\Vieja.cshtml') -Raw).Trim() | Should -Be 'original'
        Test-Path (Join-Path $site 'Views\Nueva.cshtml') | Should -BeFalse
    }
}

Describe 'Invoke-Hotfix' {
    BeforeEach {
        $script:e = New-EntornoHotfix -Raiz (Join-Path $TestDrive ([Guid]::NewGuid().ToString('N')))
    }

    It 'en dry-run ensena el plan y no toca el site' {
        Set-Content (Join-Path $script:e.project 'Views\Index.cshtml') -Value 'v2'

        $r = Invoke-Hotfix -EnvironmentFile $script:e.envFile

        $r.status | Should -Be 'plan'
        $r.toCopy | Should -Be 'Views/Index.cshtml'
        (Get-Content (Join-Path $script:e.site 'Views\Index.cshtml') -Raw).Trim() | Should -Be 'v1'
    }

    It 'aplica la vista al site vivo y guarda copia de lo sustituido' {
        Set-Content (Join-Path $script:e.project 'Views\Index.cshtml') -Value 'v2'

        $r = Invoke-Hotfix -EnvironmentFile $script:e.envFile -Execute -SkipWarmup

        $r.status | Should -Be 'ok'
        (Get-Content (Join-Path $script:e.site 'Views\Index.cshtml') -Raw).Trim() | Should -Be 'v2'
        (Get-Content (Join-Path $r.backup 'Views\Index.cshtml') -Raw).Trim() | Should -Be 'v1'
        Test-Path (Join-Path $r.backup 'hotfix-manifest.json') | Should -BeTrue
    }

    It 'una vista sola no recicla el AppDomain' {
        Set-Content (Join-Path $script:e.project 'Views\Index.cshtml') -Value 'v2'
        (Invoke-Hotfix -EnvironmentFile $script:e.envFile).recycles | Should -BeFalse
    }

    It 'deja el sello marcado como sucio, con el parche declarado' {
        Set-Content (Join-Path $script:e.project 'Scripts\app.js') -Value 'js2'
        Invoke-Hotfix -EnvironmentFile $script:e.envFile -Execute -SkipWarmup | Out-Null

        $info = Get-SiteDeployInfo -Destination $script:e.site
        $info.dirty | Should -BeTrue
        $info.hotfix[0].files | Should -Be 'Scripts/app.js'
        $info.commitFull | Should -Be $script:e.base
    }

    It 'un cambio que exige compilar bloquea en vez de dejar el site a medias' {
        Set-Content (Join-Path $script:e.project 'Controllers.cs') -Value 'class A { int x; }'

        $r = Invoke-Hotfix -EnvironmentFile $script:e.envFile
        $r.status | Should -Be 'blocked'
        $r.blocked -join ' ' | Should -BeLike '*compilados*'
        { Invoke-Hotfix -EnvironmentFile $script:e.envFile -Execute } | Should -Throw '*no puede aplicarse entero*'
    }

    It 'la configuracion del entorno no viaja aunque haya cambiado' {
        Set-Content (Join-Path $script:e.project 'Web.config') -Value '<configuration><!-- otra --></configuration>'

        $r = Invoke-Hotfix -EnvironmentFile $script:e.envFile -Execute -SkipWarmup
        $r.status | Should -Be 'nochange'
        (Get-Content (Join-Path $script:e.site 'Web.config') -Raw) | Should -Not -BeLike '*otra*'
    }

    It 'si no hay nada distinto lo dice y no recicla nada' {
        (Invoke-Hotfix -EnvironmentFile $script:e.envFile -Execute -SkipWarmup).status | Should -Be 'nochange'
    }

    It 'descarta los ficheros identicos aunque git los de por cambiados' {
        # Tocar y devolver al contenido original: git lo ve modificado, el site no.
        Set-Content (Join-Path $script:e.project 'Views\Index.cshtml') -Value 'v2'
        & git -C $script:e.repo add -A
        & git -C $script:e.repo commit -q -m 'v2'
        Copy-Item (Join-Path $script:e.project 'Views\Index.cshtml') (Join-Path $script:e.site 'Views\Index.cshtml') -Force

        $r = Invoke-Hotfix -EnvironmentFile $script:e.envFile
        $r.unchanged | Should -Be 'Views/Index.cshtml'
        $r.toCopy | Should -BeNullOrEmpty
    }

    It 'no borra del site por defecto; con -IncludeRemovals si' {
        Remove-Item (Join-Path $script:e.project 'Scripts\app.js')

        $r = Invoke-Hotfix -EnvironmentFile $script:e.envFile -Execute -SkipWarmup
        Test-Path (Join-Path $script:e.site 'Scripts\app.js') | Should -BeTrue

        $r2 = Invoke-Hotfix -EnvironmentFile $script:e.envFile -Execute -SkipWarmup -IncludeRemovals
        $r2.removed | Should -Be 'Scripts/app.js'
        Test-Path (Join-Path $script:e.site 'Scripts\app.js') | Should -BeFalse
    }

    It 'se niega a parchear un site que sirve otra rama' {
        Set-Content (Join-Path $script:e.project 'Views\Index.cshtml') -Value 'v2'
        $info = Get-SiteDeployInfo -Destination $script:e.site
        $info.branch = 'main_OTRA'
        $info | ConvertTo-Json | Set-Content (Join-Path $script:e.site 'deploy-info.json') -Encoding UTF8

        { Invoke-Hotfix -EnvironmentFile $script:e.envFile } | Should -Throw '*no cambia de rama*'
    }

    It 'sin sello no hay hotfix: no se puede saber contra que calcular el delta' {
        Remove-Item (Join-Path $script:e.site 'deploy-info.json')
        { Invoke-Hotfix -EnvironmentFile $script:e.envFile } | Should -Throw '*no tiene sello*'
    }

    It 'dos hotfixes seguidos parten siempre del commit publicado' {
        Set-Content (Join-Path $script:e.project 'Views\Index.cshtml') -Value 'v2'
        Invoke-Hotfix -EnvironmentFile $script:e.envFile -Execute -SkipWarmup | Out-Null
        Set-Content (Join-Path $script:e.project 'Scripts\app.js') -Value 'js2'
        $r = Invoke-Hotfix -EnvironmentFile $script:e.envFile -Execute -SkipWarmup

        # La vista del primer hotfix ya esta identica en el site: se descarta sola.
        $r.applied | Should -Be 'Scripts/app.js'
        $r.unchanged | Should -Be 'Views/Index.cshtml'
        @((Get-SiteDeployInfo -Destination $script:e.site).hotfix).Count | Should -Be 2
    }
}

Describe 'Undo-Hotfix' {
    BeforeEach {
        $script:e = New-EntornoHotfix -Raiz (Join-Path $TestDrive ([Guid]::NewGuid().ToString('N')))
    }

    It 'repone el contenido anterior y limpia el sello' {
        Set-Content (Join-Path $script:e.project 'Views\Index.cshtml') -Value 'v2'
        Invoke-Hotfix -EnvironmentFile $script:e.envFile -Execute -SkipWarmup | Out-Null

        $r = Undo-Hotfix -EnvironmentFile $script:e.envFile -Execute -SkipWarmup

        $r.status | Should -Be 'ok'
        (Get-Content (Join-Path $script:e.site 'Views\Index.cshtml') -Raw).Trim() | Should -Be 'v1'
        (Get-SiteDeployInfo -Destination $script:e.site).dirty | Should -BeFalse
    }

    It 'borra del site los ficheros que el hotfix habia anadido' {
        Set-Content (Join-Path $script:e.project 'Views\Nueva.cshtml') -Value 'nueva'
        Invoke-Hotfix -EnvironmentFile $script:e.envFile -Execute -SkipWarmup | Out-Null
        Test-Path (Join-Path $script:e.site 'Views\Nueva.cshtml') | Should -BeTrue

        Undo-Hotfix -EnvironmentFile $script:e.envFile -Execute -SkipWarmup | Out-Null
        Test-Path (Join-Path $script:e.site 'Views\Nueva.cshtml') | Should -BeFalse
    }

    It 'en dry-run no toca nada' {
        Set-Content (Join-Path $script:e.project 'Views\Index.cshtml') -Value 'v2'
        Invoke-Hotfix -EnvironmentFile $script:e.envFile -Execute -SkipWarmup | Out-Null

        (Undo-Hotfix -EnvironmentFile $script:e.envFile).status | Should -Be 'plan'
        (Get-Content (Join-Path $script:e.site 'Views\Index.cshtml') -Raw).Trim() | Should -Be 'v2'
    }

    It 'sin hotfixes previos avisa en vez de fingir que ha hecho algo' {
        { Undo-Hotfix -EnvironmentFile $script:e.envFile -Execute } | Should -Throw '*No hay hotfixes*'
    }
}

Describe 'Get-HotfixBinDelta' {
    It 'trae solo los ensamblados distintos o nuevos' {
        $proj = Join-Path $TestDrive 'bd-proj'
        $site = Join-Path $TestDrive 'bd-site'
        New-Item -ItemType Directory -Force -Path (Join-Path $proj 'bin') | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $site 'bin') | Out-Null
        Set-Content (Join-Path $proj 'bin\Igual.dll') -Value 'x'
        Set-Content (Join-Path $site 'bin\Igual.dll') -Value 'x'
        Set-Content (Join-Path $proj 'bin\Cambia.dll') -Value 'compilado'
        Set-Content (Join-Path $site 'bin\Cambia.dll') -Value 'viejo'
        Set-Content (Join-Path $proj 'bin\Nueva.dll') -Value 'nueva'
        Set-Content (Join-Path $proj 'bin\notas.txt') -Value 'no es un ensamblado'

        $d = Get-HotfixBinDelta -ProjectPath $proj -Destination $site

        @($d).Count | Should -Be 2
        @($d.rel) | Should -Contain 'bin/Cambia.dll'
        @($d.rel) | Should -Contain 'bin/Nueva.dll'
    }

    It 'conserva la ruta de los ensamblados satelite' {
        $proj = Join-Path $TestDrive 'bd-sat-proj'
        $site = Join-Path $TestDrive 'bd-sat-site'
        New-Item -ItemType Directory -Force -Path (Join-Path $proj 'bin\ca') | Out-Null
        New-Item -ItemType Directory -Force -Path $site | Out-Null
        Set-Content (Join-Path $proj 'bin\ca\Recursos.resources.dll') -Value 'ca'

        (Get-HotfixBinDelta -ProjectPath $proj -Destination $site).rel | Should -Be 'bin/ca/Recursos.resources.dll'
    }

    It 'sin bin en el proyecto no hay nada que llevar' {
        $proj = Join-Path $TestDrive 'bd-sinbin'
        New-Item -ItemType Directory -Force -Path $proj | Out-Null
        @(Get-HotfixBinDelta -ProjectPath $proj -Destination $TestDrive).Count | Should -Be 0
    }
}

Describe 'Invoke-Hotfix con -IncludeBuild' {
    BeforeEach {
        $script:e = New-EntornoHotfix -Raiz (Join-Path $TestDrive ([Guid]::NewGuid().ToString('N')))
    }

    It 'un cambio de codigo deja de bloquear' {
        Set-Content (Join-Path $script:e.project 'Controllers.cs') -Value 'class A { int x; }'

        $r = Invoke-Hotfix -EnvironmentFile $script:e.envFile -IncludeBuild
        $r.status | Should -Be 'plan'
        $r.blocked | Should -BeNullOrEmpty
    }

    It 'lleva al site los ensamblados que cambian y avisa del reciclado' {
        Set-Content (Join-Path $script:e.project 'Controllers.cs') -Value 'class A { int x; }'
        New-Item -ItemType Directory -Force -Path (Join-Path $script:e.site 'bin') | Out-Null
        Set-Content (Join-Path $script:e.site 'bin\App.dll') -Value 'dll-viejo'
        Mock -ModuleName PublishToIIS Invoke-HotfixBuild {
            New-Item -ItemType Directory -Force -Path (Join-Path $ProjectPath 'bin') | Out-Null
            Set-Content (Join-Path $ProjectPath 'bin\App.dll') -Value 'dll-nuevo'
            [pscustomobject]@{ project = 'App.csproj'; elapsedMs = 1 }
        }

        $r = Invoke-Hotfix -EnvironmentFile $script:e.envFile -IncludeBuild -Execute -SkipWarmup

        $r.status | Should -Be 'ok'
        $r.recycles | Should -BeTrue
        $r.applied | Should -Contain 'bin/App.dll'
        (Get-Content (Join-Path $script:e.site 'bin\App.dll') -Raw).Trim() | Should -Be 'dll-nuevo'
        (Get-Content (Join-Path $r.backup 'bin\App.dll') -Raw).Trim() | Should -Be 'dll-viejo'
    }

    It 'si la compilacion falla el site se queda intacto' {
        Set-Content (Join-Path $script:e.project 'Views\Index.cshtml') -Value 'v2'
        Set-Content (Join-Path $script:e.project 'Controllers.cs') -Value 'class A { int x; }'
        Mock -ModuleName PublishToIIS Invoke-HotfixBuild { throw 'MSBuild fallo con codigo 1' }

        { Invoke-Hotfix -EnvironmentFile $script:e.envFile -IncludeBuild -Execute } | Should -Throw '*MSBuild*'
        (Get-Content (Join-Path $script:e.site 'Views\Index.cshtml') -Raw).Trim() | Should -Be 'v1'
        (Get-SiteDeployInfo -Destination $script:e.site).dirty | Should -BeNullOrEmpty
    }

    It 'compilar sin que cambie ningun ensamblado no toca el site' {
        Set-Content (Join-Path $script:e.project 'Controllers.cs') -Value 'class A { int x; }'
        Mock -ModuleName PublishToIIS Invoke-HotfixBuild { [pscustomobject]@{ project = 'x'; elapsedMs = 1 } }

        (Invoke-Hotfix -EnvironmentFile $script:e.envFile -IncludeBuild -Execute -SkipWarmup).status |
            Should -Be 'nochange'
    }

    It 'no paga el restore de NuGet si no cambia packages.config' {
        Set-Content (Join-Path $script:e.project 'Controllers.cs') -Value 'class A { int x; }'
        Mock -ModuleName PublishToIIS Invoke-HotfixBuild { [pscustomobject]@{ project = 'x'; elapsedMs = 1 } }

        Invoke-Hotfix -EnvironmentFile $script:e.envFile -IncludeBuild -Execute -SkipWarmup | Out-Null
        Should -Invoke -ModuleName PublishToIIS Invoke-HotfixBuild -Times 1 -Exactly -ParameterFilter { -not $Restore }
    }

    It 'restaura paquetes cuando el delta toca packages.config' {
        Set-Content (Join-Path $script:e.project 'packages.config') -Value '<packages />'
        Mock -ModuleName PublishToIIS Invoke-HotfixBuild { [pscustomobject]@{ project = 'x'; elapsedMs = 1 } }

        Invoke-Hotfix -EnvironmentFile $script:e.envFile -IncludeBuild -Execute -SkipWarmup | Out-Null
        Should -Invoke -ModuleName PublishToIIS Invoke-HotfixBuild -Times 1 -Exactly -ParameterFilter { $Restore }
    }
}

Describe 'Invoke-SiteWarmup' {
    It 'sin url no hay nada que calentar' {
        Invoke-SiteWarmup -Url '' | Should -BeNullOrEmpty
    }

    It 'una respuesta normal cuenta como calentado' {
        Mock -ModuleName PublishToIIS Invoke-WebRequest { [pscustomobject]@{ StatusCode = 200 } }
        $w = Invoke-SiteWarmup -Url 'https://esp.emkt.test'
        $w.status | Should -Be 'ok'
        $w.url | Should -Be 'https://esp.emkt.test'
    }

    It 'si el HTTPS se cae a nivel de conexion, reintenta por http' {
        # esp.emkt.test renegocia la conexion TLS y HttpWebRequest no lo soporta;
        # para levantar el AppDomain el esquema da igual.
        Mock -ModuleName PublishToIIS Invoke-WebRequest {
            if ($Uri -like 'https:*') { throw 'The underlying connection was closed.' }
            [pscustomobject]@{ StatusCode = 200 }
        }
        $w = Invoke-SiteWarmup -Url 'https://esp.emkt.test'
        $w.status | Should -Be 'ok'
        $w.url | Should -Be 'http://esp.emkt.test'
    }

    It 'si no responde por ninguna via lo dice, con el motivo' {
        Mock -ModuleName PublishToIIS Invoke-WebRequest { throw 'No such host is known' }
        $w = Invoke-SiteWarmup -Url 'https://no-existe.test'
        $w.status | Should -Be 'sin respuesta'
        $w.detail | Should -BeLike '*No such host*'
    }
}

Describe 'Resolve-HotfixPlan con ficheros de la herramienta' {
    It 'el entorno ad hoc y el candado de sesion no bloquean: no son del site' {
        # .publish-env.json vive en la raiz del worktree por convencion del
        # publicador; sin esta regla bloqueaba TODOS los hotfixes de un worktree
        # efimero.
        $plan = Resolve-HotfixPlan -Path @(
            '.publish-env.json', '.claude-session.lock', 'deploy-info.json')
        @($plan.ignored).Count | Should -Be 3
        $plan.unknown | Should -BeNullOrEmpty
        $plan.copy | Should -BeNullOrEmpty
    }
}

Describe 'Get-HotfixTarget' {
    BeforeAll {
        function New-RepoConProyecto {
            param([string]$Raiz, [string]$SubCarpeta)
            $repo = Join-Path $Raiz 'repo'
            $proyecto = if ($SubCarpeta) { Join-Path $repo $SubCarpeta } else { $repo }
            $site = Join-Path $Raiz 'site'
            New-Item -ItemType Directory -Force -Path $proyecto | Out-Null
            New-Item -ItemType Directory -Force -Path $site | Out-Null
            Set-Content (Join-Path $proyecto 'a.txt') -Value 'x'
            & git -C $repo init -q
            & git -C $repo config user.email 't@e.com'
            & git -C $repo config user.name 'T'
            & git -C $repo add -A
            & git -C $repo commit -q -m base
            $envFile = Join-Path $Raiz '.publish-env.json'
            [pscustomobject]@{ name = 'wt-target-test'; origin = $proyecto; destination = $site } |
                ConvertTo-Json | Set-Content $envFile -Encoding UTF8
            $envFile
        }
    }

    It 'el prefijo del proyecto lo da git, no una resta de rutas' {
        $envFile = New-RepoConProyecto -Raiz (Join-Path $TestDrive 'con-sub') -SubCarpeta 'CentralCompres'
        (Get-HotfixTarget -EnvironmentFile $envFile).projectPrefix | Should -Be 'CentralCompres'
    }

    It 'si el proyecto es la raiz del repo, el prefijo va vacio' {
        $envFile = New-RepoConProyecto -Raiz (Join-Path $TestDrive 'sin-sub') -SubCarpeta ''
        (Get-HotfixTarget -EnvironmentFile $envFile).projectPrefix | Should -Be ''
    }

    It 'una ruta en formato corto 8.3 resuelve igual' {
        # Restar las rutas como texto reventaba aqui: git --show-prefix no.
        $raiz = Join-Path $TestDrive 'ocho-tres'
        $envFile = New-RepoConProyecto -Raiz $raiz -SubCarpeta 'CentralCompres'
        $fso = New-Object -ComObject Scripting.FileSystemObject
        $corto = $fso.GetFolder((Join-Path $raiz 'repo\CentralCompres')).ShortPath
        if ($corto -notmatch '~') { Set-ItResult -Skipped -Because 'el volumen no genera nombres 8.3'; return }

        $def = Get-Content $envFile -Raw | ConvertFrom-Json
        $def.origin = $corto
        $def | ConvertTo-Json | Set-Content $envFile -Encoding UTF8

        (Get-HotfixTarget -EnvironmentFile $envFile).projectPrefix | Should -Be 'CentralCompres'
    }
}

Describe 'Request-Publish por la cola FIFO' {
    BeforeEach {
        $script:dataDir = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_q_" + [Guid]::NewGuid())
        # El camino por defecto depende de que exista la tarea drenadora en la
        # maquina: se fija aqui para que el test diga lo mismo en cualquier sitio.
        Mock -ModuleName PublishToIIS Test-ScheduledTaskPresent { $true }
    }

    AfterEach {
        Remove-Item $script:dataDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'encola, despierta al drenador y devuelve su resultado' {
        Mock -ModuleName PublishToIIS Start-PublishTask {
            param($TaskName, $DataDir)
            # Hace de drenador: coge el item de la cola y deja su resultado.
            $item = Get-ChildItem (Join-Path $DataDir 'queue') -Filter '*.json' |
                Sort-Object Name | Select-Object -First 1
            $o = Get-Content $item.FullName -Raw | ConvertFrom-Json
            New-Item -ItemType Directory -Path (Join-Path $DataDir 'results') -Force | Out-Null
            "{`"status`":`"ok`",`"message`":`"publicado`",`"runId`":`"$($o.runId)`",`"branch`":`"$($o.branch)`"}" |
                Set-Content (Join-Path $DataDir "results\$($o.runId).json") -Encoding UTF8
        }

        $r = Request-Publish -Environment 'devecoand1' -Branch 'main_deploy-20260730' -Execute `
            -DataDir $script:dataDir -TimeoutSeconds 10 -Quiet
        $r.status | Should -Be 'ok'
        $r.branch | Should -Be 'main_deploy-20260730'
        # Despierta al DRENADOR, no a la tarea elevada: quien publica es la cola.
        Should -Invoke -ModuleName PublishToIIS Start-PublishTask -Times 1 `
            -ParameterFilter { $TaskName -eq 'Publish Queue Drainer' }
    }

    It 'no escribe la ranura unica publish-order.json' {
        Mock -ModuleName PublishToIIS Start-PublishTask { }
        Request-Publish -Environment 'devecoand1' -Branch 'main' -DataDir $script:dataDir -NoWait | Out-Null
        # Es la ranura que se pisaban dos sesiones publicando a la vez.
        Test-Path (Join-Path $script:dataDir 'publish-order.json') | Should -BeFalse
        @(Get-ChildItem (Join-Path $script:dataDir 'queue') -Filter '*.json').Count | Should -Be 1
    }

    It 'con -NoWait devuelve queued con su posicion' {
        Mock -ModuleName PublishToIIS Start-PublishTask { }
        $r = Request-Publish -Environment 'devecoand1' -Branch 'main' -DataDir $script:dataDir -NoWait
        $r.status | Should -Be 'queued'
        $r.position | Should -Be 1
    }

    It 'dos ordenes seguidas se encolan en orden de llegada en vez de pisarse' {
        Mock -ModuleName PublishToIIS Start-PublishTask { }
        $a = Request-Publish -Environment 'devecoand1' -Branch 'rama-a' -DataDir $script:dataDir -NoWait
        $b = Request-Publish -Environment 'devecoesp1' -Branch 'rama-b' -DataDir $script:dataDir -NoWait
        $b.position | Should -Be 2
        $cola = @(Get-DeployQueue -DataDir $script:dataDir)
        $cola.Count | Should -Be 2
        $cola[0].runId | Should -Be $a.runId
        $cola[1].runId | Should -Be $b.runId
    }

    It 'un entorno ad hoc viaja dentro del item de la cola' {
        Mock -ModuleName PublishToIIS Start-PublishTask { }
        $wt = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_wt_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path $wt | Out-Null
        $envFile = Join-Path $wt '.publish-env.json'
        '{"name":"wt-cola-test","origin":"C:\\claude-worktrees\\repo\\wt\\CentralCompres\\","destination":"C:\\inetpub\\wwwroot\\sitio","appPool":"sitio","siteUrl":"https://sitio.test"}' |
            Set-Content $envFile -Encoding UTF8

        $r = Request-Publish -EnvironmentFile $envFile -Branch 'main' -DataDir $script:dataDir -NoWait
        $r.status | Should -Be 'queued'

        $item = Get-ChildItem (Join-Path $script:dataDir 'queue') -Filter '*.json' | Select-Object -First 1
        $o = Get-Content $item.FullName -Raw | ConvertFrom-Json
        $o.environment | Should -Be 'wt-cola-test'
        $o.environmentDef.destination | Should -Be 'C:\inetpub\wwwroot\sitio'
        Remove-Item $wt -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'sin tarea drenadora cae al camino directo' {
        Mock -ModuleName PublishToIIS Test-ScheduledTaskPresent { $false }
        Mock -ModuleName PublishToIIS Start-PublishTask { }
        $r = Request-Publish -Environment 'devecoand1' -Branch 'main' -DataDir $script:dataDir -NoWait
        $r.status | Should -Be 'triggered'
        Test-Path (Join-Path $script:dataDir 'publish-order.json') | Should -BeTrue
    }
}

Describe 'Invoke-DeployQueueDrain con entorno ad hoc' {
    It 'publica en directo para no encolarse a si mismo, con la definicion en un fichero' {
        $dataDir = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_dr_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path (Join-Path $dataDir 'queue') -Force | Out-Null
        $runId = [Guid]::NewGuid().ToString()
        $item = @{
            kind = 'publish'; environment = 'wt-drenador'; branch = 'main'
            execute = $true; overrideWebconfig = $false; runId = $runId
            queuedAt = (Get-Date).ToString('o'); requestedBy = 'test'
            environmentDef = @{
                name = 'wt-drenador'; origin = 'C:\wt\CentralCompres\'
                destination = 'C:\inetpub\wwwroot\wtsitio'; appPool = 'wtsitio'
            }
        }
        [pscustomobject]$item | ConvertTo-Json -Depth 6 -Compress |
            Set-Content (Join-Path $dataDir 'queue\000000000001-x.json') -Encoding UTF8

        $script:visto = $null
        Mock -ModuleName PublishToIIS Request-Publish {
            param($Environment, $Branch, $EnvironmentFile, $Direct, $Execute, $OverrideWebconfig, $RequestedBy, $TaskName, $TimeoutSeconds, $Quiet)
            $script:visto = [pscustomobject]@{
                direct  = [bool]$Direct
                defJson = if ($EnvironmentFile -and (Test-Path $EnvironmentFile)) { Get-Content $EnvironmentFile -Raw } else { $null }
            }
            [pscustomobject]@{ status = 'ok'; message = 'publicado' }
        }

        Invoke-DeployQueueDrain -DataDir $dataDir -MaxItems 1 | Should -Be 1
        $script:visto.direct | Should -BeTrue
        $script:visto.defJson | Should -Match 'wtsitio'
        (Get-Content (Join-Path $dataDir "results\$runId.json") -Raw | ConvertFrom-Json).status | Should -Be 'ok'
        Remove-Item $dataDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'Entornos node (escandallos)' {
    BeforeEach {
        $script:tmp = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_node_" + [Guid]::NewGuid())
        $script:repo = Join-Path $script:tmp 'repo'
        New-Item -ItemType Directory -Path (Join-Path $script:repo 'deploy\iis') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $script:repo 'tests') -Force | Out-Null
        'export const x = 1;' | Set-Content (Join-Path $script:repo 'server.mjs')
        'secreto' | Set-Content (Join-Path $script:repo '.env')
        'test' | Set-Content (Join-Path $script:repo 'tests\a.test.mjs')
        '{"name":"app","devDependencies":{"playwright":"1"}}' | Set-Content (Join-Path $script:repo 'package.json')
        "# lo que sirve`r`n:(glob)*.mjs`r`npackage.json`r`ndeploy/iis" | Set-Content (Join-Path $script:repo 'deploy\iis\publicar.txt')
        '<configuration><system.webServer><aspNetCore processPath="node" arguments="server.mjs" hostingModel="OutOfProcess"><environmentVariables><environmentVariable name="HOST" value="127.0.0.1" /></environmentVariables></aspNetCore></system.webServer></configuration>' |
            Set-Content (Join-Path $script:repo 'deploy\iis\web.config')
        '.env' | Set-Content (Join-Path $script:repo '.gitignore')
        & git -C $script:repo init -q
        & git -C $script:repo add -A
        & git -C $script:repo -c user.name=t -c user.email=t@t commit -q -m init
    }
    AfterEach { Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue }

    It 'la configuración del site es su web.config, sin carpetas de ejecución dentro del site' {
        InModuleScope PublishToIIS {
            Get-SiteConfigFiles -Kind node | Should -Be @('web.config')
            @(Get-RuntimeFolders -Kind node).Count | Should -Be 0
            Get-NodeDataDir -Destination 'E:\wwwrootDevecoRows\' | Should -Be 'E:\wwwrootDevecoRows_data'
        }
    }

    It 'Export-NodeApp: solo lo commiteado que pide publicar.txt, con el web.config del repo en la raíz' {
        $out = Join-Path $script:tmp 'rel'
        InModuleScope PublishToIIS -Parameters @{ repo = $script:repo; out = $out } {
            Export-NodeApp -RepoRoot $repo -OutputDir $out
        }
        Test-Path (Join-Path $out 'server.mjs') | Should -BeTrue
        Test-Path (Join-Path $out 'web.config') | Should -BeTrue
        Test-Path (Join-Path $out '.env') | Should -BeFalse
        Test-Path (Join-Path $out 'tests') | Should -BeFalse
        Test-Path (Join-Path $out 'node_modules') | Should -BeFalse
    }

    It 'Export-NodeApp: sin deploy\iis\web.config para antes de publicar' {
        Remove-Item (Join-Path $script:repo 'deploy\iis\web.config')
        & git -C $script:repo -c user.name=t -c user.email=t@t commit -q -am 'sin web.config'
        { InModuleScope PublishToIIS -Parameters @{ repo = $script:repo; out = (Join-Path $script:tmp 'rel') } {
            Export-NodeApp -RepoRoot $repo -OutputDir $out
        } } | Should -Throw '*deploy\iis\web.config*'
    }

    It 'Set-NodeWebConfig: el node.exe del servidor, DATA_DIR y el log fuera del site; lo demás se conserva' {
        $wc = Join-Path $script:tmp 'web.config'
        Copy-Item (Join-Path $script:repo 'deploy\iis\web.config') $wc
        InModuleScope PublishToIIS -Parameters @{ wc = $wc } {
            Set-NodeWebConfig -WebConfigPath $wc -NodeExe 'C:\Program Files\nodejs\node.exe' -DataDir 'E:\site_data'
        }
        [xml]$x = Get-Content $wc -Raw
        $core = $x.configuration.'system.webServer'.aspNetCore
        $core.processPath | Should -Be 'C:\Program Files\nodejs\node.exe'
        $core.arguments | Should -Be 'server.mjs'
        $core.stdoutLogFile | Should -Be 'E:\site_data\logs\node'
        $vars = @{}; foreach ($v in $core.environmentVariables.environmentVariable) { $vars[$v.name] = $v.value }
        $vars.DATA_DIR | Should -Be 'E:\site_data'
        $vars.HOST | Should -Be '127.0.0.1'
    }
}

Describe 'Entornos aspnetcore (la API)' {
    BeforeEach {
        $script:tmp = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_core_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path (Join-Path $script:tmp 'site') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $script:tmp 'rel') -Force | Out-Null
    }
    AfterEach { Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue }

    It 'Resolve-PublishKind: mvc por defecto, aspnetcore y node sin distinguir mayúsculas y nada más' {
        InModuleScope PublishToIIS {
            Resolve-PublishKind $null | Should -Be 'mvc'
            Resolve-PublishKind 'AspNetCore' | Should -Be 'aspnetcore'
            Resolve-PublishKind 'Node' | Should -Be 'node'
            { Resolve-PublishKind 'php' } | Should -Throw '*no soportado*'
        }
    }

    It 'la configuración del site y las carpetas de ejecución dependen del tipo' {
        $site = Join-Path $script:tmp 'site'
        '{}' | Set-Content (Join-Path $site 'appsettings.json')
        '{}' | Set-Content (Join-Path $site 'appsettings.Production.json')
        '{}' | Set-Content (Join-Path $site 'otro.json')
        InModuleScope PublishToIIS -Parameters @{ site = $site } {
            Get-SiteConfigFiles -Kind mvc | Should -Be @('Web.config', 'connections.config')
            Get-SiteConfigFiles -Kind aspnetcore -Path $site | Should -Be @('web.config', 'appsettings.json', 'appsettings.Production.json')
            Get-RuntimeFolders -Kind aspnetcore | Should -Contain 'Logs'
            Get-RuntimeFolders -Kind mvc | Should -Not -Contain 'Logs'
        }
    }

    It 'Protect-SiteSettings: gana la configuración del site; lo que el site no tiene se queda como en el build' {
        $site = Join-Path $script:tmp 'site'; $rel = Join-Path $script:tmp 'rel'
        '{"ConnectionStrings":{"DefaultConnection":"SITE"}}' | Set-Content (Join-Path $site 'appsettings.Production.json')
        '{"ConnectionStrings":{"DefaultConnection":"BUILD"}}' | Set-Content (Join-Path $rel 'appsettings.Production.json')
        '{"Logging":{}}' | Set-Content (Join-Path $rel 'appsettings.Development.json')
        InModuleScope PublishToIIS -Parameters @{ site = $site; rel = $rel } {
            $r = Protect-SiteSettings -Destination $site -ReleasingDir $rel
            $r | Should -Be @('appsettings.Production.json')
            (Get-Content (Join-Path $rel 'appsettings.Production.json') -Raw) | Should -Match 'SITE'
            Test-Path (Join-Path $rel 'appsettings.Development.json') | Should -BeTrue
        }
    }

    It 'Protect-SiteSettings -Override publica la del build y deja la del site como .previous' {
        $site = Join-Path $script:tmp 'site'; $rel = Join-Path $script:tmp 'rel'
        'SITE' | Set-Content (Join-Path $site 'appsettings.json')
        'BUILD' | Set-Content (Join-Path $rel 'appsettings.json')
        InModuleScope PublishToIIS -Parameters @{ site = $site; rel = $rel } {
            Protect-SiteSettings -Destination $site -ReleasingDir $rel -Override | Should -BeNullOrEmpty
            (Get-Content (Join-Path $rel 'appsettings.json') -Raw).Trim() | Should -Be 'BUILD'
            (Get-Content (Join-Path $rel 'appsettings.json.previous') -Raw).Trim() | Should -Be 'SITE'
        }
    }

    It 'del web.config el ejecutable y el alojamiento son del build; las variables de entorno, del site' {
        $site = Join-Path $script:tmp 'site'; $rel = Join-Path $script:tmp 'rel'
        @'
<configuration><location path="." inheritInChildApplications="false"><system.webServer>
  <aspNetCore processPath=".\viejo.exe" hostingModel="outofprocess" stdoutLogEnabled="false">
    <environmentVariables><environmentVariable name="ASPNETCORE_ENVIRONMENT" value="Production" /></environmentVariables>
  </aspNetCore>
</system.webServer></location></configuration>
'@ | Set-Content (Join-Path $site 'web.config')
        '<configuration><location path="."><system.webServer><aspNetCore processPath=".\nuevo.exe" hostingModel="inprocess" /></system.webServer></location></configuration>' |
            Set-Content (Join-Path $rel 'web.config')
        InModuleScope PublishToIIS -Parameters @{ site = $site; rel = $rel } {
            Protect-SiteSettings -Destination $site -ReleasingDir $rel | Should -Be @('web.config')
            [xml]$x = Get-Content (Join-Path $rel 'web.config') -Raw
            $nodo = $x.SelectSingleNode('//aspNetCore')
            $nodo.processPath | Should -Be '.\nuevo.exe'
            $nodo.hostingModel | Should -Be 'inprocess'
            $nodo.SelectSingleNode("environmentVariables/environmentVariable[@name='ASPNETCORE_ENVIRONMENT']").value | Should -Be 'Production'
            Get-AspNetCoreEnvironmentName -WebConfigPath (Join-Path $rel 'web.config') | Should -Be 'Production'
            Get-AspNetCoreEnvironmentName -WebConfigPath (Join-Path $rel 'no.config') | Should -Be 'Production'
        }
    }

    It 'del web.config, lo que el build retira de IIS (WebDAV) se añade al del site una sola vez' {
        $site = Join-Path $script:tmp 'site'; $rel = Join-Path $script:tmp 'rel'
        @'
<configuration><location path="." inheritInChildApplications="false"><system.webServer>
  <handlers><add name="aspNetCore" path="*" verb="*" modules="AspNetCoreModuleV2" resourceType="Unspecified" /></handlers>
  <aspNetCore processPath="dotnet" arguments=".\api.dll" hostingModel="inprocess">
    <environmentVariables><environmentVariable name="ASPNETCORE_ENVIRONMENT" value="Development" /></environmentVariables>
  </aspNetCore>
</system.webServer></location></configuration>
'@ | Set-Content (Join-Path $site 'web.config')
        $build = @'
<configuration><location path="." inheritInChildApplications="false"><system.webServer>
  <modules><remove name="WebDAVModule" /></modules>
  <handlers><remove name="WebDAV" /><add name="aspNetCore" path="*" verb="*" modules="AspNetCoreModuleV2" resourceType="Unspecified" /></handlers>
  <aspNetCore processPath="dotnet" arguments=".\api.dll" hostingModel="inprocess" />
</system.webServer></location></configuration>
'@
        $build | Set-Content (Join-Path $rel 'web.config')
        InModuleScope PublishToIIS -Parameters @{ site = $site; rel = $rel; build = $build } {
            Protect-SiteSettings -Destination $site -ReleasingDir $rel | Should -Be @('web.config')
            [xml]$x = Get-Content (Join-Path $rel 'web.config') -Raw
            $x.SelectNodes("//system.webServer/modules/remove[@name='WebDAVModule']").Count | Should -Be 1
            $x.SelectNodes("//system.webServer/handlers/remove[@name='WebDAV']").Count | Should -Be 1
            $x.SelectSingleNode("//system.webServer/handlers/add[@name='aspNetCore']") | Should -Not -BeNullOrEmpty
            $x.SelectSingleNode("//environmentVariable[@name='ASPNETCORE_ENVIRONMENT']").value | Should -Be 'Development'

            # La publicación siguiente parte del site que ya lo tiene: no se repite.
            Copy-Item (Join-Path $rel 'web.config') (Join-Path $site 'web.config') -Force
            $build | Set-Content (Join-Path $rel 'web.config')
            Protect-SiteSettings -Destination $site -ReleasingDir $rel | Out-Null
            [xml]$y = Get-Content (Join-Path $rel 'web.config') -Raw
            $y.SelectNodes("//system.webServer/modules/remove[@name='WebDAVModule']").Count | Should -Be 1
            $y.SelectNodes("//system.webServer/handlers/remove[@name='WebDAV']").Count | Should -Be 1
        }
    }

    It 'Merge-JsonSettings mezcla en profundidad, sin distinguir mayúsculas, y crea el fichero si falta' {
        $f = Join-Path $script:tmp 'site\appsettings.Production.json'
        '{"Queues":{"Environment":"devecoesp1"},"BackgroundServices":{"PriceImportEnabled":true,"Otro":1},"Swagger":{"ShowAllEndpoints":true}}' |
            Set-Content $f
        InModuleScope PublishToIIS -Parameters @{ f = $f } {
            $claves = Merge-JsonSettings -Path $f -Settings ([pscustomobject]@{
                    queues             = [pscustomobject]@{ Environment = 'deveco-api-marc' }
                    BackgroundServices = @{ PriceImportEnabled = $false }
                })
            $claves | Should -Be @('queues:Environment', 'BackgroundServices:PriceImportEnabled')
            $j = Get-Content $f -Raw | ConvertFrom-Json
            $j.Queues.Environment | Should -Be 'deveco-api-marc'
            $j.BackgroundServices.PriceImportEnabled | Should -BeFalse
            $j.BackgroundServices.Otro | Should -Be 1
            $j.Swagger.ShowAllEndpoints | Should -BeTrue

            $nuevo = Join-Path (Split-Path $f) 'appsettings.Staging.json'
            Merge-JsonSettings -Path $nuevo -Settings @{ A = @{ B = 'c' } } | Should -Be @('A')
            (Get-Content $nuevo -Raw | ConvertFrom-Json).A.B | Should -Be 'c'
        }
    }

    It 'Set-JsonConnectionStringCatalog cambia el catálogo de ConnectionStrings y no toca el resto' {
        $f = Join-Path $script:tmp 'site\appsettings.Production.json'
        '{"ConnectionStrings":{"DefaultConnection":"Server=x;Initial Catalog=CCEspana;User ID=u","Logs":"Server=x;Database=Logs"},"Otro":"Initial Catalog=CCEspana"}' |
            Set-Content $f
        InModuleScope PublishToIIS -Parameters @{ f = $f } {
            Set-JsonConnectionStringCatalog -Path $f -DatabaseMap @{ ccespana = 'CCEspana_marc' } | Should -Be 1
            $j = Get-Content $f -Raw | ConvertFrom-Json
            $j.ConnectionStrings.DefaultConnection | Should -Match 'Initial Catalog=CCEspana_marc;'
            $j.ConnectionStrings.Logs | Should -Match 'Database=Logs'
            $j.Otro | Should -Be 'Initial Catalog=CCEspana'
            Set-JsonConnectionStringCatalog -Path (Join-Path (Split-Path $f) 'no.json') -DatabaseMap @{ a = 'b' } | Should -Be 0
        }
    }

    It 'Invoke-DeployOrder (dry-run) dice el tipo: aspnetcore para la API, mvc para el e-market' {
        (Invoke-DeployOrder -Environment 'deveco-api-marc' -Branch 'main_SI-2066' 6>$null).kind | Should -Be 'aspnetcore'
        (Invoke-DeployOrder -Environment 'devecoesp1' -Branch 'main' 6>$null).kind | Should -Be 'mvc'
    }

    It 'el hotfix rechaza un entorno aspnetcore antes de tocar nada' {
        $envFile = Join-Path $script:tmp '.publish-env.json'
        [pscustomobject]@{ name = 'wt-api-hotfix'; kind = 'aspnetcore'; origin = 'C:\no\existe'; destination = 'C:\tampoco' } |
            ConvertTo-Json | Set-Content $envFile -Encoding UTF8
        { Get-HotfixTarget -EnvironmentFile $envFile } | Should -Throw '*se republica entero*'
    }

    It 'la entrada de deveco-api-marc declara lo que necesita una API nueva' {
        $cfg = Get-PublishConfig -Environment 'deveco-api-marc'
        $cfg.kind | Should -Be 'aspnetcore'
        $cfg.templateSite | Should -Not -BeNullOrEmpty
        $cfg.seedAppSettings.BackgroundServices.PriceImportEnabled | Should -BeFalse
        $cfg.seedAppSettings.Queues.Environment | Should -Be 'deveco-api-marc'
    }
}

Describe 'Add-DeployInfoStaticRoute (aspnetcore)' {
    It 'añade una sola vez la ruta estática de deploy-info.json y conserva el resto del web.config' {
        $f = Join-Path $TestDrive 'web.config'
        '<configuration><location path="." inheritInChildApplications="false"><system.webServer><handlers><add name="aspNetCore" path="*" verb="*" modules="AspNetCoreModuleV2" resourceType="Unspecified" /></handlers><aspNetCore processPath=".\api.exe" hostingModel="inprocess" /></system.webServer></location></configuration>' |
            Set-Content $f -Encoding UTF8
        InModuleScope PublishToIIS -Parameters @{ f = $f } {
            Add-DeployInfoStaticRoute -WebConfigPath $f | Should -BeTrue
            Add-DeployInfoStaticRoute -WebConfigPath $f | Should -BeFalse
            [xml]$x = Get-Content $f -Raw
            @($x.SelectNodes("/configuration/location[@path='deploy-info.json']")).Count | Should -Be 1
            $x.SelectSingleNode("/configuration/location[@path='deploy-info.json']//handlers/add").modules | Should -Be 'StaticFileModule'
            $x.SelectSingleNode("/configuration/location[@path='.']//aspNetCore").processPath | Should -Be '.\api.exe'
            Add-DeployInfoStaticRoute -WebConfigPath (Join-Path $TestDrive 'no.config') | Should -BeFalse
        }
    }
}


Describe 'Publicar un commit sin rama (Invoke-RefCheckout y el sello)' {
    BeforeEach {
        $script:tmp = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_ref_" + [Guid]::NewGuid())
        $script:origen = Join-Path $script:tmp 'origen'
        $script:clon = Join-Path $script:tmp 'clon'
        New-Item -ItemType Directory -Path $script:origen | Out-Null
        git -C $script:origen init --quiet --initial-branch=main
        Set-Content -Path (Join-Path $script:origen 'a.txt') -Value 'uno'
        git -C $script:origen add a.txt
        git -C $script:origen -c user.email=t@t -c user.name=t commit -m 'uno' --quiet
        $script:shaViejo = "$(git -C $script:origen rev-parse HEAD)".Trim()
        Set-Content -Path (Join-Path $script:origen 'a.txt') -Value 'dos'
        git -C $script:origen -c user.email=t@t -c user.name=t commit -am 'dos' --quiet
        $script:shaPunta = "$(git -C $script:origen rev-parse HEAD)".Trim()
        git clone --quiet $script:origen $script:clon
        $script:out = Join-Path $script:tmp 'out'
        New-Item -ItemType Directory -Path $script:out | Out-Null
    }

    AfterEach {
        Remove-Item $script:tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'una rama se repone a la punta de origin' {
        InModuleScope PublishToIIS -Parameters @{ clon = $script:clon } {
            Invoke-RefCheckout -Repo $clon -Ref 'main' 6>$null | Should -Be 'branch'
        }
        "$(git -C $script:clon rev-parse --abbrev-ref HEAD)".Trim() | Should -Be 'main'
        "$(git -C $script:clon rev-parse HEAD)".Trim() | Should -Be $script:shaPunta
    }

    It 'un SHA se publica con HEAD desacoplado, sin crear rama' {
        $corto = $script:shaViejo.Substring(0, 9)
        InModuleScope PublishToIIS -Parameters @{ clon = $script:clon; ref = $corto } {
            Invoke-RefCheckout -Repo $clon -Ref $ref 6>$null | Should -Be 'commit'
        }
        "$(git -C $script:clon rev-parse HEAD)".Trim() | Should -Be $script:shaViejo
        "$(git -C $script:clon rev-parse --abbrev-ref HEAD)".Trim() | Should -Be 'HEAD'
        @(git -C $script:clon branch --list $corto).Count | Should -Be 0
    }

    It 'un SHA que no está en origin falla diciendo que no está' {
        { InModuleScope PublishToIIS -Parameters @{ clon = $script:clon } {
                Invoke-RefCheckout -Repo $clon -Ref 'deadbeef1'
            } } | Should -Throw '*no está en*'
    }

    It 'los commits locales sin pushear se guardan en refs/publish-backup antes de reponer la rama' {
        Set-Content -Path (Join-Path $script:clon 'a.txt') -Value 'tres'
        git -C $script:clon -c user.email=t@t -c user.name=t commit -am 'tres, sin pushear' --quiet
        $shaLocal = "$(git -C $script:clon rev-parse HEAD)".Trim()
        InModuleScope PublishToIIS -Parameters @{ clon = $script:clon } {
            Invoke-RefCheckout -Repo $clon -Ref 'main' 6>$null 3>$null | Should -Be 'branch'
        }
        "$(git -C $script:clon rev-parse HEAD)".Trim() | Should -Be $script:shaPunta
        $copias = @(git -C $script:clon for-each-ref --format='%(objectname)' 'refs/publish-backup/main/')
        $copias | Should -Be @($shaLocal)
    }

    It 'sin commits locales de más no deja copia' {
        InModuleScope PublishToIIS -Parameters @{ clon = $script:clon } {
            Invoke-RefCheckout -Repo $clon -Ref 'main' 6>$null 3>$null | Out-Null
        }
        @(git -C $script:clon for-each-ref 'refs/publish-backup/').Count | Should -Be 0
    }

    It 'repone los ficheros versionados que una build anterior borró del árbol' {
        Remove-Item (Join-Path $script:clon 'a.txt')
        InModuleScope PublishToIIS -Parameters @{ clon = $script:clon } {
            Invoke-RefCheckout -Repo $clon -Ref 'main' 6>$null | Out-Null
        }
        Get-Content (Join-Path $script:clon 'a.txt') | Should -Be 'dos'
    }

    It 'el sello deja la rama vacía y dice dónde está el commit si no es la punta de ninguna rama' {
        git -C $script:clon -c advice.detachedHead=false checkout --quiet --detach $script:shaViejo
        $info = New-DeployInfo -ProjectPath $script:clon -OutputDir $script:out -Environment 'e'
        $info.detached | Should -BeTrue
        $info.branch | Should -Be ''
        $info.containedIn | Should -Be 'main~1'
        $info.commitFull | Should -Be $script:shaViejo
    }

    It 'el sello anota la rama cuya punta es el commit publicado' {
        git -C $script:clon -c advice.detachedHead=false checkout --quiet --detach $script:shaPunta
        $info = New-DeployInfo -ProjectPath $script:clon -OutputDir $script:out -Environment 'e'
        $info.detached | Should -BeTrue
        $info.branch | Should -Be 'main'
    }

    It 'publicado por rama, el sello no cambia: detached falso y sin containedIn' {
        $info = New-DeployInfo -ProjectPath $script:clon -OutputDir $script:out -Environment 'e'
        $info.detached | Should -BeFalse
        $info.branch | Should -Be 'main'
        $info.containedIn | Should -BeNullOrEmpty
    }
}

Describe 'Resolve-PublishRef (-Branch o -Commit)' {
    It 'acepta uno de los dos y valida que -Commit sea un SHA' {
        InModuleScope PublishToIIS {
            Resolve-PublishRef -Branch 'main_deploy-20261015' | Should -Be 'main_deploy-20261015'
            Resolve-PublishRef -Commit 'a7282e491' | Should -Be 'a7282e491'
            { Resolve-PublishRef -Branch 'main' -Commit 'a7282e491' } | Should -Throw '*no los dos*'
            { Resolve-PublishRef -Commit 'main' } | Should -Throw '*no es un SHA*'
            { Resolve-PublishRef } | Should -Throw '*Indica -Branch*'
        }
    }

    It 'Request-RemotePublish -Commit manda el SHA como referencia de la orden' {
        Mock -ModuleName PublishToIIS Invoke-RestMethod { [pscustomobject]@{ runId = 'r1'; position = 1 } }
        Request-RemotePublish -Url 'http://ep.test' -Token 't' -Environment 'devecoesp1' -Commit 'a7282e491' -NoWait | Out-Null
        Should -Invoke -ModuleName PublishToIIS Invoke-RestMethod -Times 1 -ParameterFilter {
            $Method -eq 'Post' -and ([Text.Encoding]::UTF8.GetString($Body) -like '*"branch":"a7282e491"*')
        }
    }
}

Describe 'La build en el servidor: errores en el resultado y builds anteriores' {
    It 'guarda las primeras líneas de error sin el sufijo del proyecto' {
        InModuleScope PublishToIIS {
            $err = New-Object System.Collections.Generic.List[string]
            @(
                'Compilando...',
                'C:\x\Foo.cs(12,5): warning CS0168: variable sin usar [C:\x\P.csproj]',
                'e:\git\V\Index.cshtml(43): error CS1061: no contiene CheckBoxList [E:\git\P.csproj]',
                'e:\git\V\Index.cshtml(43): error CS1061: no contiene CheckBoxList [E:\git\P.csproj]',
                'C:\VS\Microsoft.Web.Publishing.targets(3074,5): error : Copying file bin\AWSSDK.dll failed. [C:\x\P.csproj]'
            ) | Write-BuildOutput -Errors $err 6>$null
            $err.Count | Should -Be 2
            $err[0] | Should -Be 'e:\git\V\Index.cshtml(43): error CS1061: no contiene CheckBoxList'
            Format-BuildErrors $err | Should -Be (' Errores: e:\git\V\Index.cshtml(43): error CS1061: no contiene CheckBoxList | ' +
                'C:\VS\Microsoft.Web.Publishing.targets(3074,5): error : Copying file bin\AWSSDK.dll failed.')
            Format-BuildErrors (New-Object System.Collections.Generic.List[string]) | Should -Be ''
        }
    }

    It 'Clear-PriorBuildWrites olvida la lista de la build anterior y deja lo compilado' {
        $proyecto = Join-Path $TestDrive 'P'
        $rel = Join-Path $proyecto 'obj\Release'
        New-Item -ItemType Directory -Path $rel -Force | Out-Null
        Set-Content -Path (Join-Path $rel 'P.csproj.FileListAbsolute.txt') -Value 'C:\P\bin\MvcCheckBoxList.dll'
        Set-Content -Path (Join-Path $rel 'P.dll') -Value 'x'
        InModuleScope PublishToIIS -Parameters @{ proj = (Join-Path $proyecto 'P.csproj') } {
            Clear-PriorBuildWrites -ProjectFile $proj
        }
        Test-Path (Join-Path $rel 'P.csproj.FileListAbsolute.txt') | Should -BeFalse
        Test-Path (Join-Path $rel 'P.dll') | Should -BeTrue
    }
}

Describe 'Subaplicaciones (tools/deploy/iis-subapps.json)' {
    BeforeEach {
        $repo = Join-Path $TestDrive ('repo_' + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $repo 'tools\deploy') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $repo 'Kitchen\Kitchen.Web') -Force | Out-Null
        '<Project Sdk="Microsoft.NET.Sdk.Web" />' | Set-Content (Join-Path $repo 'Kitchen\Kitchen.Web\Kitchen.Web.csproj')
    }

    It 'un repo sin iis-subapps.json no tiene subaplicaciones' {
        InModuleScope PublishToIIS -Parameters @{ repo = $repo } {
            @(Get-SubApplications -RepoRoot $repo).Count | Should -Be 0
        }
    }

    It 'lee la ruta, el proyecto desde la raíz del repo y las variables en su orden' {
        @'
{ "subApplications": [ { "path": "/cocina/", "project": "Kitchen/Kitchen.Web/Kitchen.Web.csproj",
    "environmentVariables": { "Kitchen__ApiBaseUrl": "{appSetting:UrlApiEconomitza}", "Kitchen__DataProtectionKeysPath": "{dataDir}\\keys" } } ] }
'@ | Set-Content (Join-Path $repo 'tools\deploy\iis-subapps.json') -Encoding UTF8
        InModuleScope PublishToIIS -Parameters @{ repo = $repo } {
            $apps = @(Get-SubApplications -RepoRoot $repo)
            $apps.Count | Should -Be 1
            $apps[0].Path | Should -Be 'cocina'
            $apps[0].Project | Should -Be (Join-Path $repo 'Kitchen/Kitchen.Web/Kitchen.Web.csproj')
            @($apps[0].EnvironmentVariables.Keys) | Should -Be @('Kitchen__ApiBaseUrl', 'Kitchen__DataProtectionKeysPath')
        }
    }

    It 'rechaza una ruta que no es una sola carpeta y un proyecto que no existe' {
        '{ "subApplications": [ { "path": "cocina/../x", "project": "Kitchen/Kitchen.Web/Kitchen.Web.csproj" } ] }' |
            Set-Content (Join-Path $repo 'tools\deploy\iis-subapps.json') -Encoding UTF8
        InModuleScope PublishToIIS -Parameters @{ repo = $repo } {
            { Get-SubApplications -RepoRoot $repo } | Should -Throw '*una sola carpeta*'
        }
        '{ "subApplications": [ { "path": "cocina", "project": "Kitchen/NoEsta.csproj" } ] }' |
            Set-Content (Join-Path $repo 'tools\deploy\iis-subapps.json') -Encoding UTF8
        InModuleScope PublishToIIS -Parameters @{ repo = $repo } {
            { Get-SubApplications -RepoRoot $repo } | Should -Throw '*no existe*'
        }
    }

    It 'la carpeta de datos queda al lado del site, fuera del swap, también con la barra final' {
        InModuleScope PublishToIIS {
            Get-SubAppDataDir -Destination 'E:\wwwrootDevecoEsp1\CentralCompresTest' -Path 'cocina' | Should -Be 'E:\wwwrootDevecoEsp1\CentralCompresTest_data\cocina'
            Get-SubAppDataDir -Destination 'E:\wwwrootDevecoand1\' -Path 'cocina' | Should -Be 'E:\wwwrootDevecoand1_data\cocina'
            Get-SubAppPoolName -SitePoolName 'devecoesp1' -Path 'cocina' | Should -Be 'devecoesp1-cocina'
        }
    }

    It 'los marcadores salen del web.config del site y de la carpeta de datos; sin el appSetting, falla' {
        $site = Join-Path $TestDrive 'site-web.config'
        '<configuration><appSettings><add key="UrlApiEconomitza" value="https://devecoesp1api.economitza.com/" /></appSettings></configuration>' | Set-Content $site -Encoding UTF8
        InModuleScope PublishToIIS -Parameters @{ site = $site } {
            Resolve-SubAppValue -Value '{appSetting:UrlApiEconomitza}' -SiteWebConfig $site -DataDir 'D:\x' | Should -Be 'https://devecoesp1api.economitza.com/'
            Resolve-SubAppValue -Value '{dataDir}\keys' -SiteWebConfig $site -DataDir 'E:\s_data\cocina' | Should -Be 'E:\s_data\cocina\keys'
            Resolve-SubAppValue -Value 'fijo' -SiteWebConfig $site -DataDir 'D:\x' | Should -Be 'fijo'
            { Resolve-SubAppValue -Value '{appSetting:NoEsta}' -SiteWebConfig $site -DataDir 'D:\x' } | Should -Throw "*'NoEsta'*"
        }
    }

    It 'escribe las variables en el aspNetCore del web.config publicado, sustituyendo las que ya tenga' {
        $wc = Join-Path $TestDrive 'sub-web.config'
        '<configuration><location path="." inheritInChildApplications="false"><system.webServer><aspNetCore processPath="dotnet" arguments=".\Kitchen.Web.dll" hostingModel="inprocess"><environmentVariables><environmentVariable name="Kitchen__ApiBaseUrl" value="viejo" /><environmentVariable name="OTRA" value="se queda" /></environmentVariables></aspNetCore></system.webServer></location></configuration>' |
            Set-Content $wc -Encoding UTF8
        InModuleScope PublishToIIS -Parameters @{ wc = $wc } {
            $vars = [ordered]@{ Kitchen__ApiBaseUrl = 'https://api/'; Kitchen__DataProtectionKeysPath = 'E:\k' }
            Set-AspNetCoreEnvironmentVariables -WebConfigPath $wc -Variables $vars
            [xml]$x = Get-Content $wc -Raw
            $nodos = $x.SelectNodes('//aspNetCore/environmentVariables/environmentVariable')
            @($nodos).Count | Should -Be 3
            ($nodos | Where-Object name -eq 'Kitchen__ApiBaseUrl').value | Should -Be 'https://api/'
            ($nodos | Where-Object name -eq 'Kitchen__DataProtectionKeysPath').value | Should -Be 'E:\k'
            ($nodos | Where-Object name -eq 'OTRA').value | Should -Be 'se queda'
            $x.SelectSingleNode('//aspNetCore').processPath | Should -Be 'dotnet'
        }
    }

    It 'sin aspNetCore no es una aplicación ASP.NET Core publicada: falla' {
        $wc = Join-Path $TestDrive 'nocore.config'
        '<configuration><system.webServer /></configuration>' | Set-Content $wc -Encoding UTF8
        InModuleScope PublishToIIS -Parameters @{ wc = $wc } {
            { Set-AspNetCoreEnvironmentVariables -WebConfigPath $wc -Variables @{ A = 'b' } } | Should -Throw '*aspNetCore*'
        }
    }

    It 'Publish compila las subaplicaciones antes del sello y del manifiesto, y para sus grupos antes del swap' {
        # Sin IIS ni privilegios no se puede ejecutar Publish: se comprueba el orden en su código.
        $src = (Get-Command Publish -Module PublishToIIS).Definition
        $build = $src.IndexOf('Get-SubApplications -RepoRoot')
        $build | Should -BeGreaterThan 0
        $build | Should -BeLessThan $src.IndexOf('New-DeployInfo -ProjectPath')
        $src.IndexOf('Stop-IISAppPool -Name $subPool') | Should -BeLessThan $src.IndexOf('Stop-IISAppPool -Name $AppPoolName')
        $src.IndexOf('Initialize-IisSubApplication') | Should -BeGreaterThan $src.IndexOf('$swapCompleted = $true')
    }
}

Describe 'Publicar sin fetch (sinFetch)' {
    # Con el remoto caido se publica la rama local tal cual: ni fetch ni checkout, y
    # solo si el repo ya esta en la rama pedida, para no cambiarle el HEAD a nadie.
    BeforeEach {
        $script:repoSf = Join-Path ([IO.Path]::GetTempPath()) ("p2iis_sinfetch_" + [Guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:repoSf -Force | Out-Null
        & git -C $script:repoSf init -q -b otra 2>$null
        & git -C $script:repoSf -c user.name=t -c user.email=t@t commit -q --allow-empty -m inicial 2>$null
    }

    AfterEach {
        Remove-Item $script:repoSf -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'no deja publicar si el repo esta en otra rama, y no le cambia la rama' {
        $repo = $script:repoSf
        { InModuleScope PublishToIIS -Parameters @{ repo = $repo } { Assert-SinFetchBranch -Repo $repo -Branch 'next' } } |
            Should -Throw '*sinFetch*'
        "$(& git -C $repo branch --show-current)".Trim() | Should -Be 'otra'
    }

    It 'devuelve la punta de la rama en la que ya esta el repo sin tocar git' {
        $repo = $script:repoSf
        $antes = "$(& git -C $repo rev-parse --short HEAD)".Trim()
        $punta = InModuleScope PublishToIIS -Parameters @{ repo = $repo } { Assert-SinFetchBranch -Repo $repo -Branch 'otra' }
        $punta | Should -BeLike "$antes *"
        "$(& git -C $repo rev-parse --short HEAD)".Trim() | Should -Be $antes
    }

    It 'Read-PublishOrder conserva sinFetch de la orden (y por defecto es false)' {
        $orden = Join-Path $script:repoSf 'publish-order.json'
        '{"environment":"dev-joaquim-local","branch":"next","execute":true,"sinFetch":true}' | Set-Content $orden -Encoding UTF8
        (Read-PublishOrder -Path $orden).sinFetch | Should -BeTrue
        '{"environment":"dev-joaquim-local","branch":"next","execute":true}' | Set-Content $orden -Encoding UTF8
        (Read-PublishOrder -Path $orden).sinFetch | Should -BeFalse
    }

    It 'con sinFetch no hay fetch ni checkout, y la orden lo lleva hasta Invoke-DeployOrder' {
        $mod = Get-Content (Join-Path $PSScriptRoot '..\src\PublishToIIS.psm1') -Raw
        $rama = $mod.Substring($mod.IndexOf('if ($SinFetch) {'), $mod.IndexOf('else {', $mod.IndexOf('if ($SinFetch) {')) - $mod.IndexOf('if ($SinFetch) {'))
        $rama | Should -Match 'Assert-SinFetchBranch'
        $rama | Should -Not -Match 'fetch --prune'
        $rama | Should -Not -Match 'Invoke-RefCheckout'
        $run = Get-Content (Join-Path $PSScriptRoot '..\tools\Run-PublishOrder.ps1') -Raw
        $run | Should -Match 'if \(\$order\.sinFetch\) \{ \$deployArgs\.SinFetch = \$true \}'
    }
}
