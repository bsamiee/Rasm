project(rasm-charts VERSION 0.1.0 DESCRIPTION "Draw columns of data in a frame on a page or a plane of a model, as colored pictures, bins, marks, bars, series and flow" LANGUAGES C CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies rasm-scheduling rasm-shading)

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB plans CONFIGURE_DEPENDS "*.cpp")
add_library(${PROJECT_NAME} STATIC ${plans})
set_property(TARGET ${PROJECT_NAME} PROPERTY CXX_VISIBILITY_PRESET default)
target_interface(${PROJECT_NAME})
target_link_libraries(${PROJECT_NAME} PUBLIC rasm-scheduling-abi rasm-shading)
