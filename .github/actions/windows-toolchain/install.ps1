#Requires -Version 7.6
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
        Invoke-WebRequest -Uri $Uri -OutFile $file -ConnectionTimeoutSeconds 20 -OperationTimeoutSeconds 180 -MaximumRetryCount 2 -ProgressAction SilentlyContinue
        $file
    }
}

function Join-SearchPath {
    [OutputType([string])]
    param([string[]] $Path)
    $Path.Where({ $_ }) -join [IO.Path]::PathSeparator
}

# --- [COMPOSITION] -----------------------------------------------------------------------

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$root = [IO.Directory]::CreateDirectory((Join-Path $env:RUNNER_TEMP ([IO.Path]::GetRandomFileName()))).FullName
try {
    $staging = [IO.Directory]::CreateDirectory((Join-Path $root 'downloads')).FullName
    $tar = Join-Path $env:SystemRoot 'System32/tar.exe'

    $cmakeAsset = "cmake-$($Versions.cmake)-windows-x86_64"
    & $tar -xf ("https://github.com/Kitware/CMake/releases/download/v$($Versions.cmake)/$cmakeAsset.zip" | Save-SdkArchive -Into $staging) -C $root

    $uvBin = [IO.Directory]::CreateDirectory((Join-Path $root 'uv')).FullName
    & $tar -xf ("https://github.com/astral-sh/uv/releases/download/$($Versions.uv)/uv-x86_64-pc-windows-msvc.zip" | Save-SdkArchive -Into $staging) -C $uvBin uv.exe

    # Use the driver, compiler runtime and resource directory without the unused LLVM SDK libraries.
    $llvm = [IO.Directory]::CreateDirectory((Join-Path $root 'llvm')).FullName
    $llvmTree = "clang+llvm-$($Versions.llvm)-x86_64-pc-windows-msvc"
    $llvmArchive = "https://github.com/llvm/llvm-project/releases/download/llvmorg-$($Versions.llvm)/$([uri]::EscapeDataString("$llvmTree.tar.zst"))" | Save-SdkArchive -Into $staging
    zstd.exe --memory=1024MB -dc $llvmArchive | & $tar -xf - -C $llvm --strip-components=1 @('bin/clang.exe', 'bin/clang++.exe', 'bin/clang-cl.exe', 'bin/libclang.dll', 'lib/clang').ForEach({ "$llvmTree/$_" })

    $slice = switch ($Sdk) {
        'ci-rust' {
            # Linking through Conda relocates sqlite3.pc and installs the pkg-config entrypoint.
            $library = Join-Path $root 'conda/Library'
            $packages = @(
                'sqlite-3.55.0-h9c079cd_100.conda'
                'libsqlite-3.55.0-h6990d8e_100.conda'
                'pkgconf-3.0.11-pkg_config_h92eb25d_1.conda'
                'libpkgconf-3.0.11-h7a3f0e1_1.conda'
            ).ForEach({ "https://conda.anaconda.org/conda-forge/win-64/$_" }) | Save-SdkArchive -Into $staging
            & (Join-Path $env:CONDA 'Scripts/conda.exe') create --yes --offline --no-default-packages --prefix (Split-Path $library) @packages
            @{
                Variables = @(
                    'CMAKE_GENERATOR=Ninja'
                    "CMAKE_PREFIX_PATH=$(Join-SearchPath $library, $env:CMAKE_PREFIX_PATH)"
                    "LIBCLANG_PATH=$(Join-Path $llvm 'bin')"
                    "PKG_CONFIG_PATH=$(Join-SearchPath (Join-Path $library 'lib/pkgconfig'), $env:PKG_CONFIG_PATH)"
                    "SQLITE3_INCLUDE_DIR=$(Join-Path $library 'include')"
                    "SQLITE3_LIB_DIR=$(Join-Path $library 'lib')"
                )
                Paths = @(Join-Path $library 'bin')
            }
        }
        'ci-dotnet' {
            $source = [IO.Directory]::CreateDirectory((Join-Path $staging 'clangsharp')).FullName
            $bin = [IO.Directory]::CreateDirectory((Join-Path $root 'bin')).FullName
            $generator = Join-Path $root 'clangsharp'
            & $tar -xf ("https://github.com/dotnet/ClangSharp/archive/refs/tags/v$($Versions.clangsharp).tar.gz" | Save-SdkArchive -Into $staging) -C $source --strip-components=1
            @(
                "https://github.com/linebender/resvg/releases/download/v$($Versions.resvg)/resvg-win-x86_64.zip"
                "https://github.com/linebender/resvg/releases/download/v$($Versions.resvg)/usvg-win-x86_64.zip"
                "https://github.com/Ortham/svg_to_ico/releases/download/$($Versions.svg_to_ico)/svg_to_ico.7z"
            ) | Save-SdkArchive -Into $staging | ForEach-Object { & $tar -xf $_ -C $bin }
            git -C $source apply (Join-Path $env:GITHUB_WORKSPACE '.config/patches/ClangSharp.patch')
            # The SDK resolves global.json from the working folder, so ClangSharp's own pin applies inside its tree.
            Push-Location -LiteralPath $source
            try {
                dotnet publish 'sources/ClangSharpPInvokeGenerator' --runtime win-x64 --no-self-contained -p:RuntimeIdentifiers= -p:PublishAot=false --output $generator
            } finally {
                Pop-Location
            }
            @{
                Variables = @("DOTNET_DbgMiniDumpName=$(Join-Path $env:GITHUB_WORKSPACE '.artifacts/dotnet/%e-%p.dmp')")
                Paths = @($bin, $generator)
            }
        }
    }
    Remove-Item -LiteralPath $staging -Recurse -Force
    Add-Content -LiteralPath $env:GITHUB_ENV -Value (@("NX_WORKSPACE_DATA_DIRECTORY=$(Join-Path $env:GITHUB_WORKSPACE '.cache/nx/workspace-data')") + $slice.Variables)
    Add-Content -LiteralPath $env:GITHUB_PATH -Value ($slice.Paths + (Join-Path $llvm 'bin') + (Join-Path $root "$cmakeAsset/bin") + $uvBin)
} catch {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction Continue
    throw
}
