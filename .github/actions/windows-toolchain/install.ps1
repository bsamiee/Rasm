#Requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('ci-rust', 'ci-dotnet')]
    [string] $Sdk,
    [Parameter(Mandatory)]
    [pscustomobject] $Versions
)

# --- [OPERATIONS] ------------------------------------------------------------------------

function Save-SdkArchive {
    param([uri] $Uri)

    $file = Join-Path $staging ([IO.Path]::GetFileName($Uri.LocalPath))
    Invoke-WebRequest @requestOptions -Uri $Uri -OutFile $file
    $file
}

# --- [COMPOSITION] -----------------------------------------------------------------------

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$requestOptions = @{ ConnectionTimeoutSeconds = 20; OperationTimeoutSeconds = 180; MaximumRetryCount = 2; ProgressAction = 'SilentlyContinue' }
$root = [IO.Directory]::CreateDirectory((Join-Path $env:RUNNER_TEMP ([IO.Path]::GetRandomFileName()))).FullName
try {
    $staging = [IO.Directory]::CreateDirectory((Join-Path $root 'downloads')).FullName
    $tar = Join-Path $env:SystemRoot 'System32/tar.exe'

    $cmakeAsset = "cmake-$($Versions.cmake)-windows-x86_64"
    & $tar -xf (Save-SdkArchive -Uri "https://github.com/Kitware/CMake/releases/download/v$($Versions.cmake)/$cmakeAsset.zip") -C $root
    $cmakeBin = Join-Path $root $cmakeAsset 'bin'

    $uvBin = [IO.Directory]::CreateDirectory((Join-Path $root 'uv')).FullName
    & $tar -xf (Save-SdkArchive -Uri "https://github.com/astral-sh/uv/releases/download/$($Versions.uv)/uv-x86_64-pc-windows-msvc.zip") -C $uvBin uv.exe

    $llvm = [IO.Directory]::CreateDirectory((Join-Path $root 'llvm')).FullName
    $llvmBin = Join-Path $llvm 'bin'
    $llvmTree = "clang+llvm-$($Versions.llvm)-x86_64-pc-windows-msvc"
    $llvmArchive = Save-SdkArchive -Uri "https://github.com/llvm/llvm-project/releases/download/llvmorg-$($Versions.llvm)/$([uri]::EscapeDataString("$llvmTree.tar.zst"))"
    # Use the driver, compiler runtime and resource directory without the unused LLVM SDK libraries.
    $llvmMembers = @('bin/clang.exe', 'bin/clang++.exe', 'bin/clang-cl.exe', 'bin/libclang.dll', 'lib/clang').ForEach({ "$llvmTree/$_" })
    zstd.exe --memory=1024MB -dc $llvmArchive | & $tar -xf - -C $llvm --strip-components=1 @llvmMembers
    Remove-Item -LiteralPath $llvmArchive
    $env:PATH = "$llvmBin;$env:PATH"

    $variables = @("NX_WORKSPACE_DATA_DIRECTORY=$(Join-Path $env:GITHUB_WORKSPACE '.cache/nx/workspace-data')")
    if ($Sdk -eq 'ci-rust') {
        # Linking through Conda relocates sqlite3.pc and installs the pkg-config entrypoint.
        $packages = @(
            'sqlite-3.55.0-h9c079cd_100.conda'
            'libsqlite-3.55.0-h6990d8e_100.conda'
            'pkgconf-3.0.11-pkg_config_h92eb25d_1.conda'
            'libpkgconf-3.0.11-h7a3f0e1_1.conda'
        ).ForEach({ Save-SdkArchive -Uri "https://conda.anaconda.org/conda-forge/win-64/$_" })
        $prefix = Join-Path $root 'conda'
        & (Join-Path $env:CONDA 'Scripts/conda.exe') create --yes --offline --no-default-packages --prefix $prefix @packages
        $library = Join-Path $prefix 'Library'
        $bin = Join-Path $library 'bin'
        $lib = Join-Path $library 'lib'
        $env:PKG_CONFIG_PATH = ((Join-Path $lib 'pkgconfig'), $env:PKG_CONFIG_PATH -join ';').TrimEnd(';')
        $variables += @(
            'CMAKE_GENERATOR=Ninja'
            "CMAKE_PREFIX_PATH=$(($library, $env:CMAKE_PREFIX_PATH -join ';').TrimEnd(';'))"
            "LIBCLANG_PATH=$llvmBin"
            "PKG_CONFIG_PATH=$env:PKG_CONFIG_PATH"
            "SQLITE3_INCLUDE_DIR=$(Join-Path $library 'include')"
            "SQLITE3_LIB_DIR=$lib"
        )
        $paths = @($bin)
    } else {
        $source = [IO.Directory]::CreateDirectory((Join-Path $staging 'clangsharp')).FullName
        $bin = [IO.Directory]::CreateDirectory((Join-Path $root 'bin')).FullName
        & $tar -xf (Save-SdkArchive -Uri "https://github.com/dotnet/ClangSharp/archive/refs/tags/v$($Versions.clangsharp).tar.gz") -C $source --strip-components=1
        @(
            "https://github.com/linebender/resvg/releases/download/v$($Versions.resvg)/resvg-win-x86_64.zip"
            "https://github.com/linebender/resvg/releases/download/v$($Versions.resvg)/usvg-win-x86_64.zip"
            "https://github.com/Ortham/svg_to_ico/releases/download/$($Versions.svg_to_ico)/svg_to_ico.7z"
        ).ForEach({ & $tar -xf (Save-SdkArchive -Uri $_) -C $bin })
        $generator = Join-Path $root 'clangsharp'
        Push-Location -LiteralPath $source
        try {
            git apply (Join-Path $env:GITHUB_WORKSPACE '.config/patches/ClangSharp.patch')
            dotnet publish 'sources/ClangSharpPInvokeGenerator' --runtime win-x64 --no-self-contained -p:RuntimeIdentifiers= -p:PublishAot=false --output $generator
        } finally {
            Pop-Location
        }
        $variables += "DOTNET_DbgMiniDumpName=$(Join-Path $env:GITHUB_WORKSPACE '.artifacts/dotnet/%e-%p.dmp')"
        $paths = @($bin, $generator)
    }
    Remove-Item -LiteralPath $staging -Recurse -Force
    Add-Content -LiteralPath $env:GITHUB_ENV -Value $variables
    Add-Content -LiteralPath $env:GITHUB_PATH -Value ($paths + $llvmBin + $cmakeBin + $uvBin)
} catch {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction Continue
    throw
}
