project(rasm-stage-limits-tests LANGUAGES C CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_program(bash bash REQUIRED)
find_program(jq jq REQUIRED)

# --- [PATHS] ----------------------------------------------------------------------------

set(libraries "${CMAKE_SOURCE_DIR}/libs/cpp")
set(materials "${libraries}/graphics/materials")
file(GLOB listers CONFIGURE_DEPENDS "${materials}/*.jq" "${materials}/listing.*")
file(
    GLOB_RECURSE records
    CONFIGURE_DEPENDS
    "${materials}/*.h"
    "${materials}/*.json"
    "${libraries}/graphics/imaging/relief/*.h"
    "${libraries}/graphics/pacing/*.h"
    "${libraries}/graphics/shading/*.h"
)
file(GLOB stages CONFIGURE_DEPENDS "${materials}/*/*.metal")
list(TRANSFORM stages REPLACE "/[^/]+$" "" OUTPUT_VARIABLE folders)
list(REMOVE_DUPLICATES folders)

# --- [SUPPORT] --------------------------------------------------------------------------

add_library(rasm-stage-limits STATIC limits.cpp stages_test.cpp)
target_sources(rasm-stage-limits PUBLIC FILE_SET HEADERS FILES limits.hpp subject.hpp)
target_link_libraries(rasm-stage-limits PUBLIC rasm-shading PRIVATE rasm-test-catch2)
target_precompile_headers(rasm-stage-limits PRIVATE <catch2/catch_test_macros.hpp>)

# --- [TESTS] ----------------------------------------------------------------------------

foreach(folder IN LISTS folders)
    cmake_path(GET folder FILENAME family)
    file(GLOB sources "${folder}/*.metal")
    set(tests rasm-${family}-limits-tests)
    set(listing "${CMAKE_CURRENT_BINARY_DIR}/${family}.json")
    set(rows "${CMAKE_CURRENT_BINARY_DIR}/${family}.inc")
    set(cases "${CMAKE_CURRENT_BINARY_DIR}/${family}_cases.cpp")
    set(header "${CMAKE_CURRENT_BINARY_DIR}/${family}_stages.hpp")
    list(JOIN sources "\"\n#include \"" includes)
    file(CONFIGURE OUTPUT "${header}" CONTENT "#include \"${includes}\"\n" @ONLY)
    add_custom_command(
        OUTPUT "${rows}" "${cases}"
        BYPRODUCTS "${listing}"
        COMMAND "${bash}" "${materials}/listing.sh" "${listing}" "${libraries}" ${sources}
        COMMAND "${jq}" -r --argjson cases false -f "${CMAKE_CURRENT_SOURCE_DIR}/controls.jq" "${listing}" > "${rows}"
        COMMAND "${jq}" -r --argjson cases true -f "${CMAKE_CURRENT_SOURCE_DIR}/controls.jq" "${listing}" > "${cases}"
        DEPENDS ${sources} controls.jq ${listers} ${records}
        CODEGEN
        VERBATIM
    )
    add_executable(${tests} "${cases}")
    target_link_libraries(${tests} PRIVATE rasm-stage-limits)
    target_metal_sources(${tests} SOURCES stages.cpp INCLUDES "${libraries}" "${CMAKE_CURRENT_SOURCE_DIR}" DEFINITIONS "STAGES=\"${header}\"" "ROWS=\"${rows}\"" DEPENDS "${header}" "${rows}")
    if(NOT CMAKE_DISABLE_PRECOMPILE_HEADERS)
        set_source_files_properties("${CMAKE_CURRENT_BINARY_DIR}/${tests}/stages.ii" PROPERTIES SKIP_PRECOMPILE_HEADERS ON)
        target_precompile_headers(${tests} REUSE_FROM rasm-stage-limits)
    endif()
    catch2_suite(${tests} TIMEOUT 300)
endforeach()
