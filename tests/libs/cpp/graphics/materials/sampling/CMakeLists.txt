project(rasm-materials-sampling-tests LANGUAGES C CXX)

add_executable(${PROJECT_NAME} formings_test.cpp points_test.cpp "${CMAKE_SOURCE_DIR}/libs/cpp/graphics/materials/baking/formings.cpp")
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-materials-processor)
discover_cases(${PROJECT_NAME} TIMEOUT 300)
