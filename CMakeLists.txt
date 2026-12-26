cmake_minimum_required(VERSION 4.5)

# --- [PROJECT] --------------------------------------------------------------------------

# --- [METADATA]

project(rasm SPDX_LICENSE MIT HOMEPAGE_URL "https://github.com/bsamiee/Rasm" LANGUAGES C CXX)
if(APPLE)
    enable_language(OBJC OBJCXX)
endif()

# --- [POLICY]

set(CMAKE_COMPILE_WARNING_AS_ERROR ON)
set(CMAKE_LINK_WARNING_AS_ERROR ON)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_C_EXTENSIONS OFF)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_LINK_LIBRARIES_ONLY_TARGETS ON)
set(CMAKE_OPTIMIZE_DEPENDENCIES ON)
set(CMAKE_BUILD_RPATH_USE_ORIGIN ON)
set(CMAKE_VISIBILITY_INLINES_HIDDEN ON)
foreach(language IN ITEMS C CXX OBJC OBJCXX)
    set(CMAKE_${language}_VISIBILITY_PRESET hidden)
endforeach()

# --- [SEARCH_PATHS]

list(APPEND CMAKE_MODULE_PATH "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake")
list(APPEND CMAKE_PROJECT_INCLUDE "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake/package.cmake")

# --- [LINT]

if(CMAKE_CXX_CLANG_TIDY)
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS .clang-tidy)
    file(READ "${CMAKE_CURRENT_SOURCE_DIR}/.clang-tidy" tidy_config)
    string(REGEX REPLACE "(^|\n)[ \t]*#[^\n]*" "" tidy_config "${tidy_config}")
    string(REGEX REPLACE "\n[ \t]*\n+" "\n" tidy_config "${tidy_config}")
    string(SHA256 digest "${tidy_config}")
    foreach(language IN ITEMS C CXX OBJC OBJCXX)
        list(APPEND CMAKE_${language}_CLANG_TIDY "--extra-arg=-DCLANG_TIDY_CONFIG=${digest}")
    endforeach()
    set(c_excluded_custom
        -custom-atomic-order,-custom-const-cast,-custom-copying-move,-custom-dangling-member-projection,-custom-eager-fallback,-custom-enumerator-fallback,-custom-fixed-member,-custom-impure-step,-custom-index-sequence,-custom-lambda-state,-custom-leading-return,-custom-loop-accumulator,-custom-member-visit,-custom-named-discard,-custom-nullable-pointer,-custom-objc-error-order,-custom-object-pointer-bit-cast,-custom-pair-signature,-custom-positional-table,-custom-presence-filter,-custom-rtti,-custom-self-assignment,-custom-special-members,-custom-tested-optional,-custom-throw-expression,-custom-throwing-member,-custom-try-boundary,-custom-type-test,-custom-union-access,-custom-unscoped-enum,-custom-untested-downcast,-custom-variant-access
    )
    list(TRANSFORM CMAKE_C_CLANG_TIDY REPLACE "^--checks=custom-\\*$" "--checks=custom-*,${c_excluded_custom}")
    list(APPEND CMAKE_CXX_CLANG_TIDY "--exclude-header-filter=[.]h$")
    list(APPEND CMAKE_OBJCXX_CLANG_TIDY "--exclude-header-filter=[.]h$")
endif()

# --- [OVERLAYS]

file(GLOB_RECURSE overlays CONFIGURE_DEPENDS .config/cmake/ports/* .config/cmake/triplets/*)
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${overlays})

# --- [TESTING]

option(BUILD_TESTING "Suites, benchmarks and their support" ON)
if(BUILD_TESTING)
    enable_testing()
    include(tests/support/cpp/package/package.cmake)
endif()

# --- [EVERY_SYSTEM] ---------------------------------------------------------------------

add_subdirectory(libs/cpp/data/handles)
add_subdirectory(libs/cpp/graphics/shading)
add_subdirectory(libs/cpp/graphics/imaging)
add_subdirectory(libs/cpp/graphics/viewport)

if(BUILD_TESTING)
    add_subdirectory(tests/support/cpp/catch2)
    add_subdirectory(tests/support/cpp/bench)
    add_subdirectory(tests/support/cpp/msl)
    add_subdirectory(tests/libs/cpp/data/handles)
    add_subdirectory(tests/libs/cpp/graphics/limits/functions)
    add_subdirectory(tests/libs/cpp/graphics/limits/stages)
    add_subdirectory(tests/libs/cpp/graphics/materials/documents)
    add_subdirectory(tests/benchmarks/cpp/data/handles)
endif()

# --- [APPLE] ----------------------------------------------------------------------------

if(APPLE)
    add_subdirectory(libs/cpp/graphics/effects)
    add_subdirectory(libs/cpp/graphics/vector)
endif()

# --- [APPLE_SILICON] --------------------------------------------------------------------

if(APPLE AND NOT CMAKE_OSX_ARCHITECTURES)
    # --- [LIBRARIES]

    add_subdirectory(libs/cpp/graphics/scheduling)
    add_subdirectory(libs/cpp/graphics/denoising)
    add_subdirectory(libs/cpp/graphics/effects/simulation)
    add_subdirectory(libs/cpp/graphics/vector/pictures)
    add_subdirectory(libs/cpp/graphics/materials)
    add_subdirectory(libs/cpp/rhino/values)
    add_subdirectory(libs/cpp/rhino/modeling)
    add_subdirectory(libs/cpp/rhino/render)
    add_subdirectory(libs/cpp/rhino/events)
    add_subdirectory(libs/cpp/rhino/document)
    add_subdirectory(libs/cpp/rhino/viewport)
    add_subdirectory(libs/cpp/rhino/interactive)
    add_subdirectory(libs/cpp/rhino/session)

    if(BUILD_TESTING)
        # --- [SUPPORT]

        add_subdirectory(tests/support/cpp/metal)
        add_subdirectory(tests/support/cpp/materials)
        add_subdirectory(tests/support/cpp/background)
        add_subdirectory(tests/support/cpp/rhino)

        # --- [SUITES]

        add_subdirectory(tests/libs/cpp/graphics/denoising)
        add_subdirectory(tests/libs/cpp/graphics/denoising/package)
        add_subdirectory(tests/libs/cpp/graphics/effects)
        add_subdirectory(tests/libs/cpp/graphics/effects/simulation)
        add_subdirectory(tests/libs/cpp/graphics/imaging)
        add_subdirectory(tests/libs/cpp/graphics/materials)
        add_subdirectory(tests/libs/cpp/graphics/scheduling)
        add_subdirectory(tests/libs/cpp/graphics/shading)
        add_subdirectory(tests/libs/cpp/graphics/vector)
        add_subdirectory(tests/libs/cpp/graphics/viewport)
        add_subdirectory(tests/libs/cpp/rhino/document)
        add_subdirectory(tests/libs/cpp/rhino/events)
        add_subdirectory(tests/libs/cpp/rhino/interactive)
        add_subdirectory(tests/libs/cpp/rhino/modeling)
        add_subdirectory(tests/libs/cpp/rhino/package)
        add_subdirectory(tests/libs/cpp/rhino/render)
        add_subdirectory(tests/libs/cpp/rhino/session)
        add_subdirectory(tests/libs/cpp/rhino/values)
        add_subdirectory(tests/libs/cpp/rhino/values/status)
        add_subdirectory(tests/libs/cpp/rhino/viewport)

        # --- [BENCHMARKS]

        add_subdirectory(tests/benchmarks/cpp/graphics/denoising)
        add_subdirectory(tests/benchmarks/cpp/graphics/imaging)
        add_subdirectory(tests/benchmarks/cpp/graphics/materials)
        add_subdirectory(tests/benchmarks/cpp/graphics/vector)
        add_subdirectory(tests/benchmarks/cpp/rhino/events)
        add_subdirectory(tests/benchmarks/cpp/rhino/interactive)
        add_subdirectory(tests/benchmarks/cpp/rhino/modeling)
        add_subdirectory(tests/benchmarks/cpp/rhino/render)
        add_subdirectory(tests/benchmarks/cpp/rhino/viewport)
    endif()
endif()
