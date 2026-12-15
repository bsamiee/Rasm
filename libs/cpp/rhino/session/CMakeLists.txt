if(NOT TARGET rasm-rhino-interactive)
    return()
endif()

project(rasm-rhino VERSION 0.1.0 DESCRIPTION "Rhino SDK capabilities RhinoCommon lacks, through a C interface" LANGUAGES C CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

set(subsystems
    rasm-rhino-values
    rasm-rhino-modeling
    rasm-rhino-document
    rasm-rhino-events
    rasm-rhino-render
    rasm-rhino-viewport
    rasm-rhino-interactive
)
file(GLOB units CONFIGURE_DEPENDS "*.mm")
file(GLOB public_headers CONFIGURE_DEPENDS "*.h")
add_library(rasm-rhino-objects OBJECT ${units})
set_target_properties(rasm-rhino-objects PROPERTIES POSITION_INDEPENDENT_CODE ON)
target_sources(rasm-rhino-objects PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../.. FILES session.hpp)
foreach(subsystem IN LISTS subsystems)
    get_target_property(headers ${subsystem} HEADER_SET)
    list(APPEND public_headers ${headers})
    target_sources(rasm-rhino-objects INTERFACE $<TARGET_OBJECTS:${subsystem}>)
endforeach()
set_target_properties(
    ${subsystems}
    rasm-rhino-objects
    PROPERTIES C_VISIBILITY_PRESET default CXX_VISIBILITY_PRESET default OBJC_VISIBILITY_PRESET default OBJCXX_VISIBILITY_PRESET default
)
target_compile_definitions(rasm-rhino-objects PRIVATE "$<TARGET_PROPERTY:rasm-rhino,INTERFACE_COMPILE_DEFINITIONS>")
target_link_libraries(
    rasm-rhino-objects
    PRIVATE ${subsystems} rasm-rhino-abi rhino_sdk_cpp::RhCommon rhino_sdk_cpp::RhMaterialEditor magic_enum::magic_enum Boost::scope unordered_dense::unordered_dense
)
reuse_rhino_headers(rasm-rhino-objects)
target_link_options(rasm-rhino-objects INTERFACE "SHELL:-framework Accelerate" "SHELL:-framework AppKit")

# --- [PUBLIC_C_ABI] ---------------------------------------------------------------------

add_library(rasm-rhino SHARED)
set_target_properties(rasm-rhino PROPERTIES LINKER_LANGUAGE OBJCXX)
target_sources(rasm-rhino PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES ${public_headers})
target_link_libraries(rasm-rhino PRIVATE "$<BUILD_LOCAL_INTERFACE:rasm-rhino-objects>")
