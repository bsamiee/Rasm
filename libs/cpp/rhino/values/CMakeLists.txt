project(rasm-rhino-values LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(boost_scope CONFIG REQUIRED GLOBAL)
find_package(magic_enum CONFIG REQUIRED GLOBAL)
find_package(rhino_sdk_cpp REQUIRED GLOBAL)
find_package(unordered_dense CONFIG REQUIRED GLOBAL)

# --- [TARGETS] --------------------------------------------------------------------------

# --- [ABI]

file(GLOB public_headers CONFIGURE_DEPENDS "*.h")
add_library(rasm-rhino-abi INTERFACE)
target_compile_features(rasm-rhino-abi INTERFACE cxx_std_26)
target_sources(rasm-rhino-abi INTERFACE FILE_SET HEADERS BASE_DIRS ../.. FILES ${public_headers} FILE_SET cpp_headers TYPE HEADERS BASE_DIRS ../.. FILES arguments.hpp errors.hpp slot_map.hpp)
target_link_libraries(rasm-rhino-abi INTERFACE Boost::scope)

# --- [SDK]

add_library(rasm-rhino-values OBJECT callbacks.mm pixels.mm)
set_target_properties(rasm-rhino-values PROPERTIES POSITION_INDEPENDENT_CODE ON)
target_sources(
    rasm-rhino-values
    PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../.. FILES boundary.hpp callbacks.hpp enumerations.hpp geometry.hpp identities.hpp pixels.hpp registrations.hpp text.hpp threads.hpp
)
target_link_libraries(
    rasm-rhino-values
    PUBLIC rasm-rhino-abi rhino_sdk_cpp::RhCore magic_enum::magic_enum unordered_dense::unordered_dense Boost::scope
)
target_frameworks(rasm-rhino-values PRIVATE Accelerate CoreFoundation Foundation)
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
target_precompile_headers(rasm-rhino-values PRIVATE ${precompiled_headers})

# --- [OPERATIONS] -----------------------------------------------------------------------

function(reuse_rhino_headers target)
    get_target_property(disabled rasm-rhino-values DISABLE_PRECOMPILE_HEADERS)
    if(NOT disabled)
        target_precompile_headers(${target} REUSE_FROM rasm-rhino-values)
    endif()
endfunction()

function(add_rhino_subsystem target)
    file(GLOB_RECURSE units CONFIGURE_DEPENDS "*.cpp" "*.mm")
    file(GLOB_RECURSE public_headers CONFIGURE_DEPENDS "*.h")
    file(GLOB_RECURSE private_headers CONFIGURE_DEPENDS "*.hpp")
    set_source_files_properties(${units} PROPERTIES LANGUAGE OBJCXX)
    add_library(${target} OBJECT ${units})
    set_target_properties(${target} PROPERTIES POSITION_INDEPENDENT_CODE ON)
    target_sources(${target} PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES ${public_headers} PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../.. FILES ${private_headers})
    target_link_libraries(${target} PUBLIC rasm-rhino-values ${ARGN})
    reuse_rhino_headers(${target})
endfunction()
