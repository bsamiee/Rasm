project(rasm-background LANGUAGES C CXX OBJC OBJCXX)

# --- [PATHS] ----------------------------------------------------------------------------

set(modal_window_ordering "${CMAKE_SOURCE_DIR}/plugins/shared/rhino/skills/rhino-testing/templates/modal_window_ordering.h")
cmake_path(GET modal_window_ordering PARENT_PATH templates)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-background SHARED exclusion.cpp "${CMAKE_SOURCE_DIR}/plugins/shared/rhino/skills/rhino-testing/templates/background.m")
target_link_libraries(rasm-background PRIVATE rasm-outcomes)
target_compile_definitions(rasm-background PRIVATE BACKGROUND_EMBEDDED)
target_compile_options(rasm-background PRIVATE "$<$<COMPILE_LANGUAGE:OBJC>:-fobjc-arc-exceptions>")
target_sources(rasm-background PUBLIC FILE_SET HEADERS FILES background.h PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS "${templates}" FILES "${modal_window_ordering}")
set_source_files_properties("${modal_window_ordering}" PROPERTIES LANGUAGE OBJC)
target_frameworks(rasm-background PRIVATE AppKit ApplicationServices CoreFoundation Foundation)

if(address IN_LIST TOOLCHAIN_SANITIZERS)
    execute_process(COMMAND "${CMAKE_OBJC_COMPILER}" -print-file-name=libclang_rt.asan_osx_dynamic.dylib OUTPUT_VARIABLE runtime OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
    add_custom_command(
        TARGET rasm-background
        POST_BUILD
        COMMAND "${CMAKE_COMMAND}" -E echo "${runtime}" > "$<TARGET_FILE:rasm-background>.asan-runtime"
        VERBATIM
    )
endif()

# --- [TESTS] ----------------------------------------------------------------------------

add_test_executable(rasm-background-tests background_test.mm)
set_target_properties(rasm-background-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
target_include_directories(rasm-background-tests PRIVATE "${templates}")
target_link_libraries(rasm-background-tests PRIVATE rasm-background)
target_frameworks(rasm-background-tests PRIVATE AppKit CoreFoundation Foundation)
discover_cases(rasm-background-tests)
