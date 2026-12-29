project(rasm-graphics VERSION 0.1.0 DESCRIPTION "Give a picture film, print, light, drawings, charts or a clean moving view on a Metal 4 queue you own, from C, C# or Python")

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include(metallib)

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB units CONFIGURE_DEPENDS "*.cpp" "*.mm")
add_library(${PROJECT_NAME} SHARED ${units})
target_interface(${PROJECT_NAME})
target_components(
    ${PROJECT_NAME}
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
target_exports(
    ${PROJECT_NAME}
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
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-outcomes rasm-scheduling)
target_frameworks(${PROJECT_NAME} PRIVATE Foundation Metal)
target_metallib(${PROJECT_NAME} EMBEDDED_IN session.mm)
target_listing(${PROJECT_NAME})
