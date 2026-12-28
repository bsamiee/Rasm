project(rasm-pacing VERSION 0.1.0 DESCRIPTION "Command budget, GPU time share and patience for paced work" LANGUAGES C)

set(package_dependencies rasm-shading)

add_library(${PROJECT_NAME} INTERFACE)
target_interface(${PROJECT_NAME})
target_link_libraries(${PROJECT_NAME} INTERFACE ${package_dependencies})
