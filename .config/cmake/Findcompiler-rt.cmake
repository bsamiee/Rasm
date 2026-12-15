cmake_diagnostic(SET CMD_UNINITIALIZED SEND_ERROR)

# --- [RESULTS] --------------------------------------------------------------------------

execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-resource-dir OUTPUT_VARIABLE compiler-rt_RESOURCE_DIR OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
cmake_path(GET CMAKE_CXX_COMPILER PARENT_PATH compiler-rt_COMPILER_DIR)
find_path(
    compiler-rt_fuzzer_INCLUDE_DIR
    NAMES fuzzer/FuzzedDataProvider.h
    HINTS "${compiler-rt_RESOURCE_DIR}/include" "${compiler-rt_COMPILER_DIR}/../include" ${CMAKE_CXX_IMPLICIT_INCLUDE_DIRECTORIES}
    NO_DEFAULT_PATH
    NO_CACHE
)
set(compiler-rt_fuzzer_FOUND FALSE)
if(compiler-rt_fuzzer_INCLUDE_DIR)
    set(compiler-rt_fuzzer_FOUND TRUE)
endif()

include(FindPackageHandleStandardArgs)
find_package_handle_standard_args(compiler-rt REQUIRED_VARS compiler-rt_RESOURCE_DIR HANDLE_COMPONENTS)

# --- [TARGETS] --------------------------------------------------------------------------

if(compiler-rt_fuzzer_FOUND AND NOT TARGET compiler-rt::fuzzer)
    add_library(compiler-rt::fuzzer INTERFACE IMPORTED)
    # clang-tidy keeps its own resource headers, so the compiler's remaining headers come after them
    target_compile_options(compiler-rt::fuzzer INTERFACE "SHELL:-idirafter \"${compiler-rt_fuzzer_INCLUDE_DIR}\"")
endif()
