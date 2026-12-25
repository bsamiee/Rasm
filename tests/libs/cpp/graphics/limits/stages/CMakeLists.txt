project(rasm-stage-limits-tests LANGUAGES C CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_program(bash bash REQUIRED)
find_program(jq jq REQUIRED)

# --- [PATHS] ----------------------------------------------------------------------------

set(libraries "${CMAKE_SOURCE_DIR}/libs/cpp")
set(materials "${libraries}/graphics/materials")
file(GLOB listers CONFIGURE_DEPENDS "${materials}/*.jq" "${materials}/listing.*")
file(GLOB_RECURSE records CONFIGURE_DEPENDS "${materials}/*.h" "${libraries}/graphics/shading/*.h")
file(GLOB stages CONFIGURE_DEPENDS "${materials}/*/stages.metal")

# --- [SUPPORT] --------------------------------------------------------------------------

add_library(rasm-stage-limits STATIC limits.cpp)
target_sources(rasm-stage-limits PUBLIC FILE_SET HEADERS FILES limits.hpp subject.hpp)

# --- [TESTS] ----------------------------------------------------------------------------

foreach(source IN LISTS stages)
    cmake_path(GET source PARENT_PATH folder)
    cmake_path(GET folder FILENAME family)
    set(tests rasm-${family}-limits-tests)
    set(listing "${CMAKE_CURRENT_BINARY_DIR}/${family}.json")
    set(rows "${CMAKE_CURRENT_BINARY_DIR}/${family}.inc")
    set(cases "${CMAKE_CURRENT_BINARY_DIR}/${family}_cases.inc")
    add_custom_command(
        OUTPUT "${rows}" "${cases}"
        BYPRODUCTS "${listing}"
        COMMAND "${CMAKE_COMMAND}" -E env "CC=${CMAKE_C_COMPILER}" "${bash}" "${materials}/listing.sh" "${listing}" "${libraries}" "${source}"
        COMMAND "${jq}" -r --argjson cases false -f "${CMAKE_CURRENT_SOURCE_DIR}/controls.jq" "${listing}" > "${rows}"
        COMMAND "${jq}" -r --argjson cases true -f "${CMAKE_CURRENT_SOURCE_DIR}/controls.jq" "${listing}" > "${cases}"
        DEPENDS "${source}" controls.jq ${listers} ${records}
        VERBATIM
    )
    add_executable(${tests} stages_test.cpp "${cases}")
    target_compile_definitions(${tests} PRIVATE "CASES=\"${cases}\"")
    target_link_libraries(${tests} PRIVATE rasm-stage-limits rasm-shading)
    target_metal_sources(
        ${tests}
        SOURCES stages.cpp
        INCLUDES "${libraries}" "${CMAKE_CURRENT_SOURCE_DIR}"
        DEFINITIONS "STAGES=\"${source}\"" "ROWS=\"${rows}\""
        DEPENDS "${rows}"
    )
    catch2_suite(${tests} TIMEOUT 120)
endforeach()
