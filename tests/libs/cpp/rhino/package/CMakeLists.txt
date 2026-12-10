if(NOT TARGET rasm-rhino)
    return()
endif()

project(rasm-rhino-package-tests LANGUAGES NONE)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(rhino_sdk_cpp REQUIRED)
string(REGEX MATCH "^[0-9]+" rhino_major "${rhino_sdk_cpp_VERSION}")
find_path(
    rhino_frameworks
    NAMES RhCore.framework
    PATHS "$ENV{HOME}/Applications/Rhino ${rhino_major}.app/Contents/Frameworks" "/Applications/Rhino ${rhino_major}.app/Contents/Frameworks"
    NO_DEFAULT_PATH
    NO_CACHE
    REQUIRED
)

# --- [TESTS] ----------------------------------------------------------------------------

get_target_property(headers rasm-rhino HEADER_SET)
get_target_property(base rasm-rhino HEADER_DIRS)
cmake_path(NORMAL_PATH base)
set(inventory "")
foreach(header IN LISTS headers)
    cmake_path(NORMAL_PATH header)
    cmake_path(RELATIVE_PATH header BASE_DIRECTORY "${base}" OUTPUT_VARIABLE relative)
    list(APPEND inventory "${relative}")
endforeach()
if(NOT inventory)
    message(FATAL_ERROR "Failed to derive public header inventory for rasm-rhino from base ${base}")
endif()
list(SORT inventory)
list(JOIN inventory "\n" inventory)
set(expected_headers "${CMAKE_CURRENT_BINARY_DIR}/headers.txt")
file(CONFIGURE OUTPUT "${expected_headers}" CONTENT "${inventory}\n" @ONLY)

set(stage "${CMAKE_CURRENT_BINARY_DIR}/consumer/stage")
set(prefix "${CMAKE_CURRENT_BINARY_DIR}/consumer/prefix")
set(build "${CMAKE_CURRENT_BINARY_DIR}/consumer/build")
add_custom_target(rasm-rhino-consumer-package ALL)
add_dependencies(rasm-rhino-consumer-package rasm-rhino)

add_test(
    NAME rasm-rhino-consumer-empty
    COMMAND "${CMAKE_COMMAND}" -E rm -rf "${stage}" "${prefix}" "${build}"
)
add_test(
    NAME rasm-rhino-consumer-install
    COMMAND "${CMAKE_COMMAND}" --install "${rasm-rhino_BINARY_DIR}" --prefix "${stage}" --config "$<CONFIG>"
)
add_test(
    NAME rasm-rhino-consumer-relocate
    COMMAND "${CMAKE_COMMAND}" -E rename "${stage}" "${prefix}"
)
add_test(
    NAME rasm-rhino-consumer
    COMMAND
        "${CMAKE_CTEST_COMMAND}" -C "$<CONFIG>" --build-and-test "${CMAKE_CURRENT_SOURCE_DIR}/consumer" "${build}" --build-generator "${CMAKE_GENERATOR}" --build-options
        "-DCMAKE_TOOLCHAIN_FILE=${VCPKG_CHAINLOAD_TOOLCHAIN_FILE}" "-DCMAKE_BUILD_TYPE=${CMAKE_BUILD_TYPE}" "-DRASM_SANITIZERS=${RASM_SANITIZERS}" "-DCMAKE_C_COMPILER=${CMAKE_C_COMPILER}"
        "-DCMAKE_CXX_COMPILER=${CMAKE_CXX_COMPILER}" "-DCMAKE_OSX_SYSROOT=${CMAKE_OSX_SYSROOT}" "-DCMAKE_OSX_ARCHITECTURES=${CMAKE_OSX_ARCHITECTURES}"
        "-DCMAKE_OSX_DEPLOYMENT_TARGET=${CMAKE_OSX_DEPLOYMENT_TARGET}" "-DCMAKE_PREFIX_PATH=${prefix}" "-Dexpected_headers=${expected_headers}"
        "-Dexpected_exports=${rasm-rhino_BINARY_DIR}/rasm-rhino.exports" "-Drhino_frameworks=${rhino_frameworks}" --test-command "${CMAKE_CTEST_COMMAND}" -C "$<CONFIG>" --output-on-failure
        --no-tests=error
)
set_tests_properties(rasm-rhino-consumer-empty PROPERTIES FIXTURES_SETUP rasm-rhino-consumer-empty)
set_tests_properties(rasm-rhino-consumer-install PROPERTIES FIXTURES_REQUIRED rasm-rhino-consumer-empty FIXTURES_SETUP rasm-rhino-consumer-installed)
set_tests_properties(rasm-rhino-consumer-relocate PROPERTIES FIXTURES_REQUIRED rasm-rhino-consumer-installed FIXTURES_SETUP rasm-rhino-consumer-relocated)
set_tests_properties(rasm-rhino-consumer PROPERTIES FIXTURES_REQUIRED rasm-rhino-consumer-relocated)
