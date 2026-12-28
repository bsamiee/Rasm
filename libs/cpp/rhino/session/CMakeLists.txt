project(rasm-rhino VERSION 0.1.0 DESCRIPTION "Rhino SDK capabilities RhinoCommon lacks, through a C interface" LANGUAGES C CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

# --- [OBJECTS]

set(subsystems
    rasm-rhino-modeling
    rasm-rhino-document
    rasm-rhino-events
    rasm-rhino-render
    rasm-rhino-viewport
    rasm-rhino-widgets
    rasm-rhino-input
)
file(GLOB units CONFIGURE_DEPENDS "*.mm")
file(GLOB public_headers CONFIGURE_DEPENDS "*.h")
add_library(rasm-rhino-objects OBJECT ${units})
set_target_properties(rasm-rhino-objects PROPERTIES POSITION_INDEPENDENT_CODE ON)
target_sources(rasm-rhino-objects PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES ${public_headers} PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../.. FILES session.hpp)
foreach(subsystem IN ITEMS rasm-rhino-values ${subsystems})
    target_link_libraries(rasm-rhino-objects PRIVATE ${subsystem})
    target_sources(rasm-rhino-objects INTERFACE $<TARGET_OBJECTS:${subsystem}>)
endforeach()
target_link_libraries(
    rasm-rhino-objects
    PRIVATE rasm-rhino-abi rhino_sdk_cpp::RhCommon rhino_sdk_cpp::RhMaterialEditor magic_enum::magic_enum Boost::scope unordered_dense::unordered_dense
)
reuse_rhino_headers(rasm-rhino-objects)
target_frameworks(
    rasm-rhino-objects
    INTERFACE
    Accelerate
    AppKit
    CoreFoundation
    CoreGraphics
    CoreText
    Foundation
)

# --- [SHARED_LIBRARY]

foreach(subsystem IN ITEMS rasm-rhino-abi ${subsystems})
    get_target_property(headers ${subsystem} HEADER_SET)
    list(APPEND public_headers ${headers})
endforeach()
add_library(rasm-rhino SHARED)
set_target_properties(rasm-rhino PROPERTIES LINKER_LANGUAGE OBJCXX)
target_sources(rasm-rhino INTERFACE FILE_SET HEADERS BASE_DIRS ../.. FILES ${public_headers})
target_link_libraries(rasm-rhino PRIVATE "$<BUILD_LOCAL_INTERFACE:rasm-rhino-objects>")
target_link_options(rasm-rhino PRIVATE "LINKER:-exported_symbol,_rhino_*")
