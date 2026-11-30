# --- [LLVM_TOOLCHAIN] -------------------------------------------------------------------

# --- [COMPILERS]

find_program(CMAKE_CXX_COMPILER clang++ REQUIRED)
set(CMAKE_OBJCXX_COMPILER "${CMAKE_CXX_COMPILER}")
execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-prog-name=clang OUTPUT_VARIABLE CMAKE_C_COMPILER OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-prog-name=clang-scan-deps OUTPUT_VARIABLE CMAKE_CXX_COMPILER_CLANG_SCAN_DEPS OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)

# --- [HARDENING]

set(CMAKE_CXX_FLAGS_INIT "-fstack-protector-strong -fstrict-flex-arrays=3 -ffp-contract=off")
set(CMAKE_CXX_FLAGS_DEBUG_INIT "-D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_DEBUG -ftrivial-auto-var-init=pattern")
foreach(config IN ITEMS RELEASE RELWITHDEBINFO MINSIZEREL)
    set(CMAKE_CXX_FLAGS_${config}_INIT "-D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_EXTENSIVE -ftrivial-auto-var-init=zero")
endforeach()
if(CMAKE_HOST_APPLE)
    foreach(kind IN ITEMS EXE SHARED MODULE)
        set(CMAKE_${kind}_LINKER_FLAGS_INIT "-Wl,-dead_strip")
    endforeach()
endif()

# --- [INSTRUMENTATION]

set(RASM_SANITIZERS "" CACHE STRING "Sanitizers every target compiles and links with")
if(RASM_SANITIZERS)
    list(JOIN RASM_SANITIZERS "," sanitizers)
    string(APPEND CMAKE_CXX_FLAGS_INIT " -fsanitize=${sanitizers} -fno-sanitize-recover=all -fno-omit-frame-pointer")
    foreach(config IN ITEMS RELEASE RELWITHDEBINFO MINSIZEREL)
        set(CMAKE_CXX_FLAGS_${config}_INIT "${CMAKE_CXX_FLAGS_DEBUG_INIT}")
    endforeach()
endif()

# --- [RUNTIME_FLAGS]

if(CMAKE_HOST_WIN32)
    return()
endif()
if(CMAKE_HOST_APPLE)
    set(loaded "-Wl,-load_hidden,")
    set(archives libc++.a)
    set(system -lc++abi)
else()
    set(loaded "")
    set(archives libc++.a libc++abi.a)
    set(system "")
    set(CMAKE_LINKER_TYPE LLD)
    string(APPEND CMAKE_CXX_FLAGS_INIT " -stdlib=libc++")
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

# --- [OBJECTIVE_CXX]

foreach(
    variable
    IN
    ITEMS FLAGS FLAGS_DEBUG FLAGS_RELEASE FLAGS_RELWITHDEBINFO FLAGS_MINSIZEREL STANDARD_LIBRARIES
)
    set(CMAKE_OBJCXX_${variable}_INIT "${CMAKE_CXX_${variable}_INIT}")
endforeach()
