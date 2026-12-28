project(rasm-bench LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(benchmark CONFIG REQUIRED GLOBAL)
find_package(cpptrace CONFIG REQUIRED GLOBAL)
find_package(glaze CONFIG REQUIRED GLOBAL)
find_package(magic_enum CONFIG REQUIRED GLOBAL)
find_package(xxHash CONFIG REQUIRED GLOBAL)

# --- [TARGETS] --------------------------------------------------------------------------

# --- [RUNNER]

add_library(rasm-bench STATIC runner.cpp)
target_sources(rasm-bench PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS .. FILES counters.hpp heap.hpp host.hpp PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES metric.hpp results.hpp runner.hpp)
target_link_libraries(rasm-bench PUBLIC benchmark::benchmark PRIVATE cpptrace::cpptrace glaze::glaze magic_enum::magic_enum xxHash::xxhash)
if(APPLE)
    target_sources(rasm-bench PRIVATE host_apple.mm)
    target_frameworks(rasm-bench PRIVATE CoreFoundation Foundation IOKit)
    target_link_options(rasm-bench INTERFACE LINKER:-U,_bench_heap_recorder)
elseif(WIN32)
    target_sources(rasm-bench PRIVATE heap.cpp heap_windows.cpp host_windows.cpp)
else()
    target_sources(rasm-bench PRIVATE host_linux.cpp)
endif()

# --- [HEAP]

if(NOT WIN32 AND NOT TOOLCHAIN_SANITIZERS)
    add_library(rasm-bench-heap SHARED heap.cpp)
    target_sources(rasm-bench-heap PRIVATE FILE_SET private_headers TYPE HEADERS FILES counters.hpp heap.hpp)
    target_link_libraries(rasm-bench-heap PRIVATE xxHash::xxhash)
    if(APPLE)
        find_library(objc_library objc NO_CACHE REQUIRED)
        target_sources(rasm-bench-heap PRIVATE heap_apple.cpp)
        target_link_libraries(rasm-bench-heap PRIVATE "${objc_library}")
    else()
        target_sources(rasm-bench-heap PRIVATE heap_linux.cpp)
    endif()
    add_dependencies(rasm-bench rasm-bench-heap)
    target_compile_definitions(rasm-bench PRIVATE "BENCH_HEAP_LIBRARY=\"${PROJECT_NAME}/$<TARGET_FILE_NAME:rasm-bench-heap>\"")
endif()

# --- [OPERATIONS] -----------------------------------------------------------------------

function(add_benchmark target)
    add_folder_executable(${target} SOURCES "*.cpp" "*.mm" ${ARGN})
    target_link_libraries(${target} PRIVATE rasm-bench)
endfunction()
