if(NOT CMAKE_SYSTEM_NAME STREQUAL "Darwin" OR NOT VCPKG_TARGET_TRIPLET MATCHES "^xcode" OR NOT boost-scope IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()

project(rasm-background LANGUAGES C OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(boost_scope CONFIG REQUIRED)
find_library(appkit_framework AppKit NO_CACHE REQUIRED)
find_library(application_services_framework ApplicationServices NO_CACHE REQUIRED)
find_library(core_foundation_framework CoreFoundation NO_CACHE REQUIRED)
find_library(foundation_framework Foundation NO_CACHE REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-background SHARED background.mm)
target_sources(rasm-background PUBLIC FILE_SET HEADERS FILES background.h PRIVATE FILE_SET private_headers TYPE HEADERS FILES background_spi.h)
set_source_files_properties(background_spi.h PROPERTIES LANGUAGE OBJCXX)
target_link_libraries(
    rasm-background
    PRIVATE Boost::scope "${appkit_framework}" "${application_services_framework}" "${core_foundation_framework}" "${foundation_framework}"
)

if(address IN_LIST TOOLCHAIN_SANITIZERS)
    execute_process(
        COMMAND "${CMAKE_OBJCXX_COMPILER}" -print-file-name=libclang_rt.asan_osx_dynamic.dylib
        OUTPUT_VARIABLE asan_runtime
        OUTPUT_STRIP_TRAILING_WHITESPACE
        COMMAND_ERROR_IS_FATAL ANY
    )
    if(NOT IS_ABSOLUTE "${asan_runtime}" OR NOT IS_READABLE "${asan_runtime}" OR IS_DIRECTORY "${asan_runtime}")
        message(FATAL_ERROR "${CMAKE_OBJCXX_COMPILER} could not locate its macOS AddressSanitizer runtime: ${asan_runtime}")
    endif()
    get_property(library_directory TARGET rasm-background PROPERTY LIBRARY_OUTPUT_DIRECTORY)
    if(NOT library_directory)
        set(library_directory "${CMAKE_CURRENT_BINARY_DIR}")
    endif()
    cmake_path(ABSOLUTE_PATH library_directory BASE_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}" NORMALIZE)
    set(runtime_input "${CMAKE_CURRENT_BINARY_DIR}/asan-runtime")
    set(runtime_metadata "${library_directory}/${CMAKE_SHARED_LIBRARY_PREFIX}${PROJECT_NAME}${CMAKE_SHARED_LIBRARY_SUFFIX}.asan-runtime")
    file(CONFIGURE OUTPUT "${runtime_input}" CONTENT "@asan_runtime@\n" @ONLY)
    add_custom_command(
        OUTPUT "${runtime_metadata}"
        COMMAND "${CMAKE_COMMAND}" -E copy "${runtime_input}" "${runtime_metadata}"
        DEPENDS "${runtime_input}"
        VERBATIM
    )
    target_sources(rasm-background PRIVATE FILE_SET generated_artifacts TYPE SOURCES BASE_DIRS "${library_directory}" FILES "${runtime_metadata}")
endif()

if(TARGET rasm-test-catch2)
    add_executable(rasm-background-tests background_test.mm)
    set_target_properties(rasm-background-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
    target_link_libraries(rasm-background-tests PRIVATE rasm-background "${appkit_framework}" "${core_foundation_framework}" "${foundation_framework}")
    catch2_suite(rasm-background-tests TIMEOUT 30)
endif()
