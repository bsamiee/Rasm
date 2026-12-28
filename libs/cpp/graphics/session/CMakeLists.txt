project(rasm-graphics VERSION 0.1.0 DESCRIPTION "Give a picture film, print, light, drawings, charts or a clean moving view on a Metal 4 queue you own, from C, C# or Python")

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include(metallib)
include("${CMAKE_CURRENT_LIST_DIR}/../shading/listing/listing.cmake")
set(packages
    rasm-charts
    rasm-effects
    rasm-imaging
    rasm-reconstruction
    rasm-reconstruction-frames
    rasm-scheduling-abi
    rasm-shading
    rasm-vector
    rasm-vector-pictures
    rasm-viewport
)
set(exports
    chart_
    effect_
    field_
    graphics_
    imaging_
    reconstruction_
    scheduling_
    shading_
    vector_
    viewport_
)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} SHARED presets.cpp session.mm)
target_interface(${PROJECT_NAME})
target_presets(${PROJECT_NAME} graphics/effects graphics/imaging graphics/shading graphics/vector)
target_components(${PROJECT_NAME} ${packages})
target_exports(${PROJECT_NAME} ${exports})
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-outcomes rasm-scheduling)
target_frameworks(${PROJECT_NAME} PRIVATE Foundation Metal)

# --- [SHADERS]

target_metallib(${PROJECT_NAME} INCLUDE_TARGETS ${packages} EMBEDDED_IN session.mm)

# --- [LISTING]

target_listing(${PROJECT_NAME} EXPORTS ${exports} PACKAGES ${packages} ${PROJECT_NAME})
