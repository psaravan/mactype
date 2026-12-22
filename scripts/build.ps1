<#
.SYNOPSIS
    Fetches the pinned dependencies, builds them, and builds MacType.
.DESCRIPTION
    Dependency commits are pinned in scripts/deps.json. Sources go to deps/src
    and static libraries to lib/, both of which are ignored by git.
    Needs git and Visual Studio 2022 with the "Desktop development with C++"
    workload.
.EXAMPLE
    ./scripts/build.ps1 -Platform x64
.EXAMPLE
    ./scripts/build.ps1 -Platform Win32 -SkipDeps
#>
param(
    [ValidateSet('Win32', 'x64')]
    [string]$Platform = 'x64',
    # Reuse the libraries already in lib/.
    [switch]$SkipDeps
)

$ErrorActionPreference = 'Stop'
$toolset = 'v143'
# This configuration hooks with Detours, so EasyHook is not needed.
$configuration = 'Rel+Detours'

$root = Split-Path -Parent $PSScriptRoot
$srcDir = Join-Path $root 'deps\src'
$libDir = Join-Path $root 'lib'
$suffix = if ($Platform -eq 'x64') { '64' } else { '' }

function Invoke-Native {
    param([string]$Command, [string[]]$Arguments)
    & $Command @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$Command failed with exit code $LASTEXITCODE"
    }
}

function Get-VisualStudioPath {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (-not (Test-Path $vswhere)) { throw 'Visual Studio 2022 was not found.' }
    $path = & $vswhere -products * -version '[17.0,18.0)' -latest `
        -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
        -property installationPath
    if (-not $path) { throw 'Visual Studio 2022 with the C++ tools was not found.' }
    return $path
}

function Get-Dependency {
    param([string]$Name, $Pin)
    $dir = Join-Path $srcDir $Name
    if (-not (Test-Path (Join-Path $dir '.git'))) {
        Invoke-Native git @('init', '--quiet', $dir)
        Invoke-Native git @('-C', $dir, 'remote', 'add', 'origin', $Pin.url)
    }
    $head = (& git -C $dir rev-parse --quiet --verify HEAD) -join ''
    if ($head -ne $Pin.commit) {
        Invoke-Native git @('-C', $dir, 'fetch', '--quiet', '--depth', '1', 'origin', $Pin.commit)
        Invoke-Native git @('-C', $dir, 'checkout', '--quiet', '--detach', $Pin.commit)
    }
    Write-Host "$Name at $($Pin.commit)"
}

function Invoke-MSBuild {
    param([string]$Project, [string]$Config, [string[]]$Extra = @())
    Invoke-Native $msbuild (@(
        $Project, '/m', '/nologo', '/v:minimal', '/t:Build',
        "/p:Configuration=$Config", "/p:Platform=$Platform", "/p:PlatformToolset=$toolset"
    ) + $Extra)
}

# Builds a static library project and copies the result to lib/$LibName.
function Build-Library {
    param([string]$Project, [string]$Config, [string]$TargetName, [string]$LibName)
    $out = Join-Path $root "deps\out\$TargetName-$Platform"
    Invoke-MSBuild $Project $Config @(
        "/p:OutDir=$out/", "/p:TargetName=$TargetName", '/p:WindowsTargetPlatformVersion=10.0'
    )
    Copy-Item (Join-Path $out "$TargetName.lib") (Join-Path $libDir $LibName) -Force
}

function Build-Detours {
    $arch = if ($Platform -eq 'x64') { 'x64' } else { 'x86' }
    $dir = Join-Path $srcDir 'Detours'
    $script = Join-Path $root "deps\build-detours-$arch.cmd"
    @(
        '@echo off'
        "call `"$vsPath\VC\Auxiliary\Build\vcvarsall.bat`" $arch || exit /b 1"
        "cd /d `"$dir\src`" || exit /b 1"
        "set DETOURS_TARGET_PROCESSOR=$($arch.ToUpper())"
        'nmake /nologo'
    ) | Set-Content -Path $script -Encoding Default
    Invoke-Native $script
    Copy-Item (Join-Path $dir "lib.$arch\detours.lib") (Join-Path $libDir "detours$suffix.lib") -Force
}

$vsPath = Get-VisualStudioPath
$msbuild = Join-Path $vsPath 'MSBuild\Current\Bin\MSBuild.exe'

if (-not $SkipDeps) {
    New-Item -ItemType Directory -Force $srcDir, $libDir | Out-Null
    $pins = Get-Content (Join-Path $PSScriptRoot 'deps.json') -Raw | ConvertFrom-Json
    foreach ($pin in $pins.PSObject.Properties) { Get-Dependency $pin.Name $pin.Value }

    Build-Library "$srcDir\freetype\builds\windows\vc2010\freetype.vcxproj" 'Release Static' 'freetype' "freetype$suffix.lib"
    Build-Library "$srcDir\IniParser\IniParser\IniParser.vcxproj" 'Release' 'iniparser' "iniparser$suffix.lib"
    if ($Platform -eq 'Win32') {
        Build-Library "$srcDir\wow64ext\src\wow64ext.vcxproj" 'Release' 'wow64ext' 'wow64ext.lib'
    }
    Build-Detours
}

$env:FREETYPE_PATH = Join-Path $srcDir 'freetype'
$env:INI_PARSER_PATH = Join-Path $srcDir 'IniParser'
Invoke-MSBuild (Join-Path $root 'gdipp.sln') $configuration
