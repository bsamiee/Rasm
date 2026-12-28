project(rasm-bench LANGUAGES C CXX)

# --- [COUNTER_SUPPORT] ------------------------------------------------------------------

set(counting_available FALSE)
set(allocator_sanitizers "${TOOLCHAIN_SANITIZERS}")
list(FILTER allocator_sanitizers INCLUDE REGEX "^(address|hwaddress|leak|memory|thread)$")
if(NOT allocator_sanitizers)
    if(WIN32)
        set(counting_available TRUE)
    else()
        block(SCOPE_FOR VARIABLES PROPAGATE counting_available)
            if(APPLE)
                set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)
                set(CMAKE_TRY_COMPILE_OSX_ARCHITECTURES "${CMAKE_OSX_ARCHITECTURES}")
                try_compile(
                    counting_available
                    SOURCE_FROM_CONTENT
                        counting.cpp
                        [=[
static_assert(__aarch64__ && __ARM_FEATURE_ATOMICS);
]=]
                    NO_CACHE
                    LOG_DESCRIPTION "Check Darwin counting support in every target slice"
                )
            else()
                set(CMAKE_TRY_COMPILE_TARGET_TYPE EXECUTABLE)
                try_compile(
                    counting_available
                    SOURCE_FROM_CONTENT
                        counting.c
                        [=[
#include <dlfcn.h>
#include <pthread.h>
#include <stdbit.h>
#if !defined(__GLIBC__) || !(defined(__aarch64__) || (defined(__x86_64__) && !defined(__ILP32__)))
#error Unsupported glibc mutex ABI
#endif
static_assert(sizeof(((pthread_mutex_t*)nullptr)->__data.__kind) > 0);

int main(void) {
    struct dl_find_object object;
    return _dl_find_object(&object, &object) + (int)stdc_has_single_bit(sizeof(void*));
}
]=]
                    COMPILE_DEFINITIONS -D_GNU_SOURCE
                    NO_CACHE
                    LOG_DESCRIPTION "Check Linux counting support in the target libc and mutex ABI"
                )
            endif()
        endblock()
    endif()
endif()

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(benchmark CONFIG REQUIRED GLOBAL)
find_package(cpptrace CONFIG REQUIRED GLOBAL)
find_package(glaze CONFIG REQUIRED GLOBAL)
find_package(magic_enum CONFIG REQUIRED GLOBAL)
find_package(xxHash CONFIG REQUIRED GLOBAL)

# --- [TARGETS] --------------------------------------------------------------------------

# --- [LEDGER]

if(WIN32)
    set(ledger_kind STATIC)
else()
    set(ledger_kind SHARED)
endif()
add_library(rasm-bench-ledger ${ledger_kind} ledger.cpp)
target_sources(rasm-bench-ledger PRIVATE FILE_SET private_headers TYPE HEADERS FILES trace.hpp PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES ledger.h)
target_link_libraries(rasm-bench-ledger PRIVATE xxHash::xxhash)
target_link_options(rasm-bench-ledger INTERFACE "$<$<PLATFORM_ID:Linux>:LINKER:-rpath,$ORIGIN/../${PROJECT_NAME}>" "$<$<PLATFORM_ID:Darwin>:LINKER:-rpath,@loader_path/../${PROJECT_NAME}>")

# --- [RUNNER]

add_library(rasm-bench STATIC runner.cpp)
target_sources(rasm-bench PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS .. FILES host.hpp PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES deterministic_lcg.hpp metric.hpp oracle.hpp runner.hpp)
target_link_libraries(
    rasm-bench
    PUBLIC benchmark::benchmark
    PRIVATE rasm-bench-ledger cpptrace::cpptrace glaze::glaze magic_enum::magic_enum xxHash::xxhash
)

# --- [INSTRUMENTATION]

set(counting_value "")
if(APPLE)
    target_sources(rasm-bench PRIVATE host_apple.mm)
    target_frameworks(rasm-bench PRIVATE CoreFoundation Foundation IOKit)
    set(counting_variable DYLD_INSERT_LIBRARIES)
    set(trace_source trace_apple.cpp)
    set(interposer_source interposer_apple.cpp)
elseif(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    target_sources(rasm-bench PRIVATE host_linux.cpp)
    set(counting_variable LD_PRELOAD)
    set(trace_source trace_linux.cpp)
    set(interposer_source interposer_linux.cpp)
else()
    target_sources(rasm-bench PRIVATE host_windows.cpp)
    set(counting_variable BENCH_COUNTING)
    set(trace_source trace_windows.cpp)
endif()

if(counting_available)
    target_sources(rasm-bench-ledger PRIVATE ${trace_source})
    target_compile_definitions(rasm-bench-ledger PRIVATE "BENCH_COUNTING_VARIABLE=\"${counting_variable}\"")
    if(WIN32)
        set(counting_value "1")
    else()
        add_library(rasm-bench-interposer SHARED ${interposer_source})
        target_link_libraries(rasm-bench-interposer PRIVATE rasm-bench-ledger)
        if(APPLE)
            find_library(objc_library objc NO_CACHE REQUIRED)
            target_link_libraries(rasm-bench-ledger PRIVATE "${objc_library}")
            target_link_libraries(rasm-bench-interposer PRIVATE "${objc_library}")
        endif()
        add_dependencies(rasm-bench rasm-bench-interposer)
        set(counting_value "$<TARGET_FILE_NAME:rasm-bench-interposer>")
    endif()
endif()

target_compile_definitions(rasm-bench PRIVATE "BENCH_COUNTING_VARIABLE=\"${counting_variable}\"" "BENCH_COUNTING_VALUE=\"${counting_value}\"")

# --- [OPERATIONS] -----------------------------------------------------------------------

function(add_benchmark target)
    add_folder_executable(${target} SOURCES "*.cpp" "*.mm" ${ARGN})
    target_link_libraries(${target} PRIVATE rasm-bench)
endfunction()
