param([string] $Destination)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$version = clang -dumpversion
$source = "llvm-project-$version.src"
$stage = [IO.Directory]::CreateTempSubdirectory()
try {
    $archive = Join-Path $stage.FullName "$source.tar.xz"
    curl.exe -fsSL "https://github.com/llvm/llvm-project/releases/download/llvmorg-$version/$source.tar.xz" -o $archive
    $folders = 'runtimes', 'cmake', 'libc', 'libcxx', 'libcxxabi', 'libunwind', 'llvm/cmake', 'llvm/include', 'llvm/utils' | ForEach-Object { "$source/$_" }
    tar.exe -xf $archive -C $stage.FullName --strip-components 1 @folders
    $build = Join-Path $stage.FullName 'build'
    cmake -S (Join-Path $stage.FullName 'runtimes') -B $build -G Ninja "-DCMAKE_INSTALL_PREFIX=$Destination" `
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_COMPILER=clang-cl -DCMAKE_CXX_COMPILER=clang-cl -DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded `
        -DLLVM_ENABLE_RUNTIMES=libcxx -DLLVM_ENABLE_PER_TARGET_RUNTIME_DIR=OFF -DLIBCXX_CXX_ABI=vcruntime `
        -DLIBCXX_ENABLE_SHARED=OFF -DLIBCXX_ENABLE_STATIC=ON -DLIBCXX_INCLUDE_TESTS=OFF
    cmake --build $build --target install-cxx
} finally { $stage.Delete($true) }
