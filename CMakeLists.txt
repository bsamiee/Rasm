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
foreach(language IN ITEMS C CXX OBJC OBJCXX)
    set(CMAKE_${language}_VISIBILITY_PRESET hidden)
endforeach()
set(CMAKE_VISIBILITY_INLINES_HIDDEN ON)

# --- [SEARCH_PATHS]

list(APPEND CMAKE_MODULE_PATH "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake")
list(APPEND CMAKE_PROJECT_INCLUDE "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake/package.cmake")

# --- [OVERLAYS]

block()
    file(READ "${CMAKE_CURRENT_SOURCE_DIR}/vcpkg.json" manifest)
    string(JSON triplet_roots ARRAY_SPLIT "${manifest}" configuration overlay-triplets)
    string(JSON port_roots ARRAY_SPLIT "${manifest}" configuration overlay-ports)
    set(triplets ${VCPKG_TARGET_TRIPLET} ${VCPKG_HOST_TRIPLET})
    list(REMOVE_DUPLICATES triplets)
    foreach(triplet IN LISTS triplets)
        foreach(root IN LISTS triplet_roots)
            string(JSON dir GET "${root}")
            set(path "${CMAKE_CURRENT_SOURCE_DIR}/${dir}/${triplet}.cmake")
            if(EXISTS "${path}")
                block()
                    include("${path}")
                endblock()
                break()
            endif()
        endforeach()
    endforeach()
    foreach(root IN LISTS port_roots)
        string(JSON dir GET "${root}")
        cmake_path(ABSOLUTE_PATH dir NORMALIZE)
        file(GLOB ports RELATIVE "${dir}" CONFIGURE_DEPENDS "${dir}/*")
        foreach(port IN LISTS ports)
            foreach(triplet IN LISTS triplets)
                if(IS_DIRECTORY "${VCPKG_INSTALLED_DIR}/${triplet}/share/${port}")
                    file(GLOB_RECURSE inputs CONFIGURE_DEPENDS "${dir}/${port}/*")
                    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${inputs})
                    break()
                endif()
            endforeach()
        endforeach()
    endforeach()
endblock()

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

if(BUILD_TESTING)
    add_subdirectory(tests/support/cpp/catch2)
    add_subdirectory(tests/support/cpp/bench)
    add_subdirectory(tests/libs/cpp/data/handles)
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

    add_subdirectory(libs/cpp/graphics/denoising)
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
        add_subdirectory(tests/support/cpp/background)
        add_subdirectory(tests/support/cpp/rhino)

        # --- [SUITES]

        add_subdirectory(tests/libs/cpp/graphics/denoising)
        add_subdirectory(tests/libs/cpp/graphics/denoising/package)
        add_subdirectory(tests/libs/cpp/graphics/effects)
        add_subdirectory(tests/libs/cpp/graphics/imaging)
        add_subdirectory(tests/libs/cpp/graphics/shading)
        add_subdirectory(tests/libs/cpp/graphics/vector)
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
        add_subdirectory(tests/benchmarks/cpp/graphics/vector)
        add_subdirectory(tests/benchmarks/cpp/rhino/events)
        add_subdirectory(tests/benchmarks/cpp/rhino/interactive)
        add_subdirectory(tests/benchmarks/cpp/rhino/modeling)
        add_subdirectory(tests/benchmarks/cpp/rhino/render)
        add_subdirectory(tests/benchmarks/cpp/rhino/viewport)
    endif()
endif()
