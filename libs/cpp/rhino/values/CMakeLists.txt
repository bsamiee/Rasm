project(rasm-rhino-values LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

option(REQUIRE_RHINO_RUNTIME "Require the Rhino application for native runtime tests" OFF)
set(architectures "${CMAKE_OSX_ARCHITECTURES}")
if(NOT architectures)
    set(architectures "${CMAKE_SYSTEM_PROCESSOR}")
endif()
set(build_sdk FALSE)
if(CMAKE_SYSTEM_NAME STREQUAL "Darwin" AND architectures STREQUAL "arm64" AND TARGET rasm-handles AND magic-enum IN_LIST VCPKG_MANIFEST_FEATURES AND unordered-dense IN_LIST VCPKG_MANIFEST_FEATURES)
    set(build_sdk TRUE)
endif()
if(REQUIRE_RHINO_RUNTIME)
    if(NOT build_sdk)
        message(FATAL_ERROR "REQUIRE_RHINO_RUNTIME requires the arm64 macOS Rhino SDK build")
    endif()
    find_package(rhino_sdk_cpp REQUIRED GLOBAL COMPONENTS Runtime)
elseif(build_sdk)
    find_package(rhino_sdk_cpp REQUIRED GLOBAL OPTIONAL_COMPONENTS Runtime)
elseif(CMAKE_SYSTEM_NAME STREQUAL "Darwin" AND benchmark IN_LIST VCPKG_MANIFEST_FEATURES)
    find_package(rhino_sdk_cpp QUIET OPTIONAL GLOBAL OPTIONAL_COMPONENTS Runtime)
endif()

if(NOT TARGET rasm-handles OR NOT magic-enum IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()
find_package(magic_enum CONFIG REQUIRED GLOBAL)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-rhino-abi INTERFACE)
target_sources(rasm-rhino-abi INTERFACE FILE_SET HEADERS BASE_DIRS ../.. FILES errors.hpp)
target_link_libraries(rasm-rhino-abi INTERFACE rasm-handles magic_enum::magic_enum)

if(NOT build_sdk)
    return()
endif()

enable_language(C OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(unordered_dense CONFIG REQUIRED GLOBAL)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-rhino-values OBJECT callbacks.mm pixels.mm)
set_target_properties(rasm-rhino-values PROPERTIES POSITION_INDEPENDENT_CODE ON)
target_sources(
    rasm-rhino-values
    PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES buffers.h errors.h geometry.h identities.h pixels.h
    PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../.. FILES arguments.hpp boundary.hpp callbacks.hpp enumerations.hpp geometry.hpp host.hpp registrations.hpp
)
target_link_libraries(rasm-rhino-values PUBLIC rasm-rhino-abi rhino_sdk_cpp::RhCore magic_enum::magic_enum unordered_dense::unordered_dense)
target_frameworks(rasm-rhino-values PRIVATE Accelerate CoreFoundation Foundation)
foreach(header IN LISTS rhino_sdk_cpp_PRECOMPILE_HEADERS)
    target_precompile_headers(rasm-rhino-values PRIVATE "$<$<COMPILE_LANGUAGE:OBJCXX>:<${header}$<ANGLE-R>>")
endforeach()

# --- [FUNCTIONS] ------------------------------------------------------------------------

function(reuse_rhino_headers target)
    get_target_property(disabled rasm-rhino-values DISABLE_PRECOMPILE_HEADERS)
    if(NOT disabled)
        target_precompile_headers(${target} REUSE_FROM rasm-rhino-values)
    endif()
endfunction()

function(add_rhino_subsystem target)
    file(GLOB_RECURSE units CONFIGURE_DEPENDS "*.mm")
    file(GLOB_RECURSE public_headers CONFIGURE_DEPENDS "*.h")
    file(GLOB_RECURSE private_headers CONFIGURE_DEPENDS "*.hpp")
    add_library(${target} OBJECT ${units})
    set_target_properties(${target} PROPERTIES POSITION_INDEPENDENT_CODE ON)
    target_sources(${target} PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES ${public_headers} PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../.. FILES ${private_headers})
    target_link_libraries(${target} PRIVATE rasm-rhino-values ${ARGN})
    reuse_rhino_headers(${target})
endfunction()
