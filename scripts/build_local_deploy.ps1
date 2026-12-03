#!/usr/bin/env pwsh
#requires -Version 7.0
<#
.SYNOPSIS
	Build yabai and swap the result over the Homebrew binary.

.DESCRIPTION
	Signs bin/yabai, replaces the artifact /opt/homebrew/bin/yabai resolves to, and restarts the
	service. The original binary is kept under $HOME/.local/state/yabai-local-deploy so -Restore
	can put it back.

	The Accessibility grant is keyed to the code signature, so prefer a real signing identity.
	Ad-hoc signing changes the cdhash on every build, which prompts again each time.

.PARAMETER Restore
	Put the saved Homebrew binary back instead of deploying.

.PARAMETER SkipBuild
	Deploy the existing bin/yabai without running make.

.PARAMETER AllowDirty
	Deploy even with uncommitted changes.

.PARAMETER NoRestart
	Replace the binary but leave the running instance alone.

.PARAMETER SigningIdentity
	Codesigning identity. Defaults to the first available.

.PARAMETER RepositoryPath
	Repository root. Defaults to the parent directory of this script.

.EXAMPLE
	pwsh ./scripts/build_local_deploy.ps1 -Restore
#>

[CmdletBinding(DefaultParameterSetName = 'Deploy')]
param(
	[Parameter(ParameterSetName = 'Restore', Mandatory)]
	[switch] $Restore,

	[Parameter(ParameterSetName = 'Deploy')]
	[switch] $SkipBuild,

	[Parameter(ParameterSetName = 'Deploy')]
	[switch] $AllowDirty,

	[switch] $NoRestart,

	[Parameter(ParameterSetName = 'Deploy')]
	[string] $SigningIdentity,

	[string] $RepositoryPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:ServiceLabel = 'com.asmvik.yabai'
$script:SigningIdentifier = 'com.asmvik.yabai'
$script:BackupFile = Join-Path $HOME '.local/state/yabai-local-deploy/yabai-brew-original'
$script:RepositoryRoot = if ($RepositoryPath) { (Resolve-Path -LiteralPath $RepositoryPath).Path } else { Split-Path -Parent $PSScriptRoot }
$script:BuildPath = Join-Path $script:RepositoryRoot 'bin/yabai'

function Write-Step {
	param([string] $Message)

	Write-Host ''
	Write-Host "==> $Message" -ForegroundColor Cyan
}

function Write-Note {
	param([string] $Message)

	Write-Host "    $Message"
}

function Write-Caution {
	param([string] $Message)

	Write-Host "    $Message" -ForegroundColor Yellow
}

function Invoke-Native {
	param([string] $FilePath, [string[]] $Arguments, [switch] $Capture)

	if (-not $Capture) {
		& $FilePath @Arguments
		if ($LASTEXITCODE -ne 0) { throw "Command failed (exit $LASTEXITCODE): $FilePath $($Arguments -join ' ')" }
		return
	}

	$result = & $FilePath @Arguments 2>&1
	if ($LASTEXITCODE -ne 0) {
		$result | Where-Object { $_ } | ForEach-Object { Write-Note $_ }
		throw "Command failed (exit $LASTEXITCODE): $FilePath $($Arguments -join ' ')"
	}

	return $result
}

function Get-Sha256 {
	param([string] $Path)

	return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash
}

function Get-UserId {
	return (Invoke-Native id @('-u') -Capture).Trim()
}

function Get-ServiceInfo {
	$output = & /bin/launchctl print "gui/$(Get-UserId)/$script:ServiceLabel" 2>&1
	if ($LASTEXITCODE -ne 0) { return $null }

	$text = $output | Out-String
	return [pscustomobject]@{
		Pid          = if ($text -match 'pid = (\d+)') { [int] $Matches[1] } else { $null }
		State        = if ($text -match 'state = (\S+)') { $Matches[1] } else { 'unknown' }
		LastExitCode = if ($text -match 'last exit code = (.+)') { $Matches[1].Trim() } else { 'unknown' }
	}
}

function Get-BrewTarget {
	$prefix = (& brew --prefix).Trim()
	if ($LASTEXITCODE -ne 0) { throw 'brew --prefix failed; is Homebrew installed?' }

	$link = Join-Path $prefix 'bin/yabai'
	if (-not (Test-Path -LiteralPath $link)) { throw "No Homebrew yabai at '$link'." }

	$target = (& /usr/bin/readlink -f $link).Trim()
	if ($LASTEXITCODE -ne 0 -or -not $target) { $target = (Get-Item -LiteralPath $link).FullName }

	return [pscustomobject]@{ Link = $link; Target = $target }
}

function Get-Identity {
	if ($SigningIdentity) { return $SigningIdentity }

	$found = & /usr/bin/security find-identity -v -p codesigning 2>&1 | Select-String -Pattern '"(.+)"' | Select-Object -First 1
	if ($found) { return $found.Matches[0].Groups[1].Value }
}

function Install-Binary {
	param([string] $Source, [string] $Destination)

	# Rename within the directory so the swap is never half-written and a running instance keeps
	# its old inode.
	$staged = "$Destination.incoming"
	Copy-Item -LiteralPath $Source -Destination $staged -Force
	Invoke-Native /bin/chmod @('0555', $staged)
	Invoke-Native /bin/mv @('-f', $staged, $Destination)
}

function Restart-Service {
	if (-not (Get-ServiceInfo)) {
		Write-Caution "launchd service '$script:ServiceLabel' is not bootstrapped; run: yabai --start-service"
		return $false
	}

	Invoke-Native /bin/launchctl @('kickstart', '-k', "gui/$(Get-UserId)/$script:ServiceLabel")

	$deadline = (Get-Date).AddSeconds(10)
	$service = $null
	while ((Get-Date) -lt $deadline) {
		$service = Get-ServiceInfo
		if ($service.Pid) {
			Write-Note "yabai is running (pid $($service.Pid))"
			return $true
		}
		Start-Sleep -Milliseconds 200
	}

	Write-Caution "Service did not stay up (state: $($service.State), last exit code: $($service.LastExitCode))."
	Get-Content "/tmp/yabai_$env:USER.err.log" -Tail 10 -ErrorAction SilentlyContinue |
		Where-Object { $_ } | ForEach-Object { Write-Caution "  $_" }
	return $false
}

function Show-AccessibilityHelp {
	param([string] $BinaryPath)

	# tccd cannot re-prompt for a bare command line tool, so this has to be done by hand.
	Write-Host ''
	Write-Caution 'Accessibility must be granted by hand:'
	Write-Caution '  1. System Settings > Privacy & Security > Accessibility'
	Write-Caution "  2. Add '$BinaryPath' and switch it on"
	Write-Caution "  3. launchctl kickstart -k gui/$(Get-UserId)/$script:ServiceLabel"
	Write-Caution "Roll back with: pwsh '$PSCommandPath' -Restore"

	if ($IsInteractiveHost -and (Read-Host 'Open Accessibility settings now? [y/N]') -match '^(y|yes)$') {
		Start-Process 'x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility' | Out-Null
	}
}

function Test-Daemon {
	param([string] $BinaryPath)

	Write-Step 'Smoke testing'

	# The socket appears slightly after launchd reports a pid, so poll instead of failing a slow start.
	$deadline = (Get-Date).AddSeconds(15)
	do {
		Start-Sleep -Milliseconds 300
		$spaces = & $BinaryPath -m query --spaces 2>&1
	} while (($LASTEXITCODE -ne 0) -and ((Get-Date) -lt $deadline))

	if ($LASTEXITCODE -ne 0) {
		Write-Caution "Daemon did not answer within 15 seconds: $(($spaces | Out-String).Trim())"
		$log = "/tmp/yabai_$env:USER.err.log"
		if ((Test-Path -LiteralPath $log) -and (Select-String -LiteralPath $log -Pattern 'could not access accessibility features' -Quiet)) {
			Show-AccessibilityHelp $BinaryPath
		}
		return $false
	}

	Write-Note "yabai answered with $(@($spaces | ConvertFrom-Json).Count) space(s)"
	return $true
}

function Assert-RepositoryState {
	Write-Step 'Checking repository'

	$branch = (Invoke-Native git @('-C', $script:RepositoryRoot, 'rev-parse', '--abbrev-ref', 'HEAD') -Capture).Trim()
	$commit = (Invoke-Native git @('-C', $script:RepositoryRoot, 'log', '-1', '--pretty=%h %s') -Capture).Trim()
	Write-Note "$branch @ $commit"

	# This script and the build output are expected to be untracked.
	$dirty = @(Invoke-Native git @('-C', $script:RepositoryRoot, 'status', '--porcelain') -Capture) |
		Where-Object { $_ } |
		Where-Object { $_ -notmatch 'build_local_deploy\.ps1$' -and $_ -notmatch '^\?\?\s*bin/' }

	if (@($dirty).Count -eq 0) { return }
	if (-not $AllowDirty) { throw "@($($dirty.Count)) uncommitted change(s); commit, stash, or pass -AllowDirty." }
	Write-Caution "$(@($dirty).Count) uncommitted change(s); deploying anyway."
}

function Invoke-Build {
	if ($SkipBuild) {
		Write-Step 'Skipping build'
		return
	}

	Write-Step 'Building'
	Push-Location -LiteralPath $script:RepositoryRoot
	try {
		Invoke-Native /usr/bin/make @('install')
	} finally {
		Pop-Location
	}
}

function Invoke-Deploy {
	$brew = Get-BrewTarget
	if (-not (Test-Path -LiteralPath $script:BuildPath)) { throw "Build artifact '$script:BuildPath' is missing." }

	Write-Step 'Signing'
	$identity = Get-Identity
	Invoke-Native /usr/bin/codesign @('--force', '--sign', ($identity ?? '-'), '--identifier', $script:SigningIdentifier, $script:BuildPath)
	if ($identity) {
		Write-Note "Identity: $identity"
	} else {
		Write-Caution 'No signing identity; ad-hoc signed, so Accessibility is needed again after every build.'
	}

	Write-Step 'Installing over the Homebrew binary'
	if (-not (Test-Path -LiteralPath (Split-Path -Parent $script:BackupFile))) {
		New-Item -ItemType Directory -Path (Split-Path -Parent $script:BackupFile) -Force | Out-Null
	}
	if (-not (Test-Path -LiteralPath $script:BackupFile)) {
		Copy-Item -LiteralPath $brew.Target -Destination $script:BackupFile -Force
		Write-Note "Saved original to $script:BackupFile"
	}

	Install-Binary -Source $script:BuildPath -Destination $brew.Target
	if ((Get-Sha256 $script:BuildPath) -ne (Get-Sha256 $brew.Target)) { throw 'Deployed hash mismatch.' }
	Write-Note "$($brew.Link) reports $((Invoke-Native $brew.Link @('--version') -Capture).Trim())"

	if ($NoRestart) {
		Write-Caution 'Left the running instance alone (-NoRestart); it still uses the previous binary.'
		return
	}

	Write-Step 'Restarting'
	if ((Restart-Service) -and -not (Test-Daemon -BinaryPath $brew.Link)) {
		throw 'yabai is not usable after deployment.'
	}
}

function Invoke-Restore {
	if (-not (Test-Path -LiteralPath $script:BackupFile)) { throw "No backup at '$script:BackupFile'." }
	$brew = Get-BrewTarget

	Write-Step 'Restoring the Homebrew binary'
	Install-Binary -Source $script:BackupFile -Destination $brew.Target
	Write-Note "$($brew.Link) reports $((Invoke-Native $brew.Link @('--version') -Capture).Trim())"

	if ($NoRestart) { return }

	Write-Step 'Restarting'
	if ((Restart-Service) -and -not (Test-Daemon -BinaryPath $brew.Link)) {
		throw 'yabai is not usable after restore.'
	}
}

if (-not $IsMacOS) { throw 'This script only runs on macOS.' }
if (-not (Test-Path -LiteralPath (Join-Path $script:RepositoryRoot 'makefile'))) {
	throw "'$script:RepositoryRoot' does not look like the yabai repository."
}

if ($Restore) {
	Invoke-Restore
} else {
	Assert-RepositoryState
	Invoke-Build
	Invoke-Deploy
}

Write-Host ''
Write-Host 'Done.' -ForegroundColor Green
if (-not $Restore) {
	Write-Caution 'Homebrew no longer tracks this file; `brew upgrade yabai` will overwrite it.'
}
