cmake_minimum_required(VERSION 4.5)

# --- [PROJECT] --------------------------------------------------------------------------

project(rasm SPDX_LICENSE MIT HOMEPAGE_URL "https://github.com/bsamiee/Rasm" LANGUAGES CXX)

# --- [POLICY] ---------------------------------------------------------------------------

set(CMAKE_COMPILE_WARNING_AS_ERROR ON)
set(CMAKE_LINK_WARNING_AS_ERROR ON)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_C_EXTENSIONS OFF)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_LINK_LIBRARIES_ONLY_TARGETS ON)
set(CMAKE_OPTIMIZE_DEPENDENCIES ON)
set(CMAKE_C_VISIBILITY_PRESET hidden)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_OBJC_VISIBILITY_PRESET hidden)
set(CMAKE_OBJCXX_VISIBILITY_PRESET hidden)
set(CMAKE_VISIBILITY_INLINES_HIDDEN ON)

# --- [SEARCH_PATHS] ---------------------------------------------------------------------

list(APPEND CMAKE_MODULE_PATH "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake")
list(APPEND CMAKE_PROJECT_INCLUDE "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake/package.cmake")

# --- [OVERLAYS] -------------------------------------------------------------------------

file(READ "${CMAKE_CURRENT_SOURCE_DIR}/vcpkg.json" manifest)
foreach(kind IN ITEMS overlay-triplets overlay-ports)
    string(JSON roots ARRAY_SPLIT "${manifest}" configuration ${kind})
    foreach(root IN LISTS roots)
        string(JSON root GET "${root}")
        file(GLOB_RECURSE overlays CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/${root}/*")
        set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${overlays})
    endforeach()
endforeach()

# --- [TESTS] ----------------------------------------------------------------------------

enable_testing()

# --- [MEMBERS] --------------------------------------------------------------------------

add_subdirectory(libs/cpp/data/handles)

add_subdirectory(libs/cpp/graphics/shading)
add_subdirectory(libs/cpp/graphics/imaging)
add_subdirectory(libs/cpp/graphics/denoising)

include(CheckIncludeFileCXX)
check_include_file_cxx(simd/vector_types.h HAVE_SIMD_VECTOR_TYPES)
if(HAVE_SIMD_VECTOR_TYPES)
    add_subdirectory(libs/cpp/graphics/effects)
    add_subdirectory(libs/cpp/graphics/vector)
endif()

add_subdirectory(libs/cpp/rhino/values)
add_subdirectory(libs/cpp/rhino/modeling)
add_subdirectory(libs/cpp/rhino/document)
add_subdirectory(libs/cpp/rhino/events)
add_subdirectory(libs/cpp/rhino/viewport)
add_subdirectory(libs/cpp/rhino/interactive)
add_subdirectory(libs/cpp/rhino/render)
add_subdirectory(libs/cpp/rhino/session)

# --- [TEST_SUPPORT] ---------------------------------------------------------------------

include(tests/support/cpp/package/package.cmake)
add_subdirectory(tests/support/cpp/catch2)
add_subdirectory(tests/support/cpp/bench)
add_subdirectory(tests/support/cpp/metal)
add_subdirectory(tests/support/cpp/background)
add_subdirectory(tests/support/cpp/rhino)

# --- [SUITES] ---------------------------------------------------------------------------

add_subdirectory(tests/libs/cpp/data/handles)
add_subdirectory(tests/libs/cpp/graphics/denoising)
add_subdirectory(tests/libs/cpp/graphics/denoising/package)
add_subdirectory(tests/libs/cpp/graphics/imaging)
add_subdirectory(tests/libs/cpp/graphics/shading)
add_subdirectory(tests/libs/cpp/graphics/vector)
add_subdirectory(tests/libs/cpp/rhino/values)
add_subdirectory(tests/libs/cpp/rhino/modeling)
add_subdirectory(tests/libs/cpp/rhino/document)
add_subdirectory(tests/libs/cpp/rhino/events)
add_subdirectory(tests/libs/cpp/rhino/viewport)
add_subdirectory(tests/libs/cpp/rhino/interactive)
add_subdirectory(tests/libs/cpp/rhino/session)
add_subdirectory(tests/libs/cpp/rhino/package)

# --- [BENCHMARKS] -----------------------------------------------------------------------

add_subdirectory(tests/benchmarks/cpp/data/handles)
add_subdirectory(tests/benchmarks/cpp/graphics/imaging)
add_subdirectory(tests/benchmarks/cpp/graphics/denoising)
add_subdirectory(tests/benchmarks/cpp/graphics/vector)
add_subdirectory(tests/benchmarks/cpp/rhino/modeling)
add_subdirectory(tests/benchmarks/cpp/rhino/document)
add_subdirectory(tests/benchmarks/cpp/rhino/events)
add_subdirectory(tests/benchmarks/cpp/rhino/viewport)
add_subdirectory(tests/benchmarks/cpp/rhino/render)
add_subdirectory(tests/benchmarks/cpp/rhino/interactive)
