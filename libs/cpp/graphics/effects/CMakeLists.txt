project(rasm-effects VERSION 0.1.0 DESCRIPTION "Draw skies, clouds, water, particles, glass and light over a view, and carry one picture into the next, with Metal functions and kernels")

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB_RECURSE plans CONFIGURE_DEPENDS "*.cpp")
add_library(${PROJECT_NAME} STATIC ${plans})
target_interface(${PROJECT_NAME})
target_limits(${PROJECT_NAME})
target_presets(${PROJECT_NAME})
target_link_libraries(
    ${PROJECT_NAME}
    PUBLIC rasm-charts rasm-imaging rasm-parameters rasm-reconstruction rasm-scheduling-abi rasm-shading rasm-vector rasm-viewport
    PRIVATE rasm-outcomes
)
