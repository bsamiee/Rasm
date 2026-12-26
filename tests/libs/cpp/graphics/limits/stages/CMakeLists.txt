project(rasm-stage-limits-tests LANGUAGES C CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_program(bash bash REQUIRED)
find_program(jq jq REQUIRED)

# --- [PATHS] ----------------------------------------------------------------------------

set(libraries "${CMAKE_SOURCE_DIR}/libs/cpp")
set(materials "${libraries}/graphics/materials")
file(GLOB listers CONFIGURE_DEPENDS "${materials}/*.jq" "${materials}/listing.*")
file(GLOB_RECURSE records CONFIGURE_DEPENDS "${materials}/*.h" "${libraries}/graphics/shading/*.h")
file(GLOB stages CONFIGURE_DEPENDS "${materials}/*/*.metal")

# --- [SUPPORT] --------------------------------------------------------------------------

add_library(rasm-stage-limits STATIC limits.cpp laws.cpp)
target_sources(rasm-stage-limits PUBLIC FILE_SET HEADERS FILES limits.hpp subject.hpp)
target_link_libraries(rasm-stage-limits PRIVATE rasm-test-catch2)

# --- [TESTS] ----------------------------------------------------------------------------

set(stage_pch_owner "")
set(families "")

foreach(source IN LISTS stages)
    cmake_path(GET source PARENT_PATH folder)
    cmake_path(GET folder FILENAME family)
    list(APPEND families "${family}")
    list(APPEND family_sources_${family} "${source}")
endforeach()
list(REMOVE_DUPLICATES families)

foreach(family IN LISTS families)
    set(sources "${family_sources_${family}}")
    list(SORT sources)
    set(tests rasm-${family}-limits-tests)
    set(listing "${CMAKE_CURRENT_BINARY_DIR}/${family}.json")
    set(rows "${CMAKE_CURRENT_BINARY_DIR}/${family}.inc")
    set(cases "${CMAKE_CURRENT_BINARY_DIR}/${family}_cases.cpp")
    set(combined "${CMAKE_CURRENT_BINARY_DIR}/${family}_stages.h")
    set(includes "")
    foreach(source IN LISTS sources)
        string(APPEND includes "#include \"${source}\"\n")
    endforeach()
    file(CONFIGURE OUTPUT "${combined}" CONTENT "${includes}")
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
    target_link_libraries(${tests} PRIVATE rasm-stage-limits rasm-shading)
    target_metal_sources(${tests} SOURCES stages.cpp INCLUDES "${libraries}" "${CMAKE_CURRENT_SOURCE_DIR}" DEFINITIONS "STAGES=\"${combined}\"" "ROWS=\"${rows}\"" DEPENDS "${rows}")
    catch2_suite(${tests} TIMEOUT 300)
    if(NOT CMAKE_DISABLE_PRECOMPILE_HEADERS)
        set_source_files_properties("${CMAKE_CURRENT_BINARY_DIR}/${tests}/stages.ii" PROPERTIES SKIP_PRECOMPILE_HEADERS ON)
        if(NOT stage_pch_owner)
            target_precompile_headers(${tests} PRIVATE <catch2/catch_test_macros.hpp>)
            set(stage_pch_owner ${tests})
        else()
            target_precompile_headers(${tests} REUSE_FROM ${stage_pch_owner})
        endif()
    endif()
endforeach()
