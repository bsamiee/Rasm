cmake_minimum_required(VERSION 4.5)

project(rasm-rhino-consumer LANGUAGES C CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(rasm-rhino CONFIG REQUIRED)
cmake_path(IS_PREFIX CMAKE_PREFIX_PATH "${rasm-rhino_DIR}" NORMALIZE relocated)
if(NOT relocated)
    message(FATAL_ERROR "Package was discovered outside the relocated prefix: ${rasm-rhino_DIR}")
endif()
find_library(rhino_oiio OpenImageIORH PATHS "${rhino_frameworks}" NO_DEFAULT_PATH REQUIRED)

# --- [OPTIONS] --------------------------------------------------------------------------

set(CMAKE_C_STANDARD 23)
set(CMAKE_C23_STANDARD_COMPILE_OPTION -std=c23)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_C_EXTENSIONS OFF)
set(CMAKE_CXX_STANDARD 26)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_COMPILE_WARNING_AS_ERROR ON)
set(CMAKE_LINK_WARNING_AS_ERROR ON)
set(CMAKE_NO_SYSTEM_FROM_IMPORTED ON)

set(warnings -Weverything -Wno-c++98-compat-pedantic -Wno-nullability-extension -Wno-pre-c23-compat)

# --- [TARGETS] --------------------------------------------------------------------------

get_target_property(headers rasm-rhino::rasm-rhino HEADER_SET)
set(include_root "${CMAKE_PREFIX_PATH}/include")
foreach(header IN LISTS headers)
    cmake_path(IS_PREFIX include_root "${header}" NORMALIZE installed)
    if(NOT installed)
        message(FATAL_ERROR "Public header is outside the relocated prefix: ${header}")
    endif()
    cmake_path(RELATIVE_PATH header BASE_DIRECTORY "${include_root}" OUTPUT_VARIABLE relative)
    list(APPEND inventory "${relative}")
endforeach()
file(STRINGS "${expected_headers}" expected)
file(GLOB_RECURSE installed RELATIVE "${include_root}" "${include_root}/rhino/*")
list(SORT inventory)
list(SORT expected)
list(SORT installed)
if(NOT inventory OR NOT inventory STREQUAL expected OR NOT installed STREQUAL expected)
    message(FATAL_ERROR "Header inventory mismatch:\nExpected: ${expected}\nImported: ${inventory}\nInstalled: ${installed}")
endif()

set(manifest "")
foreach(header IN LISTS inventory)
    file(SHA256 "${include_root}/${header}" hash)
    cmake_path(RELATIVE_PATH header BASE_DIRECTORY "rhino" OUTPUT_VARIABLE relative)
    string(APPEND manifest "${hash}  ${relative}\n")
endforeach()
string(SHA256 digest "${manifest}")
string(SUBSTRING "${digest}" 0 16 digest)
get_target_property(definitions rasm-rhino::rasm-rhino INTERFACE_COMPILE_DEFINITIONS)
if(NOT "RASM_RHINO_INTERFACE_DIGEST=0x${digest}ULL" IN_LIST definitions)
    message(FATAL_ERROR "Installed header digest 0x${digest}ULL does not match imported definitions: ${definitions}")
endif()

enable_testing()
set(includes ${inventory})
list(TRANSFORM includes REPLACE "^(.+)$" "#include \"\\1\"")
list(JOIN includes "\n" declarations)
set(api "${CMAKE_CURRENT_BINARY_DIR}/public_api.c")
file(CONFIGURE OUTPUT "${api}" CONTENT "${declarations}\n" @ONLY)

foreach(header IN LISTS inventory)
    foreach(extension IN ITEMS c cpp)
        set(source "${CMAKE_CURRENT_BINARY_DIR}/headers/${header}.${extension}")
        file(CONFIGURE OUTPUT "${source}" CONTENT "#include \"${header}\"\n" @ONLY)
        string(MAKE_C_IDENTIFIER "${header}_${extension}" target)
        add_library(${target} OBJECT EXCLUDE_FROM_ALL "${source}")
        target_link_libraries(${target} PRIVATE rasm-rhino::rasm-rhino)
        target_compile_options(${target} PRIVATE ${warnings} -Wpadded "SHELL:-Xclang -fdump-record-layouts-complete")
        add_test(
            NAME "header:${header}:${extension}"
            COMMAND "${CMAKE_COMMAND}" --build "${CMAKE_CURRENT_BINARY_DIR}" --target "${target}" --config "$<CONFIG>"
        )
        set_tests_properties("header:${header}:${extension}" PROPERTIES RESOURCE_LOCK header_build)
    endforeach()
endforeach()

cmake_path(GET rhino_frameworks PARENT_PATH rhino_contents)
foreach(extension IN ITEMS c cpp)
    set(target "bad_digest_${extension}")
    set(source "${CMAKE_CURRENT_BINARY_DIR}/bad_digest.${extension}")
    configure_file("bad_digest.c" "${source}" COPYONLY)
    add_executable(${target} "${source}")
    target_link_libraries(${target} PRIVATE rasm-rhino::rasm-rhino)
    target_compile_options(${target} PRIVATE ${warnings})
    target_link_options(${target} PRIVATE "LINKER:-needed_library,${rhino_oiio}")
    set_target_properties(${target} PROPERTIES BUILD_RPATH "${rhino_frameworks};${rhino_contents}/MacOS")
    add_test(NAME ${target} COMMAND ${target})
    set_tests_properties(${target} PROPERTIES TIMEOUT 120)
endforeach()

add_test(
    NAME exports
    COMMAND
        "${CMAKE_COMMAND}" "-Dlibrary=$<TARGET_FILE:rasm-rhino::rasm-rhino>" "-Dprefix=${CMAKE_PREFIX_PATH}" "-Dexpected_exports=${expected_exports}" "-Dcompiler=${CMAKE_C_COMPILER}"
        "-Dsdk=${CMAKE_OSX_SYSROOT}" "-Dapi=${api}" -P "${CMAKE_CURRENT_SOURCE_DIR}/exports.cmake"
)
