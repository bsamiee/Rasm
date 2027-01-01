project(rasm-rhino VERSION 0.1.0 DESCRIPTION "Reach what the C++ SDK of Rhino offers and RhinoCommon lacks, through a C23 interface")

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(boost_scope CONFIG REQUIRED GLOBAL)
find_package(magic_enum CONFIG REQUIRED GLOBAL)
find_package(rhino_sdk_cpp REQUIRED GLOBAL)
find_package(unordered_dense CONFIG REQUIRED GLOBAL)

include(metallib)

# --- [TARGETS] --------------------------------------------------------------------------

# --- [OBJECTS]

file(GLOB_RECURSE units CONFIGURE_DEPENDS "*.mm")
add_library(${PROJECT_NAME}-objects OBJECT ${units})
target_interface(${PROJECT_NAME}-objects)
target_include_directories(${PROJECT_NAME}-objects PRIVATE "$<TARGET_PROPERTY:rasm-materials,HEADER_DIRS>")
target_link_libraries(
    ${PROJECT_NAME}-objects
    PUBLIC rasm-outcomes rhino_sdk_cpp::RhCore Boost::scope magic_enum::magic_enum unordered_dense::unordered_dense
    PRIVATE rasm-imaging rasm-parameters rasm-scheduling rasm-shading rasm-vector rhino_sdk_cpp::RhCommon rhino_sdk_cpp::RhMaterialEditor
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

get_property(kernels TARGET ${PROJECT_NAME}-objects PROPERTY SOURCE_SET_kernels)
target_metallib(${PROJECT_NAME}-objects SOURCES ${kernels} ../graphics/imaging/presentation.metal INCLUDE_TARGETS rasm-shading EMBEDDED_IN viewport/passes.mm)

# --- [SHARED_LIBRARY]

add_library(${PROJECT_NAME} SHARED)
target_components(${PROJECT_NAME} ${PROJECT_NAME}-objects)
target_exports(${PROJECT_NAME} rhino_)
