project(rasm-materials-textiles-tests LANGUAGES C CXX)

add_executable(${PROJECT_NAME} weave_test.cpp)
target_sources(${PROJECT_NAME} PRIVATE FILE_SET HEADERS BASE_DIRS "${CMAKE_SOURCE_DIR}/tests/libs/cpp" FILES ../answers.hpp)
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-materials-processor)
discover_cases(${PROJECT_NAME} TIMEOUT 300)
