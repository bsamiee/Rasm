project(rasm-materials-limits-tests LANGUAGES C CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_program(jq jq REQUIRED)

# --- [FUNCTIONS] ------------------------------------------------------------------------

add_executable(${PROJECT_NAME} functions_test.cpp)
target_sources(${PROJECT_NAME} PRIVATE FILE_SET HEADERS FILES functions.hpp)
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-shading)
target_metal_sources(${PROJECT_NAME} SOURCES functions.cpp INCLUDES "${CMAKE_SOURCE_DIR}/libs/cpp" "${CMAKE_CURRENT_SOURCE_DIR}")
discover_cases(${PROJECT_NAME})

# --- [STAGES] ---------------------------------------------------------------------------

set(cases "${CMAKE_CURRENT_BINARY_DIR}/cases.cpp")
add_custom_command(
    OUTPUT "${cases}"
    COMMAND "${jq}" -r -f "${CMAKE_CURRENT_SOURCE_DIR}/cases.jq" "$<TARGET_FILE_DIR:rasm-materials-processor>/rasm-materials-processor.json" > "${cases}"
    DEPENDS cases.jq rasm-materials-processor
    CODEGEN
    VERBATIM
)
add_executable(rasm-stage-limits-tests stages_test.cpp "${cases}")
target_sources(rasm-stage-limits-tests PRIVATE FILE_SET HEADERS BASE_DIRS "${CMAKE_CURRENT_SOURCE_DIR}" "${CMAKE_SOURCE_DIR}/tests/libs/cpp" FILES stages.hpp ../answers.hpp)
target_link_libraries(rasm-stage-limits-tests PRIVATE rasm-materials-processor)
discover_cases(rasm-stage-limits-tests TIMEOUT 1200)
