project(rasm-rhino-bench LANGUAGES CXX OBJCXX)

# --- [OPERATIONS] -----------------------------------------------------------------------

function(reuse_rhino_headers target)
    get_target_property(disabled rasm-rhino-objects DISABLE_PRECOMPILE_HEADERS)
    if(NOT disabled)
        get_target_property(portable ${target} SOURCES)
        list(FILTER portable INCLUDE REGEX "[.]cpp$")
        set_property(SOURCE ${portable} PROPERTY SKIP_PRECOMPILE_HEADERS ON)
        target_precompile_headers(${target} REUSE_FROM rasm-rhino-objects)
    endif()
endfunction()

function(add_rhino_suite target)
    add_folder_executable(${target} ${ARGN})
    target_link_libraries(${target} PRIVATE rasm-rhino-suite rhino_sdk_cpp::OpenImageIO)
    reuse_rhino_headers(${target})
    discover_cases(
        ${target}
        SPEC "[isolated]"
        TIMEOUT
        0
        TIMEOUT_AFTER_MATCH
        [=[60\\\\$<SEMICOLON>Rhino is free]=]
        RESOURCE_LOCK
        rhino
    )

    file(GLOB_RECURSE files RELATIVE "${CMAKE_CURRENT_SOURCE_DIR}" CONFIGURE_DEPENDS "*_test.cpp" "*_test.mm")
    list(TRANSFORM files REPLACE "/.*$" "" OUTPUT_VARIABLE subjects)
    list(TRANSFORM subjects REPLACE "^.*[.].*$" ".")
    list(REMOVE_DUPLICATES subjects)
    foreach(subject IN LISTS subjects)
        set(name "${target}")
        set(cases ${files})
        if(subject STREQUAL ".")
            list(FILTER cases EXCLUDE REGEX "/")
        else()
            string(APPEND name "::${subject}")
            list(FILTER cases INCLUDE REGEX "^${subject}/")
        endif()
        list(TRANSFORM cases REPLACE "^(.*/)?([^/]+)[.][^.]+$" "[#\\2]~[isolated]")
        list(JOIN cases "," spec)
        add_test(
            NAME "${name}"
            COMMAND ${target} "${spec}" --filenames-as-tags --warn=NoAssertions --durations=yes
        )
        set_tests_properties(
            "${name}"
            PROPERTIES TIMEOUT 0 TIMEOUT_AFTER_MATCH "60;Rhino is free" RESOURCE_LOCK rhino WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
        )
    endforeach()
endfunction()

function(add_rhino_benchmark target)
    add_folder_executable(${target} ${ARGN})
    target_link_libraries(${target} PRIVATE rasm-rhino-bench)
    reuse_rhino_headers(${target})
endfunction()

# --- [TARGETS] --------------------------------------------------------------------------

# --- [RUNTIME]

set(rhino_sdk_cpp_Runtime_ROOT "" CACHE PATH "Rhino application bundle suites and benchmarks load at run time")
block(SCOPE_FOR VARIABLES)
    set(apps "${rhino_sdk_cpp_Runtime_ROOT}")
    if(NOT apps)
        find_package(rhino_sdk_cpp REQUIRED)
        string(REGEX MATCH "^[0-9]+" major "${rhino_sdk_cpp_VERSION}")
        set(apps "$ENV{HOME}/Applications/Rhino ${major}.app" "/Applications/Rhino ${major}.app")
    endif()
    add_library(rhino_sdk_cpp::Runtime INTERFACE IMPORTED GLOBAL)
    foreach(app IN LISTS apps)
        target_link_options(rhino_sdk_cpp::Runtime INTERFACE "LINKER:-rpath,${app}/Contents/Frameworks" "LINKER:-rpath,${app}/Contents/MacOS")
    endforeach()
    set(image_io "${CMAKE_CURRENT_BINARY_DIR}/libOpenImageIORH.tbd")
    file(
        CONFIGURE
        OUTPUT "${image_io}"
        CONTENT
            [=[
--- !tapi-tbd
tbd-version: 4
targets: [ arm64-macos ]
install-name: '@rpath/libOpenImageIORH.dylib'
...
]=]
        @ONLY
    )
    add_library(rhino_sdk_cpp::OpenImageIO INTERFACE IMPORTED GLOBAL)
    target_link_libraries(rhino_sdk_cpp::OpenImageIO INTERFACE rhino_sdk_cpp::Runtime)
    target_link_options(rhino_sdk_cpp::OpenImageIO INTERFACE "LINKER:-needed_library,${image_io}")
endblock()

# --- [DOCUMENTS]

set(document_headers geometry_kernel.hxx headless_document.hxx library_session.hxx top_view.hxx)
set_source_files_properties(${document_headers} evaluated_list.hxx PROPERTIES LANGUAGE OBJCXX)

add_library(rasm-rhino-document-fixture STATIC geometry_kernel.mm headless_document.mm)
target_sources(rasm-rhino-document-fixture PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES ${document_headers})
target_link_libraries(rasm-rhino-document-fixture PUBLIC "$<COMPILE_ONLY:rasm-rhino-objects>" rhino_sdk_cpp::RhCore Boost::scope PRIVATE rasm-background)
target_frameworks(rasm-rhino-document-fixture PUBLIC CoreFoundation)
target_frameworks(rasm-rhino-document-fixture PRIVATE Foundation)
reuse_rhino_headers(rasm-rhino-document-fixture)

# --- [SCENES]

add_library(rasm-rhino-scene-fixture INTERFACE)
target_sources(rasm-rhino-scene-fixture INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES evaluated_list.hxx)
target_link_libraries(rasm-rhino-scene-fixture INTERFACE "$<COMPILE_ONLY:rasm-rhino-objects>" rhino_sdk_cpp::RhCore magic_enum::magic_enum unordered_dense::unordered_dense)
target_frameworks(rasm-rhino-scene-fixture INTERFACE Foundation)

# --- [RUNNERS]

add_library(rasm-rhino-suite OBJECT geometry_kernel_run.mm)
target_link_libraries(rasm-rhino-suite PRIVATE Catch2::Catch2 PUBLIC rasm-rhino-document-fixture)
reuse_rhino_headers(rasm-rhino-suite)

add_library(rasm-rhino-bench INTERFACE)
target_sources(rasm-rhino-bench INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES runtime.hxx)
set_source_files_properties(runtime.hxx PROPERTIES LANGUAGE OBJCXX)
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
