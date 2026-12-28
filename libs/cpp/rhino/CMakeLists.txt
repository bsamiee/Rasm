project(rasm-rhino VERSION 0.1.0 DESCRIPTION "Rhino SDK capabilities RhinoCommon lacks, through a C interface" LANGUAGES C CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include(metallib)
find_package(boost_scope CONFIG REQUIRED GLOBAL)
find_package(magic_enum CONFIG REQUIRED GLOBAL)
find_package(rhino_sdk_cpp REQUIRED GLOBAL)
find_package(unordered_dense CONFIG REQUIRED GLOBAL)

# --- [SOURCES] --------------------------------------------------------------------------

file(GLOB_RECURSE units CONFIGURE_DEPENDS "*.cpp" "*.mm")
file(GLOB_RECURSE public_headers CONFIGURE_DEPENDS "*.h")
file(GLOB_RECURSE private_headers CONFIGURE_DEPENDS "*.hpp")
foreach(files IN ITEMS units public_headers private_headers)
    list(FILTER ${files} EXCLUDE REGEX "/rhino/shading/")
endforeach()

# --- [TARGETS] --------------------------------------------------------------------------

# --- [OBJECTS]

add_library(${PROJECT_NAME}-objects OBJECT ${units})
set_source_files_properties(${units} PROPERTIES LANGUAGE OBJCXX)
set_property(TARGET ${PROJECT_NAME}-objects PROPERTY POSITION_INDEPENDENT_CODE ON)
target_compile_features(${PROJECT_NAME}-objects PUBLIC cxx_std_26)
target_sources(${PROJECT_NAME}-objects PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES ${public_headers} PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS .. FILES ${private_headers})
target_link_libraries(
    ${PROJECT_NAME}-objects
    PUBLIC rhino_sdk_cpp::RhCore Boost::scope magic_enum::magic_enum unordered_dense::unordered_dense
    PRIVATE rasm-shading rhino_sdk_cpp::RhCommon rhino_sdk_cpp::RhMaterialEditor
)
target_frameworks(
    ${PROJECT_NAME}-objects
    PRIVATE
    Accelerate
    AppKit
    CoreFoundation
    CoreGraphics
    CoreText
    Foundation
    Metal
)

# --- [PRECOMPILED_HEADERS]

set(precompiled_headers
    ${rhino_sdk_cpp_PRECOMPILE_HEADERS}
    rhinoSdkChannelAttributes.h
    CoreText/CTLine.h
    CoreText/CTRun.h
    Foundation/NSException.h
    Foundation/NSString.h
    dispatch/dispatch.h
    os/lock.h
    os/log.h
    pthread.h
    ankerl/unordered_dense.h
    boost/scope/defer.hpp
    boost/scope/scope_exit.hpp
    boost/scope/unique_resource.hpp
    magic_enum/magic_enum.hpp
    magic_enum/magic_enum_flags.hpp
    magic_enum/magic_enum_switch.hpp
    algorithm
    array
    atomic
    bit
    chrono
    cmath
    compare
    concepts
    cstddef
    cstdint
    deque
    exception
    expected
    flat_map
    flat_set
    functional
    iterator
    limits
    list
    memory
    memory_resource
    mutex
    new
    numeric
    optional
    ranges
    span
    stdexcept
    string_view
    tuple
    type_traits
    utility
    variant
    vector
)
list(TRANSFORM precompiled_headers REPLACE "^(.+)$" "$<$<COMPILE_LANGUAGE:OBJCXX>:<\\1$<ANGLE-R>>")
target_precompile_headers(${PROJECT_NAME}-objects PRIVATE ${precompiled_headers})

# --- [SHADERS]

target_metallib(${PROJECT_NAME}-objects SOURCES widgets/drawing/effects.metal INCLUDE_TARGETS rasm-shading EMBEDDED_IN widgets/drawing/shaders.mm)
set_property(SOURCE widgets/drawing/shaders.mm APPEND PROPERTY COMPILE_OPTIONS "--embed-dir=${CMAKE_RUNTIME_OUTPUT_DIRECTORY}")

# --- [SHARED_LIBRARY]

add_library(${PROJECT_NAME} SHARED)
set_property(TARGET ${PROJECT_NAME} PROPERTY LINKER_LANGUAGE OBJCXX)
target_sources(${PROJECT_NAME} INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES ${public_headers})
target_link_libraries(${PROJECT_NAME} PRIVATE "$<BUILD_LOCAL_INTERFACE:${PROJECT_NAME}-objects>")
target_exports(${PROJECT_NAME} rhino_)
