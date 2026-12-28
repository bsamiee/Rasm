project(rasm-rhino-bench LANGUAGES CXX OBJCXX)

# --- [OPERATIONS] -----------------------------------------------------------------------

function(reuse_rhino_headers target)
    get_target_property(disabled rasm-rhino-objects DISABLE_PRECOMPILE_HEADERS)
    if(NOT disabled)
        target_precompile_headers(${target} REUSE_FROM rasm-rhino-objects)
    endif()
endfunction()

function(add_rhino_suite target)
    add_folder_executable(${target} SOURCES "*_test.mm" "*_fuzzer.mm" ${ARGN})
    target_link_libraries(${target} PRIVATE rasm-rhino-suite rhino_sdk_cpp::OpenImageIO)
    reuse_rhino_headers(${target})
    discover_cases(${target} SPEC "[isolated]")
    add_test(NAME ${target} COMMAND ${target} "~[isolated]" --warn=NoAssertions --durations=yes)
    set_tests_properties(${target} PROPERTIES TIMEOUT 60 WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}")
endfunction()

function(add_rhino_benchmark target)
    add_folder_executable(${target} SOURCES "*.mm" ${ARGN})
    target_link_libraries(${target} PRIVATE rasm-rhino-bench)
    reuse_rhino_headers(${target})
endfunction()

# --- [TARGETS] --------------------------------------------------------------------------

# --- [DOCUMENTS]

set(document_headers geometry_kernel.hpp headless_document.hpp library_session.hpp top_view.hpp)
set_source_files_properties(${document_headers} evaluated_list.hpp PROPERTIES LANGUAGE OBJCXX)

add_library(rasm-rhino-document-fixture STATIC geometry_kernel.mm headless_document.mm)
target_sources(rasm-rhino-document-fixture PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES ${document_headers})
target_link_libraries(rasm-rhino-document-fixture PUBLIC "$<COMPILE_ONLY:rasm-rhino-objects>" rhino_sdk_cpp::RhCore Boost::scope PRIVATE rasm-background)
target_frameworks(rasm-rhino-document-fixture PUBLIC CoreFoundation)
target_frameworks(rasm-rhino-document-fixture PRIVATE Foundation)
reuse_rhino_headers(rasm-rhino-document-fixture)

# --- [SCENES]

add_library(rasm-rhino-scene-fixture INTERFACE)
target_sources(rasm-rhino-scene-fixture INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES evaluated_list.hpp)
target_link_libraries(rasm-rhino-scene-fixture INTERFACE "$<COMPILE_ONLY:rasm-rhino-objects>" rhino_sdk_cpp::RhCore magic_enum::magic_enum unordered_dense::unordered_dense)
target_frameworks(rasm-rhino-scene-fixture INTERFACE Foundation)

# --- [RUNNERS]

add_library(rasm-rhino-suite OBJECT geometry_kernel_run.mm)
target_link_libraries(rasm-rhino-suite PRIVATE Catch2::Catch2 PUBLIC rasm-rhino-document-fixture)
reuse_rhino_headers(rasm-rhino-suite)

add_library(rasm-rhino-bench INTERFACE)
target_sources(rasm-rhino-bench INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES runtime.hpp)
set_source_files_properties(runtime.hpp PROPERTIES LANGUAGE OBJCXX)
target_link_libraries(
    rasm-rhino-bench
    INTERFACE
        rasm-bench
        rasm-rhino-document-fixture
        "$<COMPILE_ONLY:rasm-rhino>"
        rasm-rhino-objects
        $<TARGET_OBJECTS:rasm-rhino-objects>
        rhino_sdk_cpp::OpenImageIO
        magic_enum::magic_enum
        unordered_dense::unordered_dense
)
