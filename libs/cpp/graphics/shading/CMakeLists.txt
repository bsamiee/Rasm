project(rasm-shading VERSION 0.1.0 DESCRIPTION "Dual C23/MSL shading primitives, fields, noise, and optical helpers" LANGUAGES C)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} INTERFACE)
target_interface(${PROJECT_NAME})
