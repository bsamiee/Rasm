#Requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('ci-rust', 'ci-dotnet')]
    [string] $Sdk
)

# --- [OPERATIONS] ------------------------------------------------------------------------

function Save-SdkArchive {
    param([uri] $Uri, [string] $Sha256, [string] $Directory)

    $file = Join-Path $Directory ([IO.Path]::GetFileName($Uri.LocalPath))
    Invoke-WebRequest @requestOptions -Uri $Uri -OutFile $file
    $hash = (Get-FileHash -LiteralPath $file).Hash
    if ($hash -ne $Sha256) { throw "SHA-256 mismatch for ${Uri}: expected $Sha256, got $hash" }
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

    $cmakeRelease = @{
        Uri = 'https://github.com/Kitware/CMake/releases/download/v4.5.1/cmake-4.5.1-windows-x86_64.zip'
        Sha256 = 'bfe6eadb245dc8213e0d3feea316b520cb2aae92f5667ffd76059ba6b05c430c'
    }
    $cmakeArchive = Save-SdkArchive @cmakeRelease -Directory $staging
    & $tar -xf $cmakeArchive -C $root
    $cmakeBin = Join-Path $root "$([IO.Path]::GetFileNameWithoutExtension($cmakeArchive))/bin"

    $flake = Get-Content -LiteralPath (Join-Path $env:GITHUB_WORKSPACE 'flake.lock') -Raw | ConvertFrom-Json -AsHashtable
    $platform = $flake.nodes[$flake.nodes[$flake.root].inputs.platform].locked
    $pins = Invoke-RestMethod @requestOptions -Uri "https://raw.githubusercontent.com/$($platform.owner)/$($platform.repo)/$($platform.rev)/modules/packages/pins.json"
    $uvUri = "https://github.com/astral-sh/uv/releases/download/$($pins.uv.version)/uv-x86_64-pc-windows-msvc.zip"
    $uvChecksum = Invoke-WebRequest @requestOptions -Uri "$uvUri.sha256"
    $uvHash = ([Text.Encoding]::ASCII.GetString($uvChecksum.RawContentStream.ToArray()) -split '\s+', 2)[0]
    $uvArchive = Save-SdkArchive -Uri $uvUri -Sha256 $uvHash -Directory $staging
    $uvBin = [IO.Directory]::CreateDirectory((Join-Path $root 'uv')).FullName
    & $tar -xf $uvArchive -C $uvBin uv.exe

    $llvm = [IO.Directory]::CreateDirectory((Join-Path $root 'llvm')).FullName
    $llvmBin = Join-Path $llvm 'bin'
    $llvmRelease = @{
        Uri = 'https://github.com/llvm/llvm-project/releases/download/llvmorg-23.1.7/clang%2Bllvm-23.1.7-x86_64-pc-windows-msvc.tar.zst'
        Sha256 = '525654af41500b4ead89a02f1657d23fc1351ffb3950a936155fd19bf77c5322'
    }
    $llvmArchive = Save-SdkArchive @llvmRelease -Directory $staging
    $llvmTree = [IO.Path]::GetFileName($llvmArchive) -replace '\.tar\.zst$'
    # Use the driver, compiler runtime and resource directory without the unused LLVM SDK libraries.
    $llvmMembers = @('bin/clang.exe', 'bin/clang++.exe', 'bin/clang-cl.exe', 'bin/libclang.dll', 'lib/clang').ForEach({ "$llvmTree/$_" })
    zstd.exe --memory=1024MB -dc $llvmArchive | & $tar -xf - -C $llvm --strip-components=1 @llvmMembers

    if ($Sdk -eq 'ci-rust') {
        # Linking through Conda relocates sqlite3.pc and installs the pkg-config entrypoint.
        $archives = @{
            'sqlite-3.55.0-h9c079cd_100.conda' = '02d9a284650623aaa4bc02dbdd1cc279f77b22001e3fa44fa6a737c3e32122bb'
            'libsqlite-3.55.0-h6990d8e_100.conda' = 'd54bb174f8366766280a1383561afb923c0053e9eb350d47ac72d670597fe66b'
            'pkgconf-3.0.11-pkg_config_h92eb25d_1.conda' = '3ffee0c810ff1855ff6c054e6488315f2eb562d7869d410c4ab8a19900dd8e03'
            'libpkgconf-3.0.11-h7a3f0e1_1.conda' = 'c047fe6153d63abace3779524dab87a47d81b7efdb533733c5c282cfc13a01b1'
        }
        $packages = $archives.GetEnumerator() | ForEach-Object {
            Save-SdkArchive -Uri "https://conda.anaconda.org/conda-forge/win-64/$($_.Key)" -Sha256 $_.Value -Directory $staging
        }
        $prefix = Join-Path $root 'conda'
        & (Join-Path $env:CONDA 'Scripts/conda.exe') create --yes --offline --no-default-packages --prefix $prefix @packages
        $library = Join-Path $prefix 'Library'
        $bin = Join-Path $library 'bin'
        $lib = Join-Path $library 'lib'
        $env:PKG_CONFIG_PATH = ((Join-Path $lib 'pkgconfig'), $env:PKG_CONFIG_PATH -join ';').TrimEnd(';')
        & (Join-Path $bin 'pkg-config.exe') --cflags --libs sqlite3
        & (Join-Path $bin 'sqlite3.exe') ':memory:' 'select sqlite_version();'
        $variables = @(
            'CMAKE_GENERATOR=Ninja'
            "CMAKE_PREFIX_PATH=$(($library, $env:CMAKE_PREFIX_PATH -join ';').TrimEnd(';'))"
            "LIBCLANG_PATH=$llvmBin"
            "PKG_CONFIG_PATH=$env:PKG_CONFIG_PATH"
            "SQLITE3_INCLUDE_DIR=$(Join-Path $library 'include')"
            "SQLITE3_LIB_DIR=$lib"
        )
        $paths = @($bin, $llvmBin)
    } else {
        $source = [IO.Directory]::CreateDirectory((Join-Path $staging 'clangsharp')).FullName
        $bin = [IO.Directory]::CreateDirectory((Join-Path $root 'bin')).FullName
        $archives = @(
            @{ Uri = 'https://github.com/dotnet/ClangSharp/archive/refs/tags/v23.1.5.tar.gz'; Sha256 = '4eab996e033a8cf9e45d1dcc23c89dafda33d5b701986560c621b745d201e5d0'; Directory = $source; Strip = 1 }
            @{ Uri = 'https://github.com/linebender/resvg/releases/download/v0.51.0/resvg-win-x86_64.zip'; Sha256 = 'a8cf69ee6452141d1014db2474de27bdcbcc7c2c3f0985c30006282bce580762'; Directory = $bin; Strip = 0 }
            @{ Uri = 'https://github.com/linebender/resvg/releases/download/v0.51.0/usvg-win-x86_64.zip'; Sha256 = '36ab5b8df538d606002cb753f43f20012237601188e9cbd5505a5b7e136bbdea'; Directory = $bin; Strip = 0 }
            @{ Uri = 'https://github.com/Ortham/svg_to_ico/releases/download/1.3.1/svg_to_ico.7z'; Sha256 = '64ae1c12c6c739600ef1cc16d44afea86f4d4edc62b7dfee705d65cfea74145d'; Directory = $bin; Strip = 0 }
        )
        foreach ($archive in $archives) {
            $file = Save-SdkArchive -Uri $archive.Uri -Sha256 $archive.Sha256 -Directory $staging
            & $tar -xf $file -C $archive.Directory "--strip-components=$($archive.Strip)"
        }
        $generator = Join-Path $root 'clangsharp'
        Push-Location -LiteralPath $source
        try {
            git apply (Join-Path $env:GITHUB_WORKSPACE '.config/patches/ClangSharp.patch')
            dotnet publish 'sources/ClangSharpPInvokeGenerator' --runtime win-x64 --no-self-contained -p:RuntimeIdentifiers= -p:PublishAot=false --output $generator
        } finally {
            Pop-Location
        }
        # The generator reports both native library versions by calling their exported APIs.
        & (Join-Path $generator 'ClangSharpPInvokeGenerator.exe') --version
        $dump = Join-Path $env:GITHUB_WORKSPACE '.artifacts/dotnet/%e-%p.dmp'
        $variables = @("DOTNET_DbgMiniDumpName=$dump")
        $paths = @($bin, $generator, $llvmBin)
    }
    Remove-Item -LiteralPath $staging -Recurse -Force
    Add-Content -LiteralPath $env:GITHUB_ENV -Value $variables
    Add-Content -LiteralPath $env:GITHUB_PATH -Value ($paths + $cmakeBin + $uvBin)
} catch {
    Remove-Item -LiteralPath $root -Recurse -Force
    throw
}
