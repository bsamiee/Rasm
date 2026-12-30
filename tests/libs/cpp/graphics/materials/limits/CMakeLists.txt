project(rasm-materials-limits-tests LANGUAGES C CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_program(jq jq REQUIRED)

# --- [FUNCTIONS] ------------------------------------------------------------------------

add_executable(${PROJECT_NAME} functions_test.cpp)
target_sources(${PROJECT_NAME} PRIVATE FILE_SET HEADERS FILES functions.hxx)
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-parameters rasm-shading)
target_metal_sources(${PROJECT_NAME} SOURCES functions.cpp "${native_include_root}/graphics/materials/fields/stages.metal" INCLUDES "${native_include_root}" "${CMAKE_CURRENT_SOURCE_DIR}")
discover_cases(${PROJECT_NAME})

# --- [STAGES] ---------------------------------------------------------------------------

set(cases "${CMAKE_CURRENT_BINARY_DIR}/cases.cpp")
set(listing "$<TARGET_FILE_DIR:rasm-materials-processor>/rasm-materials-processor.json")
add_custom_command(
    OUTPUT "${cases}"
    COMMAND "${jq}" -r -f "${CMAKE_CURRENT_SOURCE_DIR}/cases.jq" "${listing}" > "${cases}"
    DEPENDS cases.jq "${listing}"
    CODEGEN
    DEPENDS_EXPLICIT_ONLY
    VERBATIM
)
add_executable(
    rasm-stage-limits-tests
    designs_test.cpp
    atlas_test.cpp
    formings_test.cpp
    points_test.cpp
    stages_test.cpp
    weave_test.cpp
    "${native_include_root}/graphics/materials/baking/formings.cpp"
    "${cases}"
)
target_sources(
    rasm-stage-limits-tests
    PRIVATE
        FILE_SET HEADERS
            BASE_DIRS "${CMAKE_SOURCE_DIR}/tests/libs/cpp" "${CMAKE_SOURCE_DIR}/tests/support/cpp"
            FILES ../rain.hxx answers.hxx stages.hxx "${CMAKE_SOURCE_DIR}/tests/support/cpp/materials/answers.hxx"
)
target_link_libraries(rasm-stage-limits-tests PRIVATE rasm-materials-processor rasm-meshes rasm-outcomes rasm-test-meshes)
discover_cases(rasm-stage-limits-tests TIMEOUT 1200)

# --- [PACKAGES] -------------------------------------------------------------------------

test_package(rasm-meshes)
