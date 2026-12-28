project(
    rasm-effects
    VERSION 0.1.0
    DESCRIPTION "Draw skies, clouds, water, particles, glass and light over a view, and carry one picture into the next, with Metal functions and kernels"
    LANGUAGES C CXX
)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies
    rasm-imaging
    rasm-outcomes
    rasm-reconstruction
    rasm-scheduling
    rasm-shading
    rasm-viewport
)

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB_RECURSE plans CONFIGURE_DEPENDS "*.cpp")
add_library(${PROJECT_NAME} STATIC ${plans})
set_property(TARGET ${PROJECT_NAME} PROPERTY CXX_VISIBILITY_PRESET default)
target_interface(${PROJECT_NAME})
target_link_libraries(
    ${PROJECT_NAME}
    PUBLIC rasm-imaging rasm-reconstruction rasm-scheduling-abi rasm-shading rasm-viewport
    PRIVATE rasm-outcomes
)
