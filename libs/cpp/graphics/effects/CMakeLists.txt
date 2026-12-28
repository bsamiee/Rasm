project(rasm-effects-layouts VERSION 0.1.0 DESCRIPTION "Dual C23/MSL effect layouts, MSL operations, and material kernels" LANGUAGES C)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies rasm-imaging-shaders rasm-reconstruction rasm-shading rasm-viewport)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} INTERFACE)
target_interface(${PROJECT_NAME})
target_link_libraries(${PROJECT_NAME} INTERFACE ${package_dependencies})
