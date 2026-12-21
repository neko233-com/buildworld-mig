[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^v?\d+\.\d+\.\d+$')]
    [string]$Version,

    [switch]$Publish,
    [switch]$ReplaceExisting,
    [switch]$PruneOtherReleases,

    [ValidateRange(1, 20)]
    [int]$UploadBatchSize = 20,

    [ValidatePattern('^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')]
    [string]$Repository = 'neko233-com/buildworld'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (Test-Path variable:PSNativeCommandUseErrorActionPreference) {
    $PSNativeCommandUseErrorActionPreference = $false
}
$Version = if ($Version.StartsWith('v')) { $Version } else { "v$Version" }
$remote = 'origin'
$sourceBranch = 'main'
$githubRepository = "github.com/$Repository"
$repoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
$output = Join-Path $repoRoot "release\$Version"
. (Join-Path $PSScriptRoot 'release-upload.ps1')
. (Join-Path $PSScriptRoot 'docs-release-policy.ps1')
. (Join-Path $PSScriptRoot 'release-metadata.ps1')
. (Join-Path $PSScriptRoot 'network-read.ps1')

function Assert-Command([string]$Name) {
    if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) {
        throw "Required command is unavailable: $Name"
    }
}

function Invoke-Checked([string]$Command, [string[]]$Arguments) {
    & $Command @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$Command failed with exit code ${LASTEXITCODE}: $($Arguments -join ' ')"
    }
}

function Get-CheckedOutput([string]$Command, [string[]]$Arguments) {
    $result = Invoke-NetworkReadRetry -Read {
        $output = & $Command @Arguments 2>&1
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = @($output) }
    }
    if ($result.ExitCode -ne 0) {
        throw "$Command failed with exit code $($result.ExitCode): $($Arguments -join ' ')`n$($result.Output -join [Environment]::NewLine)"
    }
    return ($result.Output -join [Environment]::NewLine).Trim()
}

function Get-RemoteTagCommit([string]$Tag) {
    $output = Get-CheckedOutput git @('-C', $repoRoot, 'ls-remote', '--tags', $remote, "refs/tags/$Tag", "refs/tags/$Tag^{}")
    $lines = @($output -split '\r?\n' | Where-Object { $_ })
    if ($lines.Count -eq 0) { return $null }
    $peeled = $lines | Where-Object { $_ -match "refs/tags/$([regex]::Escape($Tag))\^\{\}$" } | Select-Object -First 1
    $selected = if ($peeled) { $peeled } else { $lines[0] }
    return (($selected -split '\s+')[0]).Trim()
}

function Assert-ReleaseAssets([string]$Tag, [object[]]$LocalAssets, [bool]$ExpectedDraft) {
    $release = (Get-CheckedOutput gh @(
        'release', 'view', $Tag,
        '--repo', $githubRepository,
        '--json', 'assets,isDraft'
    )) | ConvertFrom-Json
    if ([bool]$release.isDraft -ne $ExpectedDraft) {
        $expectedState = if ($ExpectedDraft) { 'draft' } else { 'published' }
        throw "Release $Tag is not in expected state: $expectedState"
    }
    $remoteAssets = @($release.assets)
    if ($remoteAssets.Count -ne $LocalAssets.Count) {
        throw "Remote release $Tag has $($remoteAssets.Count) assets; expected $($LocalAssets.Count)."
    }
    $remoteByName = @{}
    foreach ($asset in $remoteAssets) {
        $name = [string]$asset.name
        if ($remoteByName.ContainsKey($name)) { throw "Remote release contains duplicate asset: $name" }
        $remoteByName[$name] = $asset
    }
    foreach ($asset in $LocalAssets) {
        if (-not $remoteByName.ContainsKey($asset.Name)) {
            throw "Remote release is missing asset: $($asset.Name)"
        }
        $remoteAsset = $remoteByName[$asset.Name]
        if ([long]$remoteAsset.size -ne $asset.Length) {
            throw "Remote asset size mismatch: $($asset.Name)"
        }
        $localDigest = 'sha256:' + (Get-FileHash -LiteralPath $asset.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        if ([string]$remoteAsset.digest -ne $localDigest) {
            throw "Remote asset digest mismatch: $($asset.Name)"
        }
    }
    return $release
}

foreach ($command in @('git', 'gh', 'go', 'node', 'npm')) {
    Assert-Command $command
}

# This performs every local gate before creating all six platform bundles.
$requestedWhatIf = $WhatIfPreference
try {
    # WhatIf applies only to remote publication. Local gates and package
    # generation must still run normally and produce verifiable output.
    $WhatIfPreference = $false
    & (Join-Path $PSScriptRoot 'release-local.ps1') -Version $Version
    if (-not $?) {
        throw 'Local release build failed.'
    }
} finally {
    $WhatIfPreference = $requestedWhatIf
}

$requiredArchives = @(
    'buildworld-windows-amd64.zip',
    'buildworld-windows-arm64.zip',
    'buildworld-linux-amd64.tar.gz',
    'buildworld-linux-arm64.tar.gz',
    'buildworld-darwin-amd64.tar.gz',
    'buildworld-darwin-arm64.tar.gz'
)
foreach ($name in @($requiredArchives + 'install.ps1' + 'install.sh' + 'release-info.json' + 'checksums.txt')) {
    $path = Join-Path $output $name
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Release output is incomplete: missing $path"
    }
}

$checksumPath = Join-Path $output 'checksums.txt'
$expected = @{}
foreach ($line in Get-Content -LiteralPath $checksumPath) {
    if ($line -notmatch '^(?<hash>[0-9a-f]{64})  (?<name>.+)$') {
        throw "Malformed checksum line: $line"
    }
    if ($expected.ContainsKey($Matches.name)) {
        throw "Duplicate checksum entry: $($Matches.name)"
    }
    $expected[$Matches.name] = $Matches.hash
}

$payloadAssets = @(Get-ChildItem -LiteralPath $output -File | Where-Object { $_.Name -ne 'checksums.txt' } | Sort-Object Name)
if ($payloadAssets.Count -eq 0) {
    throw 'Release output contains no upload assets.'
}
foreach ($asset in $payloadAssets) {
    if (-not $expected.ContainsKey($asset.Name)) {
        throw "Checksum entry missing for $($asset.Name)"
    }
    $actual = (Get-FileHash -LiteralPath $asset.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $expected[$asset.Name]) {
        throw "Checksum mismatch for $($asset.Name)"
    }
}
if ($expected.Count -ne $payloadAssets.Count) {
    throw "checksums.txt contains $($expected.Count) entries, but $($payloadAssets.Count) payload assets exist."
}

foreach ($archive in $requiredArchives) {
    if (@($payloadAssets | Where-Object { $_.Name -eq $archive }).Count -eq 0) {
        throw "Upload asset is missing for $archive"
    }
}
# Each platform archive is published as one release asset alongside the
# installers, metadata and checksums. Older releases that used .partNNN
# assets remain installable through the installers' legacy path.
$uploadAssets = @($payloadAssets + (Get-Item -LiteralPath $checksumPath))
Write-Host "Local release verified: $Version, $($uploadAssets.Count) upload assets."

if (-not $Publish) {
    Write-Host 'Dry run complete. No Git tag, release, asset, or remote setting was changed.'
    return
}

$operation = "publish $Version from local bundles"
$operation += '; publish HTML documentation only if this creates a new release tag'
if ($ReplaceExisting) { $operation += '; replace the existing release/tag if present' }
if ($PruneOtherReleases) { $operation += '; delete every other GitHub Release (source tags remain)' }
if (-not $PSCmdlet.ShouldProcess("$Repository GitHub Releases", $operation)) {
    Write-Host 'Publication preview complete. No remote state was changed.'
    return
}

Invoke-Checked gh @('auth', 'status', '--hostname', 'github.com')
$status = Get-CheckedOutput git @('-C', $repoRoot, 'status', '--porcelain', '--untracked-files=all')
if ($status) {
    throw 'Refusing to publish from a dirty worktree. Commit or remove every source change first.'
}
$branch = Get-CheckedOutput git @('-C', $repoRoot, 'branch', '--show-current')
if ($branch -ne $sourceBranch) {
    throw "Refusing to publish from '$branch'; expected '$sourceBranch'."
}
$allowedRemoteUrls = @(
    "https://github.com/$Repository",
    "https://github.com/$Repository.git",
    "git@github.com:$Repository",
    "git@github.com:$Repository.git",
    "ssh://git@github.com/$Repository",
    "ssh://git@github.com/$Repository.git"
)
$configuredRemoteUrls = @(
    @{ Label = 'fetch'; Arguments = @('-C', $repoRoot, 'remote', 'get-url', '--all', $remote) },
    @{ Label = 'push'; Arguments = @('-C', $repoRoot, 'remote', 'get-url', '--push', '--all', $remote) }
)
foreach ($configuredRemote in $configuredRemoteUrls) {
    $remoteUrlText = Get-CheckedOutput git $configuredRemote.Arguments
    $urls = @($remoteUrlText -split '\r?\n' | Where-Object { $_.Trim() })
    if ($urls.Count -eq 0) {
        throw "Remote '$remote' has no $($configuredRemote.Label) URL."
    }
    foreach ($url in $urls) {
        $normalizedUrl = $url.Trim().TrimEnd('/')
        if (-not ($allowedRemoteUrls -icontains $normalizedUrl)) {
            throw "Remote '$remote' has an unapproved $($configuredRemote.Label) URL: $url"
        }
    }
}

[void](Get-CheckedOutput git @('-C', $repoRoot, 'fetch', '--no-tags', $remote, "+refs/heads/${sourceBranch}:refs/remotes/${remote}/${sourceBranch}"))
$head = Get-CheckedOutput git @('-C', $repoRoot, 'rev-parse', 'HEAD')
$remoteHead = Get-CheckedOutput git @('-C', $repoRoot, 'rev-parse', "refs/remotes/$remote/$sourceBranch")
if ($head -ne $remoteHead) {
    throw "Local HEAD $head does not equal $remote/$sourceBranch $remoteHead. Push reviewed source first."
}
$releaseMetadata = Get-Content -Raw -LiteralPath (Join-Path $output 'release-info.json') | ConvertFrom-Json
if ($releaseMetadata.version -ne $Version -or $releaseMetadata.sourceCommit -ne $head) {
    throw 'Release bundle metadata does not match the tag source; refusing to upload.'
}

$releases = (Get-CheckedOutput gh @('release', 'list', '--repo', $githubRepository, '--limit', '1000', '--json', 'tagName,isDraft')) | ConvertFrom-Json
$releaseExists = @($releases | Where-Object { [string]$_.tagName -eq $Version }).Count -gt 0
$remoteTagCommit = Get-RemoteTagCommit $Version
$publishDocsForNewTag = Test-NewDocsReleaseTag -ExistingTagCommit $remoteTagCommit -ReleaseExists $releaseExists -Repository $Repository
if ($releaseExists -and -not $ReplaceExisting) {
    throw "Release $Version already exists. Re-run with -ReplaceExisting after reviewing the replacement."
}
if ($remoteTagCommit -and $remoteTagCommit -ne $head -and -not $ReplaceExisting) {
    throw "Remote tag $Version points to $remoteTagCommit, not current HEAD $head. Re-run with -ReplaceExisting after review."
}

$notes = Get-ReleaseNotes -Changelog (Get-Content -Raw -LiteralPath (Join-Path $repoRoot 'CHANGELOG.md')) -Version $Version
$stagingTag = "buildworld-staging-$($Version.Substring(1))-$($head.Substring(0, 12))-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
$stagingTagPushed = $false
$stagingReleaseCreated = $false
$cutoverStarted = $false
$publicationComplete = $false
$notesPath = [IO.Path]::GetTempFileName()
try {
    [IO.File]::WriteAllText($notesPath, $notes, [Text.UTF8Encoding]::new($false))
    Invoke-Checked git @('-C', $repoRoot, 'tag', '--annotate', $stagingTag, '--message', "BuildWorld $Version verified staging", $head)
    Invoke-Checked git @('-C', $repoRoot, 'push', $remote, "refs/tags/${stagingTag}:refs/tags/${stagingTag}")
    $stagingTagPushed = $true
    Invoke-Checked gh @(
        'release', 'create', $stagingTag,
        '--repo', $githubRepository,
        '--verify-tag',
        '--draft',
        '--latest=false',
        '--title', "BuildWorld $Version verified staging",
        '--notes-file', $notesPath
    )
    $stagingReleaseCreated = $true

    $batchSize = $UploadBatchSize
    for ($offset = 0; $offset -lt $uploadAssets.Count; $offset += $batchSize) {
        $last = [Math]::Min($offset + $batchSize - 1, $uploadAssets.Count - 1)
        $verifiedBatch = @($uploadAssets[$offset..$last] | ForEach-Object {
            [pscustomobject]@{
                Name = $_.Name
                FullName = $_.FullName
                Length = $_.Length
                SHA256 = 'sha256:' + (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
            }
        })
        Invoke-VerifiedReleaseUpload -Assets $verifiedBatch -Upload {
            param($paths)
            $uploadOutput = & gh release upload $stagingTag --repo $githubRepository @paths 2>&1
            $uploadExitCode = $LASTEXITCODE
            if ($uploadOutput) { Write-Host ($uploadOutput -join [Environment]::NewLine) }
            return $uploadExitCode
        } -ListRemote {
            $release = (Get-CheckedOutput gh @('release', 'view', $stagingTag, '--repo', $githubRepository, '--json', 'assets')) | ConvertFrom-Json
            return @($release.assets)
        }
    }
    [void](Assert-ReleaseAssets $stagingTag $uploadAssets $true)

    # The old public release remains available during the full upload. Only the
    # verified draft reaches this short final-tag cutover.
    $cutoverStarted = $true
    if ($releaseExists) {
        Invoke-Checked gh @('release', 'delete', $Version, '--repo', $githubRepository, '--yes', '--cleanup-tag')
        $remoteTagCommit = $null
    } elseif ($remoteTagCommit -and $remoteTagCommit -ne $head) {
        Invoke-Checked git @('-C', $repoRoot, 'push', $remote, ":refs/tags/$Version")
        $remoteTagCommit = $null
    }

    & git -C $repoRoot rev-parse --verify --quiet "refs/tags/$Version" *> $null
    if ($LASTEXITCODE -eq 0 -and -not $remoteTagCommit) {
        Invoke-Checked git @('-C', $repoRoot, 'tag', '--delete', $Version)
    }
    if (-not $remoteTagCommit) {
        Invoke-Checked git @('-C', $repoRoot, 'tag', '--annotate', $Version, '--message', "BuildWorld $Version", $head)
        Invoke-Checked git @('-C', $repoRoot, 'push', $remote, "refs/tags/${Version}:refs/tags/${Version}")
    }

    Invoke-Checked gh @(
        'release', 'edit', $stagingTag,
        '--repo', $githubRepository,
        '--tag', $Version,
        '--verify-tag',
        '--title', "BuildWorld $Version",
        '--notes-file', $notesPath
    )
    $stagingReleaseCreated = $false
    [void](Assert-ReleaseAssets $Version $uploadAssets $true)
    Invoke-Checked gh @('release', 'edit', $Version, '--repo', $githubRepository, '--draft=false', '--latest')
    [void](Assert-ReleaseAssets $Version $uploadAssets $false)
    $publicationComplete = $true
} catch {
    $failure = $_
    if (-not $cutoverStarted) {
        if ($stagingReleaseCreated) {
            & gh release delete $stagingTag --repo $githubRepository --yes --cleanup-tag *> $null
        } elseif ($stagingTagPushed) {
            & git -C $repoRoot push $remote ":refs/tags/$stagingTag" *> $null
        }
        & git -C $repoRoot tag --delete $stagingTag *> $null
        Write-Warning 'Verified staging publication failed; the existing public release was left untouched.'
    } else {
        Write-Warning "Final release cutover failed after verified staging. Inspect draft/tag '$Version' and '$stagingTag' before retrying."
    }
    throw $failure
} finally {
    if (Test-Path -LiteralPath $notesPath) {
        try { Remove-Item -LiteralPath $notesPath -Force } catch { Write-Warning "Temporary release notes cleanup failed: $notesPath" }
    }
    if ($publicationComplete) {
        if ($stagingTagPushed) {
            & git -C $repoRoot push $remote ":refs/tags/$stagingTag" *> $null
            if ($LASTEXITCODE -ne 0) { Write-Warning "Unable to remove remote staging tag: $stagingTag" }
        }
        & git -C $repoRoot tag --delete $stagingTag *> $null
        if ($LASTEXITCODE -ne 0) { Write-Warning "Unable to remove local staging tag: $stagingTag" }
    }
}

if ($PruneOtherReleases) {
    $releases = (Get-CheckedOutput gh @('release', 'list', '--repo', $githubRepository, '--limit', '1000', '--json', 'tagName')) | ConvertFrom-Json
    foreach ($release in @($releases)) {
        $tag = [string]$release.tagName
        if ($tag -and $tag -ne $Version) {
            Invoke-Checked gh @('release', 'delete', $tag, '--repo', $githubRepository, '--yes')
        }
    }
}

Write-Host "Release published and remotely verified: $Version"

if ($publishDocsForNewTag) {
    try {
        # The parent confirmation includes documentation. Staging tags and
        # replacement releases never trigger public documentation publication.
        & (Join-Path $PSScriptRoot 'publish-docs-local.ps1') -ReleaseTag $Version -Publish -Confirm:$false
        if (-not $?) { throw 'Documentation publisher failed.' }
    } catch {
        throw "Release $Version and its assets are published and verified; the documentation stage failed: $($_.Exception.Message)"
    }
} else {
    Write-Host 'Documentation publication skipped: no new release tag was created for neko233-com/buildworld.'
}
