project(rasm-pacing VERSION 0.1.0 DESCRIPTION "Command budget, GPU time share and patience for paced work" LANGUAGES C)

set(package_dependencies rasm-shading)

add_library(${PROJECT_NAME} INTERFACE)
target_compile_features(${PROJECT_NAME} INTERFACE c_std_23)
target_compile_options(${PROJECT_NAME} INTERFACE "$<$<COMPILE_LANGUAGE:Swift>:SHELL:-Xcc -std=c2y>")
target_sources(${PROJECT_NAME} INTERFACE FILE_SET HEADERS BASE_DIRS ../.. FILES pace.h FILE_SET clang_module TYPE HEADERS BASE_DIRS ../.. FILES module.modulemap)
target_link_libraries(${PROJECT_NAME} INTERFACE ${package_dependencies})
