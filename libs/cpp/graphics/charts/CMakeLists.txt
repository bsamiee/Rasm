project(rasm-charts VERSION 0.1.0 DESCRIPTION "Draw columns of data in a frame on a page or a plane of a model, as colored pictures, bins, marks, bars, series and flow")
include("${CMAKE_CURRENT_LIST_DIR}/../shading/listing/listing.cmake")

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB plans CONFIGURE_DEPENDS "*.cpp")
add_library(${PROJECT_NAME} STATIC ${plans})
target_interface(${PROJECT_NAME})
target_limits(${PROJECT_NAME} graphics/charts)
target_link_libraries(${PROJECT_NAME} PUBLIC rasm-scheduling-abi rasm-shading rasm-vector PRIVATE rasm-outcomes)
