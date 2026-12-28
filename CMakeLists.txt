cmake_minimum_required(VERSION 4.5)

# --- [PROJECT] --------------------------------------------------------------------------

# --- [METADATA]

project(rasm SPDX_LICENSE MIT HOMEPAGE_URL "https://github.com/bsamiee/Rasm" LANGUAGES C CXX)
if(APPLE)
    enable_language(OBJC OBJCXX)
endif()

# --- [PORT_LIBRARIES]

if(EXISTS "${VCPKG_INSTALLED_DIR}/${VCPKG_TARGET_TRIPLET}/bin/vec0.dll")
    file(COPY "${VCPKG_INSTALLED_DIR}/${VCPKG_TARGET_TRIPLET}/bin/vec0.dll" DESTINATION "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/sqlite-vec")
endif()

# --- [POLICY]

set(CMAKE_COMPILE_WARNING_AS_ERROR ON)
set(CMAKE_LINK_WARNING_AS_ERROR ON)
set(CMAKE_LINK_LIBRARIES_ONLY_TARGETS ON)
set(CMAKE_LINK_LIBRARY_NEEDED_FRAMEWORK_ATTRIBUTES OVERRIDE=FRAMEWORK,DEFAULT)
set(CMAKE_OPTIMIZE_DEPENDENCIES ON)
set(CMAKE_BUILD_RPATH_USE_ORIGIN ON)
set(CMAKE_VISIBILITY_INLINES_HIDDEN ON)
foreach(language IN ITEMS C CXX OBJC OBJCXX)
    set(CMAKE_${language}_STANDARD_REQUIRED ON)
    set(CMAKE_${language}_EXTENSIONS OFF)
    set(CMAKE_${language}_VISIBILITY_PRESET hidden)
endforeach()

# --- [SEARCH_PATHS]

set(native_include_root "${CMAKE_CURRENT_SOURCE_DIR}/libs/cpp")
list(APPEND CMAKE_MODULE_PATH "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake")
list(APPEND CMAKE_PROJECT_INCLUDE "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake/package.cmake")

# --- [LINT]

if(CMAKE_CXX_CLANG_TIDY)
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS .clang-tidy)
    file(STRINGS "${CMAKE_CURRENT_SOURCE_DIR}/.clang-tidy" checks REGEX "^[ \t]*[^ \t#]")
    string(SHA256 digest "${checks}")
    foreach(language IN ITEMS C CXX OBJC OBJCXX)
        list(APPEND CMAKE_${language}_CLANG_TIDY "--extra-arg=-DCLANG_TIDY_CONFIG=${digest}")
    endforeach()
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
endif()

# --- [EVERY_SYSTEM] ---------------------------------------------------------------------

add_subdirectory(libs/cpp/data/outcomes)
add_subdirectory(libs/cpp/graphics/shading)
add_subdirectory(libs/cpp/geometry/meshes)
add_subdirectory(libs/cpp/graphics/scheduling)
add_subdirectory(libs/cpp/graphics/emulation)
add_subdirectory(libs/cpp/graphics/imaging)
add_subdirectory(libs/cpp/graphics/reconstruction)
add_subdirectory(libs/cpp/graphics/vector)
add_subdirectory(libs/cpp/graphics/viewport)
add_subdirectory(libs/cpp/graphics/charts)
add_subdirectory(libs/cpp/graphics/materials)
if(NOT VCPKG_MANIFEST_NO_DEFAULT_FEATURES)
    add_subdirectory(libs/cpp/graphics/material_looks)
endif()

# --- [APPLE] ----------------------------------------------------------------------------

if(APPLE)
    add_subdirectory(libs/cpp/graphics/effects)
endif()

# --- [APPLE_SILICON] --------------------------------------------------------------------

if(APPLE AND NOT CMAKE_OSX_ARCHITECTURES)
    add_subdirectory(libs/cpp/graphics/denoising)
    add_subdirectory(libs/cpp/graphics/simulation)
    add_subdirectory(libs/cpp/graphics/session)
    add_subdirectory(libs/cpp/rhino)
endif()

# --- [TESTS] ----------------------------------------------------------------------------

if(BUILD_TESTING)
    add_subdirectory(tests)
endif()
