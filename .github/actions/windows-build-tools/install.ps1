#Requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [pscustomobject] $Versions,
    [Parameter(Mandatory)]
    [string] $Root,
    [switch] $Restored
)

# --- [OPERATIONS] ------------------------------------------------------------------------

function Save-SdkArchive {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [uri[]] $Uri,
        [Parameter(Mandatory)]
        [string] $Into
    )
    $Uri | ForEach-Object -Parallel {
        $file = Join-Path $using:Into ([IO.Path]::GetFileName($_.LocalPath))
        Invoke-WebRequest -Uri $_ -OutFile $file -ConnectionTimeoutSeconds 20 -OperationTimeoutSeconds 180 -MaximumRetryCount 2
        $file
    }
}

# --- [COMPOSITION] -----------------------------------------------------------------------

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$ProgressPreference = 'SilentlyContinue'

# The cache keys the tools folder by the releases it holds, so a restored folder is complete, and downloads stay in runner temp outside it
$tools = Join-Path $env:GITHUB_WORKSPACE $Root
$llvm = Join-Path $tools 'llvm'
$bin = Join-Path $tools 'bin'
$generator = Join-Path $tools 'clangsharp'

if (-not $Restored) {
    $staging = (New-Item -ItemType Directory -Force -Path (Join-Path $env:RUNNER_TEMP 'windows-build-tools')).FullName
    $source = (New-Item -ItemType Directory -Force -Path (Join-Path $staging 'clangsharp')).FullName
    $llvm, $bin | ForEach-Object { New-Item -ItemType Directory -Force -Path $_ } | Out-Null
    $tar = Join-Path $env:SystemRoot 'System32/tar.exe'
    $llvmTree = "clang+llvm-$($Versions.llvm)-x86_64-pc-windows-msvc"
    # ClangSharp.targets calls clang++ alone, so the driver, libclang, and resource directory suffice
    $llvmFiles = 'bin/clang++.exe', 'bin/libclang.dll', 'lib/clang' | ForEach-Object { "$llvmTree/$_" }
    Save-SdkArchive -Into $staging -Uri @(
        "https://github.com/llvm/llvm-project/releases/download/llvmorg-$($Versions.llvm)/$([uri]::EscapeDataString("$llvmTree.tar.zst"))"
        "https://github.com/linebender/resvg/releases/download/v$($Versions.resvg)/resvg-win-x86_64.zip"
        "https://github.com/linebender/resvg/releases/download/v$($Versions.resvg)/usvg-win-x86_64.zip"
        "https://github.com/Ortham/svg_to_ico/releases/download/$($Versions.svg_to_ico)/svg_to_ico.7z"
        "https://github.com/dotnet/ClangSharp/archive/refs/tags/v$($Versions.clangsharp).tar.gz"
    ) | ForEach-Object {
        switch -Wildcard ($_) {
            '*.tar.zst' { zstd.exe --memory=1024MB -dc $_ | & $tar -xf - -C $llvm --strip-components=1 @llvmFiles }
            '*.tar.gz' { & $tar -xf $_ -C $source --strip-components=1 }
            default { & $tar -xf $_ -C $bin }
        }
    }
    $patch = Join-Path $staging 'clangsharp.patch'
    Set-Content -LiteralPath $patch -Value $Versions.'clangsharp-patch' -NoNewline
    git -C $source apply $patch
    # SDK resolves global.json from the working folder, so ClangSharp's own pin applies inside its tree
    Push-Location -LiteralPath $source
    dotnet publish 'sources/ClangSharpPInvokeGenerator' --runtime win-x64 --no-self-contained -p:RuntimeIdentifiers= -p:PublishAot=false --output $generator
    Pop-Location
}

Add-Content -LiteralPath $env:GITHUB_PATH -Value $bin, $generator, (Join-Path $llvm 'bin')
