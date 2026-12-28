project(rasm-materials-limits-tests LANGUAGES C CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include("${CMAKE_SOURCE_DIR}/libs/cpp/graphics/materials/listing.cmake")
find_program(jq jq REQUIRED)

# --- [PATHS] ----------------------------------------------------------------------------

set(libraries "${CMAKE_SOURCE_DIR}/libs/cpp")
file(GLOB units CONFIGURE_DEPENDS "${libraries}/graphics/materials/*/*.metal")
material_stages(stages ${units})
list(TRANSFORM stages REPLACE "/[^/]+$" "" OUTPUT_VARIABLE folders)
list(REMOVE_DUPLICATES folders)

if(TARGET rasm-materials_listing)
    get_target_property(listing rasm-materials_listing SOURCES)
else()
    set(listing "${CMAKE_CURRENT_BINARY_DIR}/stages.json")
    material_listing("${listing}" "" "" ${stages})
endif()

# --- [SUPPORT] --------------------------------------------------------------------------

add_library(rasm-stage-limits STATIC limits.cpp stages_test.cpp)
target_sources(rasm-stage-limits PUBLIC FILE_SET HEADERS FILES limits.hpp subject.hpp)
target_link_libraries(rasm-stage-limits PUBLIC rasm-shading PRIVATE rasm-test-catch2)

# --- [TESTS] ----------------------------------------------------------------------------

# --- [FUNCTIONS]

add_executable(${PROJECT_NAME} functions_test.cpp)
target_sources(${PROJECT_NAME} PRIVATE FILE_SET HEADERS FILES functions.hpp)
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-shading)
target_metal_sources(${PROJECT_NAME} SOURCES functions.cpp INCLUDES "${libraries}" "${CMAKE_CURRENT_SOURCE_DIR}")
discover_cases(${PROJECT_NAME})

# --- [STAGES]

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
        if(DEFINED header_owner)
            target_precompile_headers(${tests} REUSE_FROM ${header_owner})
        else()
            target_precompile_headers(${tests} PRIVATE <catch2/catch_test_macros.hpp>)
            set(header_owner ${tests})
        endif()
    endif()
    discover_cases(${tests} TIMEOUT 300)
endforeach()
