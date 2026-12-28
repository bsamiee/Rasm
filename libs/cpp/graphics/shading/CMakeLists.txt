project(rasm-shading VERSION 0.1.0 DESCRIPTION "Compute light, color, fields, noise, sampling and geometry with one set of functions in C and in Metal shaders" LANGUAGES C)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} INTERFACE)
target_interface(${PROJECT_NAME})
