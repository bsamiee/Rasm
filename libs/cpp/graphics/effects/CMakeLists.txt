project(rasm-effects VERSION 0.1.0 DESCRIPTION "Draw skies, clouds, water, particles, glass and light over a view, and carry one picture into the next, with Metal functions and kernels")
include("${CMAKE_CURRENT_LIST_DIR}/../shading/listing/listing.cmake")

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB_RECURSE plans CONFIGURE_DEPENDS "*.cpp")
add_library(${PROJECT_NAME} STATIC ${plans})
target_interface(${PROJECT_NAME})
target_limits(${PROJECT_NAME} graphics/effects)
target_link_libraries(
    ${PROJECT_NAME}
    PUBLIC rasm-charts rasm-imaging rasm-reconstruction rasm-scheduling-abi rasm-shading rasm-viewport
    PRIVATE rasm-outcomes
)
