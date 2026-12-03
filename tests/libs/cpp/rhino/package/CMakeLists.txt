cmake_minimum_required(VERSION 4.5)

if(NOT TARGET rasm-rhino)
    return()
endif()

project(rasm-rhino-package-tests LANGUAGES NONE)

# --- [TESTS] ----------------------------------------------------------------------------

set(prefix "${CMAKE_CURRENT_BINARY_DIR}/consumer/prefix")
add_custom_target(rasm-rhino-consumer-package ALL)
add_dependencies(rasm-rhino-consumer-package rasm-rhino)
add_test(
    NAME rasm-rhino-consumer-empty
    COMMAND "${CMAKE_COMMAND}" -E rm -rf "${prefix}"
)
add_test(
    NAME rasm-rhino-consumer-install
    COMMAND "${CMAKE_COMMAND}" --install "${rasm-rhino_BINARY_DIR}" --prefix "${prefix}"
)
add_test(
    NAME rasm-rhino-consumer
    COMMAND
        "${CMAKE_CTEST_COMMAND}" --build-and-test "${CMAKE_CURRENT_SOURCE_DIR}/consumer" "${CMAKE_CURRENT_BINARY_DIR}/consumer/build" --build-generator "${CMAKE_GENERATOR}" --build-options
        "-DCMAKE_TOOLCHAIN_FILE=${VCPKG_CHAINLOAD_TOOLCHAIN_FILE}" "-DCMAKE_BUILD_TYPE=${CMAKE_BUILD_TYPE}" "-DRASM_SANITIZERS=${RASM_SANITIZERS}"
        "-DCMAKE_PREFIX_PATH=${prefix};${VCPKG_INSTALLED_DIR}/${VCPKG_TARGET_TRIPLET}" --test-command "${CMAKE_CTEST_COMMAND}" --output-on-failure --no-tests=error
)
set_tests_properties(rasm-rhino-consumer-empty PROPERTIES FIXTURES_SETUP rasm-rhino-consumer-prefix)
set_tests_properties(rasm-rhino-consumer-install PROPERTIES FIXTURES_REQUIRED rasm-rhino-consumer-prefix FIXTURES_SETUP rasm-rhino-consumer)
set_tests_properties(rasm-rhino-consumer PROPERTIES FIXTURES_REQUIRED rasm-rhino-consumer)
