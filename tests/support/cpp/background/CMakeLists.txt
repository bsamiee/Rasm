project(rasm-background LANGUAGES C OBJC OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

# --- [LIBRARY]

set(modal_window_ordering "${CMAKE_SOURCE_DIR}/plugins/shared/rhino/skills/testing/templates/modal_window_ordering.h")
cmake_path(GET modal_window_ordering PARENT_PATH templates)
add_library(rasm-background SHARED "${CMAKE_SOURCE_DIR}/plugins/shared/rhino/skills/testing/templates/background.m")
target_compile_definitions(rasm-background PRIVATE BACKGROUND_EMBEDDED)
target_compile_options(rasm-background PRIVATE "$<$<COMPILE_LANGUAGE:OBJC>:-fobjc-arc-exceptions>")
target_sources(rasm-background PUBLIC FILE_SET HEADERS FILES background.h PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS "${templates}" FILES "${modal_window_ordering}")
set_source_files_properties("${modal_window_ordering}" PROPERTIES LANGUAGE OBJC)
target_frameworks(rasm-background PRIVATE AppKit ApplicationServices CoreFoundation Foundation)

# --- [SANITIZER_METADATA]

if(address IN_LIST TOOLCHAIN_SANITIZERS)
    execute_process(COMMAND "${CMAKE_OBJCXX_COMPILER}" -print-file-name=libclang_rt.asan_osx_dynamic.dylib OUTPUT_VARIABLE asan_runtime OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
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

# --- [TESTS] ----------------------------------------------------------------------------

add_executable(rasm-background-tests background_test.mm)
set_target_properties(rasm-background-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
target_include_directories(rasm-background-tests PRIVATE "${templates}")
target_link_libraries(rasm-background-tests PRIVATE rasm-background)
target_frameworks(rasm-background-tests PRIVATE AppKit CoreFoundation Foundation)
catch2_suite(rasm-background-tests TIMEOUT 30)
