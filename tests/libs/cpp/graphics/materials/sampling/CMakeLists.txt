project(rasm-materials-sampling-tests LANGUAGES C CXX)

add_executable(${PROJECT_NAME} points_test.cpp)
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-materials-processor)
discover_cases(${PROJECT_NAME} TIMEOUT 300)
