# --- [MODULES] --------------------------------------------------------------------------

include(support/cpp/sources.cmake)
include(support/cpp/package/package.cmake)

# --- [SUPPORT] --------------------------------------------------------------------------

add_subdirectory(support/cpp/testing)
add_subdirectory(support/cpp/bench)
add_subdirectory(support/cpp/meshes)
if(APPLE AND NOT CMAKE_OSX_ARCHITECTURES)
    add_subdirectory(support/cpp/metal)
    add_subdirectory(support/cpp/materials)
    add_subdirectory(support/cpp/background)
    add_subdirectory(support/cpp/rhino_host)
endif()

# --- [SUITES] ---------------------------------------------------------------------------

add_subdirectory(libs/cpp/data/outcomes)
add_subdirectory(libs/cpp/geometry/meshes)
add_subdirectory(libs/cpp/graphics/materials/limits)
add_subdirectory(libs/cpp/graphics/materials/listing)
if(APPLE AND NOT CMAKE_OSX_ARCHITECTURES)
    add_subdirectory(libs/cpp/graphics/denoising)
    add_subdirectory(libs/cpp/graphics/effects)
    add_subdirectory(libs/cpp/graphics/imaging)
    add_subdirectory(libs/cpp/graphics/materials/baking)
    add_subdirectory(libs/cpp/graphics/reconstruction)
    add_subdirectory(libs/cpp/graphics/scheduling)
    add_subdirectory(libs/cpp/graphics/shading)
    add_subdirectory(libs/cpp/graphics/simulation)
    add_subdirectory(libs/cpp/graphics/vector)
    add_subdirectory(libs/cpp/graphics/viewport)
    add_subdirectory(libs/cpp/rhino/document)
    add_subdirectory(libs/cpp/rhino/events)
    add_subdirectory(libs/cpp/rhino/interactive)
    add_subdirectory(libs/cpp/rhino/modeling)
    add_subdirectory(libs/cpp/rhino/render)
    add_subdirectory(libs/cpp/rhino/session)
    add_subdirectory(libs/cpp/rhino/values)
    add_subdirectory(libs/cpp/rhino/viewport)
endif()

# --- [BENCHMARKS] -----------------------------------------------------------------------

add_subdirectory(benchmarks/cpp/geometry/meshes)
if(APPLE AND NOT CMAKE_OSX_ARCHITECTURES)
    add_subdirectory(benchmarks/cpp/graphics/denoising)
    add_subdirectory(benchmarks/cpp/graphics/imaging)
    add_subdirectory(benchmarks/cpp/graphics/materials)
    add_subdirectory(benchmarks/cpp/graphics/vector)
    add_subdirectory(benchmarks/cpp/rhino/events)
    add_subdirectory(benchmarks/cpp/rhino/interactive)
    add_subdirectory(benchmarks/cpp/rhino/modeling)
    add_subdirectory(benchmarks/cpp/rhino/render)
    add_subdirectory(benchmarks/cpp/rhino/values)
    add_subdirectory(benchmarks/cpp/rhino/viewport)
endif()
