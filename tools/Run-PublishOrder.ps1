# Ejecutado por la tarea programada elevada 'Publish Local'.
# Lee la orden de %ProgramData%\PublishToIIS\publish-order.json, la consume
# (la renombra a .consumed para que un /run accidental no re-publique) y
# ejecuta Invoke-DeployOrder; si la orden es kind=update, en vez de publicar
# actualiza el propio módulo (Update-PublishToIIS) y reinicia el listener del
# endpoint para que cargue el código nuevo; si es kind=dbrefresh, refresca la BD
# del entorno desde la réplica con Invoke-DbRefreshOrder; si es kind=recycle,
# recicla el app pool del entorno con Invoke-RecycleOrder.
#
# Deja dos rastros para quien la disparó SIN privilegios (Request-Publish, el
# dashboard o el job de CI), que no ve la consola de la tarea:
#   - publish-order.log         transcript completo
#   - publish-order.result.json estado final legible por máquina
[CmdletBinding()]
param(
    # Tarea del listener HTTP a reiniciar tras una actualización del módulo.
    [string]$EndpointTaskName = 'Publish Endpoint',
    # 'publish' (tarea Publish Local, publish-order.*) o 'dbrefresh' (tarea
    # Publish DbRefresh, dbrefresh-order.*, solo órdenes de refresco).
    [ValidateSet('publish', 'dbrefresh')][string]$Lane = 'publish'
)
$ErrorActionPreference = 'Stop'

$dataDir = Join-Path $env:ProgramData 'PublishToIIS'
$slot = if ($Lane -eq 'dbrefresh') { 'dbrefresh-order' } else { 'publish-order' }
$orderPath = Join-Path $dataDir "$slot.json"
$logPath = Join-Path $dataDir "$slot.log"
$resultPath = Join-Path $dataDir "$slot.result.json"

$startedAt = Get-Date
$order = $null
$restartEndpoint = $false

function Write-Result {
    param([string]$Status, [string]$Message, [string]$Outcome)
    $r = [ordered]@{
        status      = $Status
        message     = $Message
        kind        = if ($order -and $order.kind) { $order.kind } else { 'publish' }
        # Eco del runId de la orden: es lo que permite a quien la pidió saber que
        # este resultado es el suyo y no el de la ejecución anterior.
        runId       = $order.runId
        environment = $order.environment
        branch      = $order.branch
        execute     = if ($order) { [bool]$order.execute } else { $false }
        requestedBy = $order.requestedBy
        startedAt   = $startedAt.ToString('o')
        finishedAt  = (Get-Date).ToString('o')
        ranBy       = "$env:USERNAME@$env:COMPUTERNAME"
        logPath     = $logPath
    }
    # cancelled: la abortó Stop-DeployQueueItem (POST /api/cancel); el drenador lo pasa a su resultado.
    if ($Outcome) { $r.outcome = $Outcome }
    [pscustomobject]$r | ConvertTo-Json | Set-Content $resultPath -Encoding UTF8
}

function Get-CancelMark {
    # Quién pidió abortar esta orden, si alguien lo pidió (marca cancel\<runId> de Stop-DeployQueueItem).
    if (-not $order -or -not $order.runId) { return $null }
    $marca = Join-Path $dataDir "cancel\$($order.runId)"
    if (Test-Path $marca) { ([string](Get-Content $marca -Raw)).Trim() } else { $null }
}

function Get-RepoVersion {
    param([string]$Repo)
    $m = [regex]::Match([IO.File]::ReadAllText((Join-Path $Repo 'PublishToIIS.psd1')), "ModuleVersion\s*=\s*'(\d+\.\d+\.\d+)'")
    if ($m.Success) { $m.Groups[1].Value } else { '?' }
}

Start-Transcript -Path $logPath -Force | Out-Null
try {
    Import-Module (Join-Path $PSScriptRoot '..\PublishToIIS.psd1') -Force

    $order = Read-PublishOrder -Path $orderPath
    Move-Item -Path $orderPath -Destination "$orderPath.consumed" -Force
    if ($Lane -eq 'dbrefresh' -and $order.kind -ne 'dbrefresh') {
        throw "La tarea de refresco solo ejecuta órdenes dbrefresh (llegó '$($order.kind)')."
    }
    # La orden en curso: la publicación mira en cada cambio de fase si la han cancelado (Start-PublishPhase).
    $env:PUBLISHTOIIS_RUNID = [string]$order.runId
    Write-Host "Orden $($order.runId) ($($order.kind) $($order.environment) $($order.branch))"
    if ($Lane -eq 'publish') {
        # Solo hay una publicación a la vez: una marca de cambio de versión al empezar es de una ejecución muerta.
        Remove-Item (Join-Path $dataDir 'publish-swap.lock') -Force -ErrorAction SilentlyContinue
    }

    if ($order.kind -eq 'update') {
        # Actualización del propio módulo. La cola FIFO del endpoint garantiza que
        # no coincide con un publish; aquí solo hay que traer el código y reinstalar.
        $repo = Get-PublishToIISRepo
        $antes = Get-RepoVersion -Repo $repo
        Update-PublishToIIS -RepoPath $repo
        $despues = Get-RepoVersion -Repo $repo
        $commit = [string](& git -C $repo rev-parse --short HEAD 2>$null)
        Write-Host 'RESULT: OK'
        Write-Result -Status 'ok' -Message "Módulo actualizado en ${env:COMPUTERNAME}: $antes -> $despues ($commit). El listener del endpoint se reinicia para cargar el código nuevo."
        $restartEndpoint = $true
    }
    elseif ($order.kind -eq 'dbrefresh') {
        $plan = Invoke-DbRefreshOrder -Environment $order.environment -TestEmail $order.testEmail `
            -Tables $order.tables -Execute:([bool]$order.execute) -RequestedBy $order.requestedBy -RunId $order.runId
        $sitios = ($plan.sites | ForEach-Object { $_.environment }) -join ', '
        Write-Host 'RESULT: OK'
        $done = if ($order.execute) { "BD $($plan.database) de $($order.environment) refrescada y sanitizada (correo a $($plan.testEmail)) en $($plan.elapsed); sites parados durante el refresco: $sitios." }
                else { "DRY-RUN: plan de refresco de $($plan.database) ($($plan.dataSource)) para $($order.environment); sites que comparten la BD: $sitios. El plan de tablas está en el log." }
        Write-Result -Status 'ok' -Message $done
    }
    elseif ($order.kind -eq 'recycle') {
        $r = Invoke-RecycleOrder -Environment $order.environment
        Write-Host 'RESULT: OK'
        Write-Result -Status 'ok' -Message "App pool $($r.appPool) de $($order.environment) reciclado ($($r.before) -> $($r.after))."
    }
    else {
        $deployArgs = @{
            Environment       = $order.environment
            Branch            = $order.branch
            Execute           = [bool]$order.execute
            OverrideWebconfig = [bool]$order.overrideWebconfig
            RequestedBy       = $order.requestedBy
        }
        # Entorno ad hoc (worktree efimero): la definicion viaja en la propia orden
        if ($order.environmentDef) { $deployArgs.EnvironmentDef = $order.environmentDef }
        # Remoto caido: publicar la rama local sin fetch ni checkout (solo si el repo ya esta en ella)
        if ($order.sinFetch) { $deployArgs.SinFetch = $true }
        Invoke-DeployOrder @deployArgs

        Write-Host 'RESULT: OK'
        $done = if ($order.execute) { "Publicado $($order.branch) en $($order.environment)." }
                else { "DRY-RUN: plan resuelto para $($order.branch) en $($order.environment) (no se ha publicado nada)." }
        Write-Result -Status 'ok' -Message $done
    }
}
catch {
    $cancelada = Get-CancelMark
    if ($order -and $order.runId) { Write-Host "Marca de cancelación $(Join-Path $dataDir "cancel\$($order.runId)"): $([bool]$cancelada)" }
    if ($cancelada) {
        # Abortada a propósito: la publicación se ha parado antes de cambiar la versión, así que el site sigue igual.
        $quien = ($cancelada -split ' ')[0]
        Write-Host "RESULT: CANCELLED - $($_.Exception.Message)"
        Write-Result -Status 'error' -Outcome 'cancelled' -Message "Cancelada por ${quien}: se ha parado en «$($_.Exception.Message)». El site sigue con la versión que tenía."
    }
    else {
        Write-Host "RESULT: ERROR - $($_.Exception.Message)"
        Write-Result -Status 'error' -Message $_.Exception.Message
    }
    exit 1
}
finally {
    Remove-Item Env:PUBLISHTOIIS_RUNID -ErrorAction SilentlyContinue
    if ($restartEndpoint) {
        # Después de escribir el resultado: el listener es quien lo sirve a quien
        # espera fuera, y se queda sin servicio unos segundos. El drenador y esta
        # tarea importan el módulo en cada ejecución, así que no necesitan reinicio.
        try {
            $task = Get-ScheduledTask -TaskName $EndpointTaskName -ErrorAction SilentlyContinue
            if ($task) {
                if ($task.State -eq 'Running') { Stop-ScheduledTask -TaskName $EndpointTaskName }
                Start-Sleep -Seconds 2
                Start-ScheduledTask -TaskName $EndpointTaskName
                Write-Host "Tarea '$EndpointTaskName' reiniciada."
            }
            else {
                Write-Host "No hay tarea '$EndpointTaskName' en esta máquina: nada que reiniciar."
            }
        }
        catch { Write-Host "No se pudo reiniciar '$EndpointTaskName': $($_.Exception.Message)" }
    }
    Stop-Transcript | Out-Null
}
