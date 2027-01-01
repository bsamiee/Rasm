project(rasm-rhino-bench)

# --- [TARGETS] --------------------------------------------------------------------------

# --- [RUNTIME]

set(rhino_sdk_cpp_Runtime_ROOT "" CACHE PATH "Rhino application bundle suites and benchmarks load at run time")
block(SCOPE_FOR VARIABLES)
    set(apps "${rhino_sdk_cpp_Runtime_ROOT}")
    if(NOT apps)
        get_property(version TARGET rhino_sdk_cpp::RhCore PROPERTY SDK_VERSION)
        string(REGEX MATCH "^[0-9]+" major "${version}")
        set(home "$ENV{HOME}")
        if(DEFINED ENV{HOST_USER_HOME})
            set(home "$ENV{HOST_USER_HOME}")
        endif()
        set(apps "${home}/Applications/Rhino ${major}.app" "/Applications/Rhino ${major}.app")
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
    target_link_options(rhino_sdk_cpp::Runtime INTERFACE "LINKER:-needed_library,${image_io}")
    set_property(TARGET rhino_sdk_cpp::Runtime PROPERTY INTERFACE_LINK_DEPENDS "${image_io}")
endblock()

# --- [DOCUMENTS]

set(fixture_libraries "$<COMPILE_ONLY:rasm-rhino-objects>" rasm-outcomes rhino_sdk_cpp::RhCore Boost::scope)
set(document_headers geometry_kernel.hxx headless_document.hxx library_session.hxx top_view.hxx)
set_source_files_properties(${document_headers} PROPERTIES LANGUAGE OBJCXX)

add_library(rasm-rhino-document-fixture STATIC geometry_kernel.mm headless_document.mm)
target_sources(rasm-rhino-document-fixture PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES ${document_headers})
target_link_libraries(rasm-rhino-document-fixture PUBLIC ${fixture_libraries} PRIVATE rasm-background)
target_frameworks(rasm-rhino-document-fixture PUBLIC CoreFoundation)
target_frameworks(rasm-rhino-document-fixture PRIVATE AppKit Foundation)
reuse_objcxx_headers(rasm-rhino-document-fixture rasm-rhino-objects)

# --- [SCENES]

add_library(rasm-rhino-scene-fixture INTERFACE)
target_sources(rasm-rhino-scene-fixture INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES evaluated_list.hxx)
set_source_files_properties(evaluated_list.hxx PROPERTIES LANGUAGE OBJCXX)
target_link_libraries(rasm-rhino-scene-fixture INTERFACE ${fixture_libraries})
target_frameworks(rasm-rhino-scene-fixture INTERFACE Foundation)

# --- [RUNNERS]

add_library(rasm-rhino-suite OBJECT geometry_kernel_run.mm)
target_link_libraries(rasm-rhino-suite PRIVATE Catch2::Catch2 PUBLIC rasm-rhino-document-fixture)
reuse_objcxx_headers(rasm-rhino-suite rasm-rhino-objects)

add_library(rasm-rhino-bench INTERFACE)
target_sources(rasm-rhino-bench INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES runtime.hxx)
set_source_files_properties(runtime.hxx PROPERTIES LANGUAGE OBJCXX)
target_link_libraries(
    rasm-rhino-bench
    INTERFACE rasm-bench rasm-rhino-document-fixture rasm-rhino-objects $<TARGET_OBJECTS:rasm-rhino-objects> rhino_sdk_cpp::Runtime magic_enum::magic_enum
)

# --- [OPERATIONS] -----------------------------------------------------------------------

function(add_rhino_suite target)
    add_folder_executable(${target} ${ARGN})
    target_link_libraries(${target} PRIVATE rasm-rhino-suite rhino_sdk_cpp::Runtime)
    reuse_objcxx_headers(${target} rasm-rhino-objects)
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

    get_property(files TARGET ${target} PROPERTY SOURCES)
    list(FILTER files INCLUDE REGEX "_test[.](cpp|mm)$")
    foreach(source IN LISTS files)
        cmake_path(RELATIVE_PATH source)
        cmake_path(GET source STEM LAST_ONLY tag)
        set(name "${target}")
        if(source MATCHES "^([^/]+)/")
            string(APPEND name "::${CMAKE_MATCH_1}")
        endif()
        list(APPEND subjects "${name}")
        list(APPEND cases_${name} "[#${tag}]~[isolated]")
    endforeach()
    list(REMOVE_DUPLICATES subjects)
    foreach(name IN LISTS subjects)
        list(JOIN cases_${name} "," spec)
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
    reuse_objcxx_headers(${target} rasm-rhino-objects)
endfunction()
