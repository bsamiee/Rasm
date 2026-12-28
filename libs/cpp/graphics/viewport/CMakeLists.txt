project(rasm-viewport VERSION 0.1.0 DESCRIPTION "Draw a frame of a model from a camera, with its sections, lines, marks and measures")

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} INTERFACE)
target_interface(${PROJECT_NAME})
target_link_libraries(${PROJECT_NAME} INTERFACE rasm-imaging rasm-shading)
