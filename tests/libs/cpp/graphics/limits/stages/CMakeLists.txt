project(rasm-stage-limits-tests LANGUAGES C CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_program(bash bash REQUIRED)
find_program(jq jq REQUIRED)

# --- [PATHS] ----------------------------------------------------------------------------

set(libraries "${CMAKE_SOURCE_DIR}/libs/cpp")
set(materials "${libraries}/graphics/materials")
file(GLOB stages CONFIGURE_DEPENDS "${materials}/*/*.metal")
list(TRANSFORM stages REPLACE "/[^/]+$" "" OUTPUT_VARIABLE folders)
list(REMOVE_DUPLICATES folders)

if(TARGET rasm-material-shaders_listing)
    get_target_property(listing rasm-material-shaders_listing SOURCES)
else()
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
    set(listing "${CMAKE_CURRENT_BINARY_DIR}/stages.json")
    add_custom_command(
        OUTPUT "${listing}"
        COMMAND "${bash}" "${materials}/listing.sh" "${listing}" "${libraries}" ${stages}
        DEPENDS ${stages} ${listers} ${records}
        CODEGEN
        VERBATIM
    )
endif()

# --- [SUPPORT] --------------------------------------------------------------------------

add_library(rasm-stage-limits STATIC limits.cpp stages_test.cpp)
target_sources(rasm-stage-limits PUBLIC FILE_SET HEADERS FILES limits.hpp subject.hpp)
target_link_libraries(rasm-stage-limits PUBLIC rasm-shading PRIVATE rasm-test-catch2)
target_precompile_headers(rasm-stage-limits PRIVATE <catch2/catch_test_macros.hpp>)

# --- [TESTS] ----------------------------------------------------------------------------

set(controls "${jq}" -nRr -L "${CMAKE_CURRENT_SOURCE_DIR}")
foreach(folder IN LISTS folders)
    cmake_path(GET folder FILENAME family)
    file(GLOB sources "${folder}/*.metal")
    set(tests rasm-${family}-limits-tests)
    set(rows "${CMAKE_CURRENT_BINARY_DIR}/${family}.inc")
    set(cases "${CMAKE_CURRENT_BINARY_DIR}/${family}_cases.cpp")
    add_custom_command(
        OUTPUT "${rows}" "${cases}"
        COMMAND ${controls} --slurpfile listing "${listing}" "include \"controls\"; rows($listing[0])" ${sources} > "${rows}"
        COMMAND ${controls} "include \"controls\"; cases" ${sources} > "${cases}"
        DEPENDS ${sources} controls.jq "${listing}"
        CODEGEN
        VERBATIM
    )
    add_executable(${tests} "${cases}")
    target_link_libraries(${tests} PRIVATE rasm-stage-limits)
    target_metal_sources(${tests} SOURCES stages.cpp INCLUDES "${libraries}" "${CMAKE_CURRENT_SOURCE_DIR}" DEFINITIONS "ROWS=\"${rows}\"" DEPENDS "${rows}")
    if(NOT CMAKE_DISABLE_PRECOMPILE_HEADERS)
        set_source_files_properties("${CMAKE_CURRENT_BINARY_DIR}/${tests}/stages.ii" PROPERTIES SKIP_PRECOMPILE_HEADERS ON)
        target_precompile_headers(${tests} REUSE_FROM rasm-stage-limits)
    endif()
    catch2_suite(${tests} TIMEOUT 300)
endforeach()
