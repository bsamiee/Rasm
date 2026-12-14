cmake_minimum_required(VERSION 4.5)

project(rasm-denoising-consumer LANGUAGES C CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(rasm-denoising CONFIG REQUIRED)
cmake_path(IS_PREFIX CMAKE_PREFIX_PATH "${rasm-denoising_DIR}" NORMALIZE relocated)
if(NOT relocated)
    message(FATAL_ERROR "Package was discovered outside the relocated prefix: ${rasm-denoising_DIR}")
endif()
foreach(target IN ITEMS OpenImageDenoise::OpenImageDenoise OpenImageDenoise::OpenImageDenoise_core OpenImageDenoise::OpenImageDenoise_device_metal)
    get_target_property(configurations ${target} IMPORTED_CONFIGURATIONS)
    if(NOT configurations)
        message(FATAL_ERROR "OIDN runtime target ${target} has no installed configurations")
    endif()
    foreach(configuration IN LISTS configurations)
        get_target_property(location ${target} IMPORTED_LOCATION_${configuration})
        cmake_path(IS_PREFIX CMAKE_PREFIX_PATH "${location}" NORMALIZE installed)
        if(NOT installed)
            message(FATAL_ERROR "OIDN runtime target ${target} (${configuration}) did not resolve inside the relocated prefix: ${location}")
        endif()
    endforeach()
endforeach()
find_library(metal_framework Metal REQUIRED)
find_library(foundation_framework Foundation REQUIRED)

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

set(warnings -Weverything -Wno-c++98-compat-pedantic -Wno-nullability-extension -Wno-pre-c23-compat)

# --- [TARGETS] --------------------------------------------------------------------------

get_target_property(headers rasm-denoising::rasm-denoising HEADER_SET)
get_target_property(clang_module rasm-denoising::rasm-denoising HEADER_SET_clang_module)
if(NOT clang_module)
    message(FATAL_ERROR "Imported denoising has no Clang module file set")
endif()
set(include_root "${CMAKE_PREFIX_PATH}/include")
foreach(set IN ITEMS headers clang_module)
    foreach(artifact IN LISTS ${set})
        cmake_path(IS_PREFIX include_root "${artifact}" NORMALIZE installed)
        if(NOT installed)
            message(FATAL_ERROR "Public include is outside the relocated prefix: ${artifact}")
        endif()
        cmake_path(RELATIVE_PATH artifact BASE_DIRECTORY "${include_root}" OUTPUT_VARIABLE relative)
        list(APPEND ${set}_inventory "${relative}")
    endforeach()
endforeach()
set(public_includes ${headers_inventory} ${clang_module_inventory})
file(STRINGS "${expected_headers}" expected)
file(GLOB_RECURSE installed RELATIVE "${include_root}" "${include_root}/graphics/denoising/*")
list(SORT headers_inventory)
list(SORT expected)
list(SORT public_includes)
list(SORT installed)
if(NOT headers_inventory OR NOT headers_inventory STREQUAL expected)
    message(FATAL_ERROR "Header inventory mismatch:\nExpected: ${expected}\nImported: ${headers_inventory}")
endif()
if(NOT installed STREQUAL public_includes)
    message(FATAL_ERROR "Include inventory mismatch:\nImported: ${public_includes}\nInstalled: ${installed}")
endif()

set(manifest "")
foreach(header IN LISTS headers_inventory)
    file(SHA256 "${include_root}/${header}" hash)
    string(APPEND manifest "${hash}  ${header}\n")
endforeach()
string(SHA256 digest "${manifest}")
string(SUBSTRING "${digest}" 0 16 digest)
get_target_property(definitions rasm-denoising::rasm-denoising INTERFACE_COMPILE_DEFINITIONS)
if(NOT "RASM_DENOISING_INTERFACE_DIGEST=0x${digest}ULL" IN_LIST definitions)
    message(FATAL_ERROR "Installed header digest 0x${digest}ULL does not match imported definitions: ${definitions}")
endif()

enable_testing()
set(includes ${headers_inventory})
list(TRANSFORM includes REPLACE "^(.+)$" "#include \"\\1\"")
list(JOIN includes "\n" declarations)
set(api "${CMAKE_CURRENT_BINARY_DIR}/public_api.c")
file(CONFIGURE OUTPUT "${api}" CONTENT "${declarations}\n" @ONLY)

foreach(header IN LISTS headers_inventory)
    foreach(extension IN ITEMS c cpp)
        set(source "${CMAKE_CURRENT_BINARY_DIR}/headers/${header}.${extension}")
        file(CONFIGURE OUTPUT "${source}" CONTENT "#include \"${header}\"\n" @ONLY)
        string(MAKE_C_IDENTIFIER "${header}_${extension}" target)
        add_library(${target} OBJECT EXCLUDE_FROM_ALL "${source}")
        set_property(TARGET ${target} PROPERTY NO_SYSTEM_FROM_IMPORTED ON)
        target_link_libraries(${target} PRIVATE rasm-denoising::rasm-denoising)
        target_compile_options(${target} PRIVATE ${warnings} -Wpadded "SHELL:-Xclang -fdump-record-layouts-complete")
        add_test(
            NAME "header:${header}:${extension}"
            COMMAND "${CMAKE_COMMAND}" --build "${CMAKE_CURRENT_BINARY_DIR}" --target "${target}" --config "$<CONFIG>"
        )
        set_tests_properties("header:${header}:${extension}" PROPERTIES RESOURCE_LOCK header_build)
    endforeach()
endforeach()

add_executable(denoiser denoiser.mm)
target_link_libraries(denoiser PRIVATE rasm-denoising::rasm-denoising OpenImageDenoise::OpenImageDenoise "${metal_framework}" "${foundation_framework}")
target_compile_options(denoiser PRIVATE ${warnings} -fobjc-arc)

add_test(
    NAME bad_digest
    COMMAND "${CMAKE_COMMAND}" "-Dconsumer=$<TARGET_FILE:denoiser>" "-Dprefix=${CMAKE_PREFIX_PATH}" -P "${CMAKE_CURRENT_SOURCE_DIR}/runtime.cmake"
)
foreach(case IN ITEMS null_output null_error)
    add_test(NAME ${case} COMMAND denoiser ${case})
endforeach()
foreach(case IN ITEMS bad_digest null_output null_error)
    set_tests_properties(${case} PROPERTIES TIMEOUT 120 ENVIRONMENT_MODIFICATION "DYLD_LIBRARY_PATH=unset:;DYLD_FALLBACK_LIBRARY_PATH=unset:;DYLD_INSERT_LIBRARIES=unset:")
endforeach()

add_test(
    NAME exports
    COMMAND
        "${CMAKE_COMMAND}" "-Dlibrary=$<TARGET_FILE:rasm-denoising::rasm-denoising>" "-Dprefix=${CMAKE_PREFIX_PATH}" "-Dexpected_exports=${expected_exports}" "-Dcompiler=${CMAKE_C_COMPILER}"
        "-Dsdk=${CMAKE_OSX_SYSROOT}" "-Dapi=${api}" -P "${CMAKE_CURRENT_SOURCE_DIR}/exports.cmake"
)
