# --- [LLVM_TOOLCHAIN] -------------------------------------------------------------------

# --- [COMPILERS]

find_program(CMAKE_CXX_COMPILER clang++ REQUIRED)
set(CMAKE_OBJCXX_COMPILER "${CMAKE_CXX_COMPILER}")
execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-prog-name=clang OUTPUT_VARIABLE CMAKE_C_COMPILER OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-prog-name=clang-scan-deps OUTPUT_VARIABLE CMAKE_CXX_COMPILER_CLANG_SCAN_DEPS OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)

# --- [RUNTIME_FLAGS]

if(CMAKE_HOST_WIN32)
    return()
endif()
if(CMAKE_HOST_APPLE)
    set(loaded "-Wl,-load_hidden,")
    set(archives libc++.a)
    set(system -lc++abi)
    execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-resource-dir OUTPUT_VARIABLE resources OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
    set(CMAKE_CXX_FLAGS_INIT "-resource-dir=${resources}")
    set(CMAKE_OBJCXX_FLAGS_INIT "-resource-dir=${resources}")
else()
    set(loaded "")
    set(archives libc++.a libc++abi.a)
    set(system "")
    set(CMAKE_LINKER_TYPE LLD)
    set(CMAKE_CXX_FLAGS_INIT "-stdlib=libc++")
    foreach(kind IN ITEMS EXE SHARED MODULE)
        set(CMAKE_${kind}_LINKER_FLAGS_INIT "--rtlib=compiler-rt --unwindlib=libunwind -static-libgcc")
    endforeach()
endif()

# --- [STANDARD_LIBRARIES]

set(standard -nostdlib++)
foreach(archive IN LISTS archives)
    execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-file-name=${archive} OUTPUT_VARIABLE path OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
    cmake_path(NORMAL_PATH path)
    list(APPEND standard "${loaded}${path}")
endforeach()
list(APPEND standard ${system})
list(JOIN standard " " standard)
set(CMAKE_CXX_STANDARD_LIBRARIES_INIT "${standard}")
set(CMAKE_OBJCXX_STANDARD_LIBRARIES_INIT "${standard}")
