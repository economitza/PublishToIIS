# Lleva la rama de trabajo de GitHub (claude-mantaining) a la copia del repo en el GitLab de
# RC, donde `main` solo cambia por MR. Las dos historias nacieron por separado y GitLab
# conserva ficheros propios (el .gitlab-ci.yml de Secret Detection), asi que no se pushea la
# rama tal cual: se crea un commit de union cuyo arbol es el de HEAD mas esos ficheros de
# GitLab, con HEAD y la rama de GitLab como padres, y se pushea a la rama de GitLab, que
# avanza siempre sin forzar. La MR de esa rama a `main` la fusiona un Maintainer.
#
#   .\Sync-GitLab.ps1            # sincroniza (lo llama Push-Release.ps1 al terminar)
#   .\Sync-GitLab.ps1 -DryRun    # dice que haria
#
# Idempotente: si la rama de GitLab ya tiene el codigo de HEAD, no hace nada.
[CmdletBinding()]
param(
    [string]$Remote = 'gitlab',
    [string]$Url = 'git@git.rcassociats.com:economitza/customeconomitza/publishtoiis.git',
    [string]$Branch = 'claude-mantaining',
    [string]$Target = 'main',
    # Ficheros que solo viven en GitLab: se toman de su rama destino en cada union.
    [string[]]$GitLabFiles = @('.gitlab-ci.yml'),
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent

function Invoke-Git {
    $out = & git -C $repo @args
    if ($LASTEXITCODE) { throw "git $($args -join ' ') fallo (codigo $LASTEXITCODE)." }
    $out
}
# Devuelve $true si el comando sale con 0 y $false si sale con otro codigo (para --verify, -e, --is-ancestor).
function Test-Git {
    # En PS 5.1, redirigir el stderr de un nativo con Stop lo convierte en excepcion.
    $ErrorActionPreference = 'Continue'
    & git -C $repo @args 2>$null | Out-Null
    $LASTEXITCODE -eq 0
}

if (@(Invoke-Git remote) -notcontains $Remote) {
    Write-Host "Anadiendo el remoto $Remote ($Url)" -ForegroundColor Gray
    if (-not $DryRun) { Invoke-Git remote add $Remote $Url | Out-Null }
}
if (-not $DryRun -or (@(Invoke-Git remote) -contains $Remote)) { Invoke-Git fetch -q $Remote | Out-Null }

$head = (Invoke-Git rev-parse HEAD).Trim()
$rama = "$Remote/$Branch"
$destino = "$Remote/$Target"
$hayRama = Test-Git rev-parse --verify -q "refs/remotes/$rama"
if (-not (Test-Git rev-parse --verify -q "refs/remotes/$destino")) { throw "No existe ${destino}: el repo de GitLab no tiene rama $Target." }

# Arbol esperado: el de HEAD mas los ficheros propios de GitLab, en un indice temporal.
$indice = Join-Path $env:TEMP ("sync-gitlab-{0}.idx" -f [guid]::NewGuid().ToString('N'))
$antes = $env:GIT_INDEX_FILE
try {
    $env:GIT_INDEX_FILE = $indice
    Invoke-Git read-tree $head | Out-Null
    foreach ($f in $GitLabFiles) {
        if (Test-Git cat-file -e "${destino}:$f") {
            $blob = (Invoke-Git rev-parse "${destino}:$f").Trim()
            Invoke-Git update-index --add --cacheinfo "100644,$blob,$f" | Out-Null
        }
    }
    $arbol = (Invoke-Git write-tree).Trim()
} finally {
    $env:GIT_INDEX_FILE = $antes
    Remove-Item $indice -Force -ErrorAction SilentlyContinue
}

if ($hayRama) {
    $arbolRama = (Invoke-Git rev-parse "${rama}^{tree}").Trim()
    if ($arbolRama -eq $arbol -and (Test-Git merge-base --is-ancestor $head $rama)) {
        Write-Host "GitLab ($rama) ya tiene el codigo de HEAD: nada que hacer." -ForegroundColor Green
        return
    }
}

# Padres: HEAD, la rama de GitLab (el push avanza sin forzar) y `main` si aun no esta dentro.
$padres = @($head)
if ($hayRama) { $padres += (Invoke-Git rev-parse $rama).Trim() }
$base = if ($hayRama) { $rama } else { $head }
if (-not (Test-Git merge-base --is-ancestor $destino $base)) { $padres += (Invoke-Git rev-parse $destino).Trim() }

$psd1 = [IO.File]::ReadAllText((Join-Path $repo 'PublishToIIS.psd1'))
$version = [regex]::Match($psd1, "ModuleVersion\s*=\s*'([\d.]+)'").Groups[1].Value
$corto = $head.Substring(0, 7)
$mensaje = "merge: PublishToIIS v$version de GitHub ($corto) en GitLab`n`nArbol de $corto mas los ficheros propios de GitLab ($($GitLabFiles -join ', '))."

if ($DryRun) {
    Write-Host "Haria un commit de union de $($padres.Count) padres y lo pushearia a $rama (v$version, $corto)." -ForegroundColor Yellow
    return
}
$argsPadres = foreach ($p in $padres) { '-p'; $p }
$commit = (Invoke-Git commit-tree $arbol @argsPadres -m $mensaje).Trim()
Invoke-Git push -q $Remote "${commit}:refs/heads/$Branch" | Out-Null
Write-Host "GitLab: $rama -> $($commit.Substring(0, 7)) (v$version)." -ForegroundColor Green

$web = $Url -replace '^git@([^:]+):(.+?)(\.git)?$', 'https://$1/$2'
Write-Host "Para llevarlo a ${Target}: la MR abierta desde $Branch recoge el commit sola; si no hay ninguna, $web/-/merge_requests/new?merge_request%5Bsource_branch%5D=$Branch" -ForegroundColor Gray
