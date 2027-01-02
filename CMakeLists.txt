cmake_minimum_required(VERSION 4.5)

# --- [PROJECT] --------------------------------------------------------------------------

# --- [PORTS]

option(BUILD_TESTING "Suites, benchmarks and their support" ON)
if(NOT BUILD_TESTING)
    set(VCPKG_MANIFEST_NO_DEFAULT_FEATURES ON)
    file(READ "${CMAKE_CURRENT_SOURCE_DIR}/vcpkg.json" manifest)
    string(JSON defaults ARRAY_SPLIT "${manifest}" default-features)
    foreach(feature IN LISTS defaults)
        string(JSON name GET "${feature}")
        list(APPEND VCPKG_MANIFEST_FEATURES "${name}")
    endforeach()
    list(REMOVE_ITEM VCPKG_MANIFEST_FEATURES benchmark catch2)
    if("$ENV{PRESET_FAMILY}" STREQUAL "unreal")
        list(
            REMOVE_ITEM VCPKG_MANIFEST_FEATURES
            boost-scope
            exprtk
            libwebp
            oidn
            openvdb
            unordered-dense
        )
    endif()
endif()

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

include(.config/cmake/dialects.cmake)
set(CMAKE_COMPILE_WARNING_AS_ERROR ON)
set(CMAKE_LINK_WARNING_AS_ERROR ON)
set(CMAKE_LINK_LIBRARIES_ONLY_TARGETS ON)
set(CMAKE_LINK_LIBRARY_NEEDED_FRAMEWORK_ATTRIBUTES OVERRIDE=FRAMEWORK,DEFAULT)
set(CMAKE_OPTIMIZE_DEPENDENCIES ON)
set(CMAKE_BUILD_RPATH_USE_ORIGIN ON)
set(CMAKE_VISIBILITY_INLINES_HIDDEN ON)
foreach(language IN ITEMS C CXX OBJC OBJCXX)
    set(CMAKE_${language}_VISIBILITY_PRESET hidden)
endforeach()

# --- [TARGET_OPTIONS]

set(native_compile_options
    -Weverything
    -Wno-align-mismatch
    -Wno-c++98-compat-pedantic
    -Wno-c23-extensions
    -Wno-missing-designated-field-initializers
    -Wno-nullability-extension
    -Wno-objc-missing-property-synthesis
    -Wno-padded
    -Wno-pre-c11-compat
    -Wno-pre-c23-compat
    -Wno-selector-type-mismatch
    -Wno-switch-default
    -Wno-thread-safety-negative
    -Wno-undefined-func-template
    "$<$<AND:$<CXX_COMPILER_ID:Clang>,$<VERSION_GREATER_EQUAL:$<CXX_COMPILER_VERSION>,23>>:-Wno-lifetime-safety-lifetimebound-violation>"
    -ferror-limit=0
    "$<$<AND:$<BOOL:${TOOLCHAIN_SANITIZERS}>,$<PLATFORM_ID:Darwin>>:-O0>"
    "$<$<COMPILE_LANGUAGE:C>:-Wno-declaration-after-statement>"
    "$<$<COMPILE_LANGUAGE:C>:-Wno-empty-translation-unit>"
    "$<$<COMPILE_LANGUAGE:OBJC,OBJCXX>:-fobjc-arc>"
)
if(CMAKE_SYSTEM_PROCESSOR MATCHES "^(x86_64|AMD64)$" OR x86_64 IN_LIST CMAKE_OSX_ARCHITECTURES)
    list(APPEND native_compile_options -fmax-type-align=8)
endif()
set(native_link_options "$<$<LINK_LANGUAGE:OBJC,OBJCXX>:-fobjc-link-runtime>")

# --- [THIN_LTO]

set(TOOLCHAIN_LTO OFF CACHE BOOL "Compile and link Release targets with ThinLTO")
set(TOOLCHAIN_LTO_CACHE_DIR "$ENV{TOOLCHAIN_LTO_CACHE_DIR}" CACHE PATH "Incremental ThinLTO cache directory of Release links")
set(TOOLCHAIN_LTO_CACHE_EXPIRATION 86400 CACHE STRING "Seconds a ThinLTO cache entry no link reads stays before the linker prunes it")
set(TOOLCHAIN_LTO_CACHE_PERCENT 10 CACHE STRING "ThinLTO cache limit of Apple links as a percentage of available disk space")
set(TOOLCHAIN_LTO_CACHE_BYTES 8g CACHE STRING "ThinLTO cache limit of other links in bytes, with optional k, m or g suffix")
if(TOOLCHAIN_LTO)
    set(lto_link -flto=thin)
    set(lto_policy "prune_after=${TOOLCHAIN_LTO_CACHE_EXPIRATION}s:cache_size_bytes=${TOOLCHAIN_LTO_CACHE_BYTES}")
    if(TOOLCHAIN_LTO_CACHE_DIR AND APPLE)
        list(
            APPEND lto_link
            "LINKER:-cache_path_lto,${TOOLCHAIN_LTO_CACHE_DIR}"
            "LINKER:-prune_after_lto,${TOOLCHAIN_LTO_CACHE_EXPIRATION}"
            "LINKER:-max_relative_cache_size_lto,${TOOLCHAIN_LTO_CACHE_PERCENT}"
        )
    elseif(TOOLCHAIN_LTO_CACHE_DIR)
        list(APPEND lto_link "LINKER:--thinlto-cache-dir=${TOOLCHAIN_LTO_CACHE_DIR}" "LINKER:--thinlto-cache-policy=${lto_policy}")
    endif()
    list(TRANSFORM lto_link REPLACE "^(.+)$" "$<$<CONFIG:Release>:\\1>")
    list(APPEND native_compile_options "$<$<AND:$<CONFIG:Release>,$<NOT:$<STREQUAL:$<TARGET_PROPERTY:TYPE>,STATIC_LIBRARY>>>:-flto=thin>")
    list(APPEND native_link_options ${lto_link})
endif()

# --- [SEARCH_PATHS]

set(native_include_root "${CMAKE_CURRENT_SOURCE_DIR}/libs/cpp")
list(APPEND CMAKE_MODULE_PATH "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake")
list(APPEND CMAKE_PROJECT_INCLUDE "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake/package.cmake")

# --- [LINT]

if(CMAKE_CXX_CLANG_TIDY)
    if(ANALYSIS_MEMORY_MIB AND NOT CMAKE_JOB_POOL_COMPILE)
        cmake_host_system_information(RESULT memory QUERY TOTAL_PHYSICAL_MEMORY)
        math(EXPR slots "(${memory} + ${ANALYSIS_MEMORY_MIB} - 1) / ${ANALYSIS_MEMORY_MIB}")
        set_property(GLOBAL APPEND PROPERTY JOB_POOLS "analysis=${slots}")
        set(CMAKE_JOB_POOL_COMPILE analysis)
    endif()
    file(GLOB_RECURSE policies CONFIGURE_DEPENDS "${native_include_root}/.clang-tidy")
    list(PREPEND policies "${CMAKE_CURRENT_SOURCE_DIR}/.clang-tidy")
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${policies})
    foreach(policy IN LISTS policies)
        file(STRINGS "${policy}" rules REGEX "^[ \t]*[^ \t#]")
        list(APPEND checks ${rules})
    endforeach()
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

if(BUILD_TESTING)
    enable_testing()
endif()

# --- [EVERY_SYSTEM] ---------------------------------------------------------------------

add_subdirectory(libs/cpp/data/outcomes)
add_subdirectory(libs/cpp/graphics/emulation)
add_subdirectory(libs/cpp/data/parameters)
add_subdirectory(libs/cpp/graphics/shading)
add_subdirectory(libs/cpp/geometry/meshes)
add_subdirectory(libs/cpp/graphics/scheduling)
add_subdirectory(libs/cpp/graphics/imaging)
add_subdirectory(libs/cpp/graphics/reconstruction)
add_subdirectory(libs/cpp/graphics/vector)
add_subdirectory(libs/cpp/graphics/viewport)
add_subdirectory(libs/cpp/graphics/charts)
add_subdirectory(libs/cpp/graphics/materials)
if(NOT "$ENV{PRESET_FAMILY}" STREQUAL "unreal")
    add_subdirectory(libs/cpp/data/expressions)
    add_subdirectory(libs/cpp/graphics/material_looks)
    add_subdirectory(products/cli/mahak/rendering)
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
