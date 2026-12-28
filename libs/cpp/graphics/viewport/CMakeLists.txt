project(rasm-viewport VERSION 0.1.0 DESCRIPTION "Draw a frame of a model from a camera, with its sections, lines, marks and measures")
include("${CMAKE_CURRENT_LIST_DIR}/../shading/listing/listing.cmake")

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB plans CONFIGURE_DEPENDS "*.cpp")
add_library(${PROJECT_NAME} STATIC ${plans})
target_interface(${PROJECT_NAME})
target_limits(${PROJECT_NAME} graphics/viewport)
target_link_libraries(${PROJECT_NAME} PUBLIC rasm-imaging rasm-scheduling-abi rasm-shading rasm-vector PRIVATE rasm-outcomes)
