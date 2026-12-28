project(rasm-shading VERSION 0.1.0 DESCRIPTION "Compute light, color, fields, noise, sampling and geometry with one set of functions in C and in Metal shaders" LANGUAGES C CXX)

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB_RECURSE units CONFIGURE_DEPENDS "*.cpp")
add_library(${PROJECT_NAME} STATIC ${units})
set_property(TARGET ${PROJECT_NAME} PROPERTY CXX_VISIBILITY_PRESET default)
target_interface(${PROJECT_NAME})
