param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^v?\d+\.\d+\.\d+$')]
    [string]$Version
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (Test-Path variable:PSNativeCommandUseErrorActionPreference) {
    $PSNativeCommandUseErrorActionPreference = $false
}

$Version = if ($Version.StartsWith('v')) { $Version } else { "v$Version" }
. (Join-Path $PSScriptRoot 'release-metadata.ps1')
. (Join-Path $PSScriptRoot 'release-archive.ps1')
$repoRoot = [IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
$sourceCommit = (& git -C $repoRoot rev-parse HEAD).Trim()
if ($LASTEXITCODE -ne 0) { throw 'Cannot resolve release source commit.' }
$sourceStatus = & git -C $repoRoot status --porcelain --untracked-files=all
if ($LASTEXITCODE -ne 0 -or $sourceStatus) { throw 'Release packaging requires a clean, committed source tree.' }
[void](Get-ReleaseNotes -Changelog (Get-Content -Raw -LiteralPath (Join-Path $repoRoot 'CHANGELOG.md')) -Version $Version)
$releaseRoot = [IO.Path]::GetFullPath((Join-Path $repoRoot 'release'))
$output = [IO.Path]::GetFullPath((Join-Path $releaseRoot $Version))
$stagingOutput = [IO.Path]::GetFullPath((Join-Path $releaseRoot ('.staging-' + $Version + '-' + [guid]::NewGuid().ToString('N'))))
$webRoot = Join-Path $repoRoot 'web'
$gnuTar = Resolve-ReleaseGnuTar
$targets = @(
    @{ Os = 'windows'; Arch = 'amd64'; Archive = 'zip' },
    @{ Os = 'windows'; Arch = 'arm64'; Archive = 'zip' },
    @{ Os = 'linux'; Arch = 'amd64'; Archive = 'tar.gz' },
    @{ Os = 'linux'; Arch = 'arm64'; Archive = 'tar.gz' },
    @{ Os = 'darwin'; Arch = 'amd64'; Archive = 'tar.gz' },
    @{ Os = 'darwin'; Arch = 'arm64'; Archive = 'tar.gz' }
)

function Assert-ChildPath([string]$Path, [string]$Parent, [string]$Label) {
    $resolvedPath = [IO.Path]::GetFullPath($Path)
    $resolvedParent = [IO.Path]::GetFullPath($Parent).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    if (-not $resolvedPath.StartsWith($resolvedParent + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Unsafe $Label path: $resolvedPath"
    }
    return $resolvedPath
}

function Remove-SafeDirectory([string]$Path, [string]$Parent, [string]$Label) {
    $safePath = Assert-ChildPath $Path $Parent $Label
    if (Test-Path -LiteralPath $safePath) {
        Remove-Item -LiteralPath $safePath -Recurse -Force
    }
}

function Remove-SafeFile([string]$Path, [string]$Parent, [string]$Label) {
    $safePath = Assert-ChildPath $Path $Parent $Label
    if (Test-Path -LiteralPath $safePath) {
        Remove-Item -LiteralPath $safePath -Force
    }
}

function New-UnixReleaseArchive([string]$Stage, [string]$Archive) {
    if (-not (Test-Path -LiteralPath $gnuTar -PathType Leaf)) {
        throw "GNU tar is required to preserve executable modes: $gnuTar"
    }

    $temporaryTar = Assert-ChildPath "$Archive.tmp.tar" $stagingOutput 'temporary tar archive'
    # Git for Windows GNU tar treats backslashes in -C paths as escapes. Use
    # slash-normalized absolute paths for every tar operand while retaining the
    # native paths for PowerShell/.NET file operations and safety checks.
    $tarStage = $Stage.Replace('\', '/')
    $tarTemporary = $temporaryTar.Replace('\', '/')
    $binaries = @('./buildworld', './buildworld-server', './buildworld-worker', './apply-update.sh')
    try {
        & $gnuTar --force-local --format=ustar '--mode=u=rwX,go=rX' `
            '--exclude=./buildworld' '--exclude=./buildworld-server' '--exclude=./buildworld-worker' '--exclude=./apply-update.sh' `
            -C $tarStage -cf $tarTemporary .
        if ($LASTEXITCODE -ne 0) {
            throw "tar content archive failed with exit code $LASTEXITCODE"
        }

        & $gnuTar --force-local --format=ustar '--mode=u=rwx,go=rx' -C $tarStage -rf $tarTemporary @binaries
        if ($LASTEXITCODE -ne 0) {
            throw "tar executable append failed with exit code $LASTEXITCODE"
        }

        $sourceStream = $null
        $targetStream = $null
        $gzipStream = $null
        try {
            $sourceStream = [IO.File]::OpenRead($temporaryTar)
            $targetStream = [IO.File]::Create($Archive)
            $gzipStream = [IO.Compression.GZipStream]::new(
                $targetStream,
                [IO.Compression.CompressionLevel]::Optimal,
                $false
            )
            $sourceStream.CopyTo($gzipStream)
        } finally {
            if ($null -ne $gzipStream) { $gzipStream.Dispose() }
            if ($null -ne $sourceStream) { $sourceStream.Dispose() }
            if ($null -ne $targetStream) { $targetStream.Dispose() }
        }

        Assert-GzipMatchesTar $Archive $temporaryTar
        Assert-ReleaseTarModes $gnuTar $temporaryTar
    } finally {
        Remove-SafeFile $temporaryTar $stagingOutput 'temporary tar cleanup'
    }
}

[void](Assert-ChildPath $output $releaseRoot 'release output')
[void](Assert-ChildPath $stagingOutput $releaseRoot 'release staging')

$previousGoos = [Environment]::GetEnvironmentVariable('GOOS', 'Process')
$previousGoarch = [Environment]::GetEnvironmentVariable('GOARCH', 'Process')
$previousCgoEnabled = [Environment]::GetEnvironmentVariable('CGO_ENABLED', 'Process')
$committed = $false

try {
    Remove-Item Env:GOOS, Env:GOARCH -ErrorAction SilentlyContinue
    & (Join-Path $PSScriptRoot 'verify-local.ps1')
    if (-not $?) {
        throw 'Local verification failed.'
    }
    & (Join-Path $PSScriptRoot 'verify-runtime-local.ps1') -Version $Version
    if (-not $?) { throw 'Isolated runtime verification failed; release packaging is forbidden.' }
    $goVersion = (& go version).Trim()
    if ($LASTEXITCODE -ne 0) { throw 'Cannot resolve Go toolchain version.' }
    $releaseMetadata = New-ReleaseMetadata -Version $Version -SourceCommit $sourceCommit -GoVersion $goVersion

    # Release binaries use the repository's pure-Go SQLite driver. Force CGO
    # off so inherited developer settings cannot require host/cross C toolchains
    # or silently produce platform-dependent release binaries.
    $env:CGO_ENABLED = '0'

    New-Item -ItemType Directory -Force -Path $stagingOutput | Out-Null
    $assets = [System.Collections.Generic.List[string]]::new()
    $packagingClock = [Diagnostics.Stopwatch]::StartNew()
    $targetIndex = 0
    foreach ($target in $targets) {
        $targetIndex++
        $os = $target.Os
        $arch = $target.Arch
        $extension = if ($os -eq 'windows') { '.exe' } else { '' }
        $stage = Assert-ChildPath (Join-Path $stagingOutput "stage-$os-$arch") $stagingOutput 'target staging'
        $archive = Assert-ChildPath (Join-Path $stagingOutput "buildworld-$os-$arch.$($target.Archive)") $stagingOutput 'target archive'
        $targetLabel = "[$targetIndex/$($targets.Count)] $os/$arch"
        $phaseClock = [Diagnostics.Stopwatch]::StartNew()
        Write-Host "$targetLabel Building CLI, server and worker ..."
        New-Item -ItemType Directory -Force -Path (Join-Path $stage 'web') | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $stage 'sdk\pipeline') | Out-Null
        [IO.File]::WriteAllText((Join-Path $stage 'release-info.json'), ($releaseMetadata | ConvertTo-Json -Depth 3), [Text.UTF8Encoding]::new($false))
        [IO.File]::WriteAllText((Join-Path $stage 'buildworld-worker.release-info.json'), ($releaseMetadata | ConvertTo-Json -Depth 3), [Text.UTF8Encoding]::new($false))
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'apply-update.sh') -Destination (Join-Path $stage 'apply-update.sh') -Force
        $env:GOOS = $os
        $env:GOARCH = $arch
        $ldflags = "-s -w -X github.com/neko233-com/buildworld/internal/buildinfo.Version=$Version"

        Push-Location $repoRoot
        try {
            # Build the shared dependency graph once, then preserve the public binary names.
            & go build -trimpath -buildvcs=false -ldflags $ldflags -o $stage ./cmd/cli ./cmd/server ./cmd/worker
            if ($LASTEXITCODE -ne 0) { throw "CLI/server/worker build failed for $os/$arch with exit code $LASTEXITCODE" }
        } finally {
            Pop-Location
        }

        Move-Item -LiteralPath (Join-Path $stage "cli$extension") -Destination (Join-Path $stage "buildworld$extension")
        Move-Item -LiteralPath (Join-Path $stage "server$extension") -Destination (Join-Path $stage "buildworld-server$extension")
        Move-Item -LiteralPath (Join-Path $stage "worker$extension") -Destination (Join-Path $stage "buildworld-worker$extension")
        Write-Host ('{0} Compiled in {1:F1}s. Assembling and compressing bundle ...' -f $targetLabel, $phaseClock.Elapsed.TotalSeconds)
        $phaseClock.Restart()

        Copy-Item -Path (Join-Path $webRoot 'dist') -Destination (Join-Path $stage 'web') -Recurse -Force
        Copy-Item -Path (Join-Path $repoRoot 'sdk\pipeline\*') -Destination (Join-Path $stage 'sdk\pipeline') -Recurse -Force
        foreach ($required in @(
            (Join-Path $stage "buildworld$extension"),
            (Join-Path $stage "buildworld-server$extension"),
            (Join-Path $stage "buildworld-worker$extension"),
            (Join-Path $stage 'apply-update.sh'),
            (Join-Path $stage 'release-info.json'),
            (Join-Path $stage 'web\dist\index.html'),
            (Join-Path $stage 'web\dist\script-api.html'),
            (Join-Path $stage 'sdk\pipeline\index.d.ts'),
            (Join-Path $stage 'sdk\pipeline\index.js'),
            (Join-Path $stage 'sdk\pipeline\package.json')
        )) {
            if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
                throw "Release layout is incomplete for $os/${arch}: missing $required"
            }
        }

        if ($target.Archive -eq 'zip') {
            [IO.Compression.ZipFile]::CreateFromDirectory($stage, $archive, [IO.Compression.CompressionLevel]::Optimal, $false)
        } else {
            New-UnixReleaseArchive $stage $archive
        }
        $assets.Add($archive)
        Remove-SafeDirectory $stage $stagingOutput 'target staging cleanup'
        Write-Host ('{0} Bundle ready in {1:F1}s.' -f $targetLabel, $phaseClock.Elapsed.TotalSeconds)
    }

    Copy-Item (Join-Path $PSScriptRoot 'install.ps1') (Join-Path $stagingOutput 'install.ps1') -Force
    Copy-Item (Join-Path $PSScriptRoot 'install.sh') (Join-Path $stagingOutput 'install.sh') -Force
    $assets.Add((Join-Path $stagingOutput 'install.ps1'))
    $assets.Add((Join-Path $stagingOutput 'install.sh'))
    $metadataPath = Join-Path $stagingOutput 'release-info.json'
    [IO.File]::WriteAllText($metadataPath, ($releaseMetadata | ConvertTo-Json -Depth 3), [Text.UTF8Encoding]::new($false))
    $assets.Add($metadataPath)
    $finalCommit = (& git -C $repoRoot rev-parse HEAD).Trim()
    $sourceStatus = & git -C $repoRoot status --porcelain --untracked-files=all
    if ($LASTEXITCODE -ne 0 -or $sourceStatus -or $finalCommit -ne $sourceCommit) { throw 'Source changed during packaging; refusing to finalize release assets.' }

    $checksums = foreach ($asset in $assets) {
        "{0}  {1}" -f (Get-FileHash -LiteralPath $asset -Algorithm SHA256).Hash.ToLowerInvariant(), (Split-Path $asset -Leaf)
    }
    $checksumPath = Join-Path $stagingOutput 'checksums.txt'
    [IO.File]::WriteAllLines($checksumPath, $checksums, [Text.UTF8Encoding]::new($false))

    $backupOutput = Assert-ChildPath (Join-Path $releaseRoot ('.backup-' + $Version + '-' + [guid]::NewGuid().ToString('N'))) $releaseRoot 'release backup'
    $hasBackup = $false
    try {
        if (Test-Path -LiteralPath $output) {
            Move-Item -LiteralPath $output -Destination $backupOutput
            $hasBackup = $true
        }
        try {
            Move-Item -LiteralPath $stagingOutput -Destination $output
        } catch {
            if ($hasBackup -and -not (Test-Path -LiteralPath $output)) {
                Move-Item -LiteralPath $backupOutput -Destination $output
                $hasBackup = $false
            }
            throw
        }
        $committed = $true
        if ($hasBackup) {
            try {
                Remove-SafeDirectory $backupOutput $releaseRoot 'release backup cleanup'
                $hasBackup = $false
            } catch {
                Write-Warning "New release is active, but the previous release backup could not be removed: $backupOutput"
            }
        }
    } finally {
        if (-not $committed -and $hasBackup -and -not (Test-Path -LiteralPath $output)) {
            Move-Item -LiteralPath $backupOutput -Destination $output
        }
    }

    Write-Host ('Release assets are ready in {0} (packaging and checksums: {1:F1}s)' -f $output, $packagingClock.Elapsed.TotalSeconds)
    Get-ChildItem -LiteralPath $output -File | Select-Object Name, Length
} finally {
    if ($null -eq $previousGoos) { Remove-Item Env:GOOS -ErrorAction SilentlyContinue } else { $env:GOOS = $previousGoos }
    if ($null -eq $previousGoarch) { Remove-Item Env:GOARCH -ErrorAction SilentlyContinue } else { $env:GOARCH = $previousGoarch }
    if ($null -eq $previousCgoEnabled) { Remove-Item Env:CGO_ENABLED -ErrorAction SilentlyContinue } else { $env:CGO_ENABLED = $previousCgoEnabled }
    if (-not $committed -and (Test-Path -LiteralPath $stagingOutput)) {
        Remove-SafeDirectory $stagingOutput $releaseRoot 'failed release staging cleanup'
    }
}
