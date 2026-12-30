cmake_minimum_required(VERSION 4.5)

# --- [INSTALLATION] ---------------------------------------------------------------------

set(staged "${CMAKE_BINARY_DIR}/staged")
set(prefix "${CMAKE_BINARY_DIR}/package prefix")
file(REMOVE_RECURSE "${staged}" "${prefix}")
foreach(tree IN LISTS trees)
    execute_process(
        COMMAND "${CMAKE_COMMAND}" -E env --unset=DESTDIR --unset=CMAKE_INSTALL_MODE "${CMAKE_COMMAND}" --install "${tree}" --prefix "${staged}" --config "${CMAKE_BUILD_TYPE}"
        OUTPUT_QUIET
        COMMAND_ERROR_IS_FATAL ANY
    )
endforeach()
file(RENAME "${staged}" "${prefix}")

# --- [PROJECT] --------------------------------------------------------------------------

project(consumer LANGUAGES C CXX)
enable_testing()
if(APPLE)
    enable_language(OBJC OBJCXX)
    add_compile_options("$<$<COMPILE_LANGUAGE:OBJC,OBJCXX>:-fobjc-arc>")
endif()
include("${dialects}")

# --- [DEPENDENCIES] ---------------------------------------------------------------------

list(PREPEND CMAKE_PREFIX_PATH "${prefix}")
find_package(${package} CONFIG REQUIRED)
get_property(type TARGET ${imported} PROPERTY TYPE)

# --- [HEADERS] --------------------------------------------------------------------------

set(headers "")
get_property(linked TARGET ${imported} PROPERTY HEADER_SET_linked_headers)
get_property(sets TARGET ${imported} PROPERTY INTERFACE_HEADER_SETS)
foreach(set IN LISTS sets)
    get_property(files TARGET ${imported} PROPERTY HEADER_SET_${set})
    list(APPEND headers ${files})
endforeach()
set(interface ${headers})
list(FILTER interface INCLUDE REGEX "[.]h$")
list(REMOVE_ITEM interface ${linked})

set(extensions c cpp)
set(patterns "[.]h$" "[.]hxx$")
if(APPLE AND type STREQUAL SHARED_LIBRARY)
    set(extensions c cpp mm)
    set(patterns "[.]h$" "[.]h$" "[.]hxx$")
elseif(type STREQUAL SHARED_LIBRARY)
    set(patterns "[.]h$" "[.]h(xx)?$")
elseif(APPLE)
    set(extensions m mm)
endif()
set(units "")
foreach(extension pattern IN ZIP_LISTS extensions patterns)
    set(included ${headers})
    list(FILTER included INCLUDE REGEX "${pattern}")
    if(included)
        set(unit "${CMAKE_CURRENT_BINARY_DIR}/headers.${extension}")
        string(REPLACE "${prefix}/include/" "" included "${included}")
        list(TRANSFORM included REPLACE "^(.+)$" "#include <\\1>\n")
        string(JOIN "" included ${included})
        file(CONFIGURE OUTPUT "${unit}" CONTENT "${included}" @ONLY)
        list(APPEND units "${unit}")
    endif()
endforeach()
add_library(headers OBJECT ${units})
target_link_libraries(headers PRIVATE ${imported})

# --- [TESTS] ----------------------------------------------------------------------------

# --- [EXPORTS]

if(type STREQUAL SHARED_LIBRARY)
    add_test(
        NAME exports
        COMMAND
            "${CMAKE_COMMAND}" "-Dlibrary=$<TARGET_FILE:${imported}>" "-Dnm=${CMAKE_NM}" "-Dcompiler=${CMAKE_C_COMPILER}" "-Dsysroot=${CMAKE_OSX_SYSROOT}" "-Dinclude=${prefix}/include"
            "-Dstandard=${CMAKE_C${CMAKE_C_STANDARD}_STANDARD_COMPILE_OPTION}" "-Dheaders=${interface}" -P "${CMAKE_CURRENT_SOURCE_DIR}/exports.cmake"
    )
endif()

# --- [CLIENT]

set(roots "${CMAKE_BINARY_DIR}" ${client_options})
list(FILTER roots INCLUDE REGEX "^(/|LINKER:-rpath,)")
list(TRANSFORM roots REPLACE "^LINKER:-rpath,(.+)/[^/]+$" "\\1")
if(TOOLCHAIN_SANITIZERS)
    execute_process(COMMAND "${CMAKE_C_COMPILER}" -print-runtime-dir OUTPUT_VARIABLE runtime OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
    list(APPEND roots "${runtime}")
endif()
file(GLOB libraries "${prefix}/lib/*.dylib")
foreach(library IN LISTS libraries)
    if(IS_SYMLINK "${library}")
        list(REMOVE_ITEM libraries "${library}")
    endif()
endforeach()

if(client)
    list(POP_FRONT client source)
    cmake_path(GET source EXTENSION LAST_ONLY language)
    if(language STREQUAL ".cmake")
        include("${source}")
        return()
    endif()
    cmake_path(GET source PARENT_PATH folder)
    set(variants "${language}")
    if(language STREQUAL ".c")
        list(APPEND variants .cpp)
    endif()
    foreach(variant IN LISTS variants)
        string(REPLACE "." "client_" name "${variant}")
        set(unit "${CMAKE_CURRENT_BINARY_DIR}/client${variant}")
        configure_file("${source}" "${unit}" COPYONLY)
        add_executable(${name} "${unit}" ${client})
        target_include_directories(${name} PRIVATE "${folder}")
        target_link_libraries(${name} PRIVATE ${imported} ${client_libraries})
        target_link_options(${name} PRIVATE ${client_options})
        if(APPLE)
            add_test(
                NAME ${name}
                COMMAND "${CMAKE_COMMAND}" "-Dclient=$<TARGET_FILE:${name}>" "-Dlibraries=${libraries}" "-Droots=${roots}" -P "${CMAKE_CURRENT_SOURCE_DIR}/client.cmake"
            )
        else()
            add_test(NAME ${name} COMMAND ${name})
        endif()
    endforeach()
endif()
