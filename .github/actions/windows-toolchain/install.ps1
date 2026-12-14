#Requires -Version 7.6
[CmdletBinding()]
param(
    [switch] $Dotnet,
    [Parameter(Mandatory)]
    [pscustomobject] $Versions
)

# --- [OPERATIONS] ------------------------------------------------------------------------

function Save-SdkArchive {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, ValueFromPipeline)]
        [uri] $Uri,
        [Parameter(Mandatory)]
        [string] $Into
    )
    process {
        $file = Join-Path $Into ([IO.Path]::GetFileName($Uri.LocalPath))
        Invoke-WebRequest -Uri $Uri -OutFile $file -ConnectionTimeoutSeconds 20 -OperationTimeoutSeconds 180 -MaximumRetryCount 2
        $file
    }
}

# --- [COMPOSITION] -----------------------------------------------------------------------

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$ProgressPreference = 'SilentlyContinue'

# Cacheable toolchain tree lives under .cache/win-toolchain; downloads stay in RUNNER_TEMP so R2 caches stay lean
$root = (New-Item -ItemType Directory -Force -Path (Join-Path $env:GITHUB_WORKSPACE '.cache/win-toolchain')).FullName
$staging = (New-Item -ItemType Directory -Force -Path (Join-Path $env:RUNNER_TEMP 'win-toolchain-downloads')).FullName
$tar = Join-Path $env:SystemRoot 'System32/tar.exe'
$cmake = "cmake-$($Versions.cmake)-windows-x86_64"
$llvm = (New-Item -ItemType Directory -Force -Path (Join-Path $root 'llvm')).FullName
$bin = (New-Item -ItemType Directory -Force -Path (Join-Path $root 'bin')).FullName
$llvmTree = "clang+llvm-$($Versions.llvm)-x86_64-pc-windows-msvc"
$llvmFiles = 'bin/clang.exe', 'bin/clang++.exe', 'bin/clang-cl.exe', 'bin/libclang.dll', 'lib/clang' | ForEach-Object { "$llvmTree/$_" }
$toolchainStamp = Join-Path $root '.version'
$toolchainKey = [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes("$($Versions.cmake)|$($Versions.llvm)|$($Versions.resvg)|$($Versions.svg_to_ico)|$($Versions.'dotnet-dump')|$Dotnet")))
$toolchainReady = (Test-Path -LiteralPath $toolchainStamp) -and ((Get-Content -LiteralPath $toolchainStamp -Raw) -ceq $toolchainKey) -and
    (Test-Path -LiteralPath (Join-Path $llvm 'bin/clang.exe')) -and
    (Test-Path -LiteralPath (Join-Path $root "$cmake/bin/cmake.exe")) -and
    ((-not $Dotnet) -or (Test-Path -LiteralPath (Join-Path $bin 'dotnet-dump.exe')))

@($toolchainReady) | Where-Object { -not $_ } | ForEach-Object {
    & $tar -xf ("https://github.com/Kitware/CMake/releases/download/v$($Versions.cmake)/$cmake.zip" | Save-SdkArchive -Into $staging) -C $root
    # Driver, compiler runtime and resource directory, without the LLVM SDK libraries
    zstd.exe --memory=1024MB -dc ("https://github.com/llvm/llvm-project/releases/download/llvmorg-$($Versions.llvm)/$([uri]::EscapeDataString("$llvmTree.tar.zst"))" | Save-SdkArchive -Into $staging) |
        & $tar -xf - -C $llvm --strip-components=1 @llvmFiles
    if ($Dotnet) {
        @(
            "https://github.com/linebender/resvg/releases/download/v$($Versions.resvg)/resvg-win-x86_64.zip"
            "https://github.com/linebender/resvg/releases/download/v$($Versions.resvg)/usvg-win-x86_64.zip"
            "https://github.com/Ortham/svg_to_ico/releases/download/$($Versions.svg_to_ico)/svg_to_ico.7z"
        ) | Save-SdkArchive -Into $staging | ForEach-Object { & $tar -xf $_ -C $bin }
        dotnet tool install dotnet-dump --version $Versions.'dotnet-dump' --tool-path $bin | Out-Host
    }
    Set-Content -LiteralPath $toolchainStamp -Value $toolchainKey -NoNewline
}

$capabilities = @(
    if ($Dotnet) {
        $generator = Join-Path $env:GITHUB_WORKSPACE '.cache/clangsharp'
        $stamp = Join-Path $generator '.version'
        $expected = "$($Versions.clangsharp):$([Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes([string] $Versions.'clangsharp-patch'))))"
        $cached = (Test-Path -LiteralPath (Join-Path $generator 'ClangSharpPInvokeGenerator.exe')) -and (Test-Path -LiteralPath $stamp) -and ((Get-Content -LiteralPath $stamp -Raw) -ceq $expected)
        @($cached) | Where-Object { -not $_ } | ForEach-Object {
            $source = (New-Item -ItemType Directory -Force -Path (Join-Path $staging 'clangsharp')).FullName
            & $tar -xf ("https://github.com/dotnet/ClangSharp/archive/refs/tags/v$($Versions.clangsharp).tar.gz" | Save-SdkArchive -Into $staging) -C $source --strip-components=1
            $patch = Join-Path $staging 'clangsharp.patch'
            Set-Content -LiteralPath $patch -Value $Versions.'clangsharp-patch' -NoNewline
            git -C $source apply $patch
            Push-Location -LiteralPath $source
            try {
                dotnet publish 'sources/ClangSharpPInvokeGenerator' --runtime win-x64 --no-self-contained -p:RuntimeIdentifiers= -p:PublishAot=false --output $generator | Out-Host
            } finally {
                Pop-Location
            }
            Set-Content -LiteralPath $stamp -Value $expected -NoNewline
        }
        @{
            Variables = @{
                DOTNET_DbgEnableMiniDump        = '1'
                DOTNET_DbgMiniDumpType          = '1'
                DOTNET_DbgMiniDumpName          = Join-Path $env:GITHUB_WORKSPACE '.artifacts/dotnet/%e-%p.dmp'
                NX_DOTNET_REQUIRE_PROJECT_GRAPH = 'true'
                ROSLYN_CACHE_PATH               = Join-Path $env:GITHUB_WORKSPACE '.cache/roslyn'
            }
            Paths     = $bin, $generator
        }
    }
)
pnpm install --frozen-lockfile

$variables = $capabilities | ForEach-Object { $_.Variables.GetEnumerator() } | ForEach-Object { "$($_.Key)=$($_.Value)" }
$paths = @($capabilities | ForEach-Object { $_.Paths }) + (Join-Path $llvm 'bin') + (Join-Path $root "$cmake/bin") + (Join-Path $env:GITHUB_WORKSPACE 'node_modules/.bin')

if ($variables) { Add-Content -LiteralPath $env:GITHUB_ENV -Value $variables }
Add-Content -LiteralPath $env:GITHUB_PATH -Value $paths
