project(rasm-viewport VERSION 0.1.0 DESCRIPTION "Draw a frame of a model from a camera, with its sections, lines, marks and measures" LANGUAGES C)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies rasm-imaging rasm-shading)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} INTERFACE)
target_interface(${PROJECT_NAME})
target_link_libraries(${PROJECT_NAME} INTERFACE ${package_dependencies})
