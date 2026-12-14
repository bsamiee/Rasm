#Requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [pscustomobject] $Versions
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

# Tools restore from the win-toolchain and clangsharp caches, and downloads stay in runner temp outside them
$root = (New-Item -ItemType Directory -Force -Path (Join-Path $env:GITHUB_WORKSPACE '.cache/win-toolchain')).FullName
$staging = (New-Item -ItemType Directory -Force -Path (Join-Path $env:RUNNER_TEMP 'win-toolchain-downloads')).FullName
$llvm = (New-Item -ItemType Directory -Force -Path (Join-Path $root 'llvm')).FullName
$bin = (New-Item -ItemType Directory -Force -Path (Join-Path $root 'bin')).FullName
$generator = Join-Path $env:GITHUB_WORKSPACE '.cache/clangsharp'
$tar = Join-Path $env:SystemRoot 'System32/tar.exe'
$llvmTree = "clang+llvm-$($Versions.llvm)-x86_64-pc-windows-msvc"
# ClangSharp.targets calls clang++ alone, so the driver, libclang, and resource directory suffice
$llvmFiles = 'bin/clang++.exe', 'bin/libclang.dll', 'lib/clang' | ForEach-Object { "$llvmTree/$_" }

# Each tree installs when its stamp differs from the releases it holds
@(
    @{
        Stamp   = Join-Path $root '.version'
        Key     = "$($Versions.llvm)|$($Versions.resvg)|$($Versions.svg_to_ico)"
        Install = {
            Save-SdkArchive -Into $staging -Uri @(
                "https://github.com/llvm/llvm-project/releases/download/llvmorg-$($Versions.llvm)/$([uri]::EscapeDataString("$llvmTree.tar.zst"))"
                "https://github.com/linebender/resvg/releases/download/v$($Versions.resvg)/resvg-win-x86_64.zip"
                "https://github.com/linebender/resvg/releases/download/v$($Versions.resvg)/usvg-win-x86_64.zip"
                "https://github.com/Ortham/svg_to_ico/releases/download/$($Versions.svg_to_ico)/svg_to_ico.7z"
            ) | ForEach-Object {
                switch -Wildcard ($_) {
                    '*.tar.zst' { zstd.exe --memory=1024MB -dc $_ | & $tar -xf - -C $llvm --strip-components=1 @llvmFiles }
                    default { & $tar -xf $_ -C $bin }
                }
            }
        }
    }
    @{
        Stamp   = Join-Path $generator '.version'
        Key     = "$($Versions.clangsharp):$([Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes([string] $Versions.'clangsharp-patch'))))"
        Install = {
            $source = (New-Item -ItemType Directory -Force -Path (Join-Path $staging 'clangsharp')).FullName
            $patch = Join-Path $staging 'clangsharp.patch'
            & $tar -xf (Save-SdkArchive -Into $staging -Uri "https://github.com/dotnet/ClangSharp/archive/refs/tags/v$($Versions.clangsharp).tar.gz") -C $source --strip-components=1
            Set-Content -LiteralPath $patch -Value $Versions.'clangsharp-patch' -NoNewline
            git -C $source apply $patch
            # SDK resolves global.json from the working folder, so ClangSharp's own pin applies inside its tree
            Push-Location -LiteralPath $source
            dotnet publish 'sources/ClangSharpPInvokeGenerator' --runtime win-x64 --no-self-contained -p:RuntimeIdentifiers= -p:PublishAot=false --output $generator
            Pop-Location
        }
    }
) | Where-Object { (Get-Content -LiteralPath $_.Stamp -Raw -ErrorAction Ignore) -cne $_.Key } | ForEach-Object {
    & $_.Install
    Set-Content -LiteralPath $_.Stamp -Value $_.Key -NoNewline
}

Add-Content -LiteralPath $env:GITHUB_PATH -Value $bin, $generator, (Join-Path $llvm 'bin')
