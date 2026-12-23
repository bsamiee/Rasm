if(NOT TARGET rasm-rhino-objects)
    return()
endif()

project(rasm-rhino-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

# --- [DOCUMENTS]

set(document_headers geometry_kernel.hpp headless_document.hpp library_session.hpp top_view.hpp)
set_source_files_properties(${document_headers} evaluated_list.hpp PROPERTIES LANGUAGE OBJCXX)

add_library(rasm-rhino-document-fixture STATIC geometry_kernel.mm)
target_sources(rasm-rhino-document-fixture PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES ${document_headers})
target_link_libraries(rasm-rhino-document-fixture PUBLIC rasm-rhino-abi rhino_sdk_cpp::RhCore Boost::scope)
target_frameworks(rasm-rhino-document-fixture PUBLIC CoreFoundation)

# --- [SCENES]

add_library(rasm-rhino-scene-fixture INTERFACE)
target_sources(rasm-rhino-scene-fixture INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES evaluated_list.hpp)
target_link_libraries(rasm-rhino-scene-fixture INTERFACE rasm-rhino-abi rhino_sdk_cpp::RhCore magic_enum::magic_enum unordered_dense::unordered_dense)
target_frameworks(rasm-rhino-scene-fixture INTERFACE Foundation)

# --- [RUNNERS]

if(TARGET rasm-test-catch2)
    add_library(rasm-rhino-suite OBJECT geometry_kernel_run.mm)
    target_link_libraries(rasm-rhino-suite PRIVATE Catch2::Catch2 PUBLIC rasm-rhino-document-fixture)
endif()

if(TARGET rasm-bench AND TARGET rhino_sdk_cpp::OpenImageIO)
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
endif()

# --- [OPERATIONS] -----------------------------------------------------------------------

function(add_rhino_suite)
    add_executable(${PROJECT_NAME} ${ARGN})
    target_link_libraries(${PROJECT_NAME} PRIVATE rasm-rhino-suite rhino_sdk_cpp::OpenImageIO)
    set_target_properties(${PROJECT_NAME} PROPERTIES LINKER_LANGUAGE OBJCXX)
    reuse_rhino_headers(${PROJECT_NAME})
    catch2_suite(${PROJECT_NAME} TIMEOUT 30 SPEC "[isolated]")
    add_test(NAME ${PROJECT_NAME} COMMAND ${PROJECT_NAME} "~[isolated]" --warn=NoAssertions --durations=yes)
    set_tests_properties(
        ${PROJECT_NAME}
        PROPERTIES ENVIRONMENT BAZEL_TEST=1 TIMEOUT 60 WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
    )
endfunction()

function(add_rhino_benchmark)
    add_executable(${PROJECT_NAME} ${ARGN})
    target_link_libraries(${PROJECT_NAME} PRIVATE rasm-rhino-bench rasm-bench)
    reuse_rhino_headers(${PROJECT_NAME})
endfunction()
