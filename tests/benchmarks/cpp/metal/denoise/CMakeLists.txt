if(NOT "benchmark" IN_LIST VCPKG_MANIFEST_FEATURES OR NOT TARGET rasm-metal)
    return()
endif()

project(rasm-metal-denoise-bench LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(benchmark CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-metal-denoise-bench main.mm ../../runner.cpp)
target_sources(
    rasm-metal-denoise-bench
    PRIVATE
        FILE_SET HEADERS
        BASE_DIRS "${CMAKE_CURRENT_SOURCE_DIR}/../.."
        FILES "${CMAKE_CURRENT_SOURCE_DIR}/../../runner.hpp"
)
target_link_libraries(
    rasm-metal-denoise-bench
    PRIVATE rasm-metal benchmark::benchmark
)
target_link_options(rasm-metal-denoise-bench PRIVATE "SHELL:-framework Metal")
set_target_properties(
    rasm-metal-denoise-bench
    PROPERTIES
        BUILD_RPATH
            "${VCPKG_INSTALLED_DIR}/${VCPKG_TARGET_TRIPLET}/lib;$<TARGET_FILE_DIR:rasm-metal>"
)
