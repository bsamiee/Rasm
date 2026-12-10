if(NOT TARGET rasm-metal)
    return()
endif()

project(rasm-metal-package-tests LANGUAGES NONE)

# --- [TESTS] ----------------------------------------------------------------------------

get_target_property(headers rasm-metal HEADER_SET)
get_target_property(base rasm-metal HEADER_DIRS)
cmake_path(NORMAL_PATH base)
set(inventory "")
foreach(header IN LISTS headers)
    cmake_path(NORMAL_PATH header)
    cmake_path(RELATIVE_PATH header BASE_DIRECTORY "${base}" OUTPUT_VARIABLE relative)
    list(APPEND inventory "${relative}")
endforeach()
if(NOT inventory)
    message(FATAL_ERROR "Failed to derive public header inventory for rasm-metal from base ${base}")
endif()
list(SORT inventory)
list(JOIN inventory "\n" inventory)
set(expected_headers "${CMAKE_CURRENT_BINARY_DIR}/headers.txt")
file(CONFIGURE OUTPUT "${expected_headers}" CONTENT "${inventory}\n" @ONLY)

set(stage "${CMAKE_CURRENT_BINARY_DIR}/consumer/stage")
set(prefix "${CMAKE_CURRENT_BINARY_DIR}/consumer/prefix")
set(build "${CMAKE_CURRENT_BINARY_DIR}/consumer/build")
add_custom_target(rasm-metal-consumer-package ALL)
add_dependencies(rasm-metal-consumer-package rasm-metal)

add_test(
    NAME rasm-metal-consumer-empty
    COMMAND "${CMAKE_COMMAND}" -E rm -rf "${stage}" "${prefix}" "${build}"
)
add_test(
    NAME rasm-metal-consumer-install
    COMMAND "${CMAKE_COMMAND}" --install "${rasm-metal_BINARY_DIR}" --prefix "${stage}" --config "$<CONFIG>"
)
add_test(
    NAME rasm-metal-consumer-relocate
    COMMAND "${CMAKE_COMMAND}" -E rename "${stage}" "${prefix}"
)
add_test(
    NAME rasm-metal-consumer
    COMMAND
        "${CMAKE_CTEST_COMMAND}" -C "$<CONFIG>" --build-and-test "${CMAKE_CURRENT_SOURCE_DIR}/consumer" "${build}" --build-generator "${CMAKE_GENERATOR}" --build-options
        "-DCMAKE_TOOLCHAIN_FILE=${VCPKG_CHAINLOAD_TOOLCHAIN_FILE}" "-DCMAKE_BUILD_TYPE=${CMAKE_BUILD_TYPE}" "-DRASM_SANITIZERS=${RASM_SANITIZERS}" "-DCMAKE_C_COMPILER=${CMAKE_C_COMPILER}"
        "-DCMAKE_CXX_COMPILER=${CMAKE_CXX_COMPILER}" "-DCMAKE_OSX_SYSROOT=${CMAKE_OSX_SYSROOT}" "-DCMAKE_OSX_ARCHITECTURES=${CMAKE_OSX_ARCHITECTURES}"
        "-DCMAKE_OSX_DEPLOYMENT_TARGET=${CMAKE_OSX_DEPLOYMENT_TARGET}" "-DCMAKE_PREFIX_PATH=${prefix}" "-Dexpected_headers=${expected_headers}"
        "-Dexpected_exports=${rasm-metal_BINARY_DIR}/rasm-metal.exports" --test-command "${CMAKE_CTEST_COMMAND}" -C "$<CONFIG>" --output-on-failure --no-tests=error
)
set_tests_properties(rasm-metal-consumer-empty PROPERTIES FIXTURES_SETUP rasm-metal-consumer-empty)
set_tests_properties(rasm-metal-consumer-install PROPERTIES FIXTURES_REQUIRED rasm-metal-consumer-empty FIXTURES_SETUP rasm-metal-consumer-installed)
set_tests_properties(rasm-metal-consumer-relocate PROPERTIES FIXTURES_REQUIRED rasm-metal-consumer-installed FIXTURES_SETUP rasm-metal-consumer-relocated)
set_tests_properties(rasm-metal-consumer PROPERTIES FIXTURES_REQUIRED rasm-metal-consumer-relocated)
