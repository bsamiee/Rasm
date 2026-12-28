project(rasm-viewport VERSION 0.1.0 DESCRIPTION "Draw a frame of a model from a camera, with its sections, lines, marks and measures" LANGUAGES C CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies rasm-imaging rasm-scheduling rasm-shading rasm-vector)

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB plans CONFIGURE_DEPENDS "*.cpp")
add_library(${PROJECT_NAME} STATIC ${plans})
set_property(TARGET ${PROJECT_NAME} PROPERTY CXX_VISIBILITY_PRESET default)
target_interface(${PROJECT_NAME})
target_link_libraries(${PROJECT_NAME} PUBLIC rasm-imaging rasm-scheduling-abi rasm-shading rasm-vector)
