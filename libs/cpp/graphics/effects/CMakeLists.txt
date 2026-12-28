project(rasm-effects VERSION 0.1.0 DESCRIPTION "Draw skies, clouds, water, particles, glass and light over a view, and carry one picture into the next, with Metal functions and kernels" LANGUAGES C)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies rasm-imaging rasm-reconstruction rasm-shading rasm-viewport)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} INTERFACE)
target_interface(${PROJECT_NAME})
target_link_libraries(${PROJECT_NAME} INTERFACE ${package_dependencies})
