if(NOT TARGET rasm-rhino-interactive)
    return()
endif()

project(rasm-rhino VERSION 0.1.0 DESCRIPTION "Rhino SDK capabilities RhinoCommon lacks, through a C interface" LANGUAGES C CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(rhino_sdk_cpp REQUIRED)
find_package(magic_enum CONFIG REQUIRED)
find_package(boost_scope CONFIG REQUIRED)
find_package(unordered_dense CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB headers CONFIGURE_DEPENDS "../*/*.h")
add_library(
    rasm-rhino
    SHARED
    library.mm
    entries.mm
    $<TARGET_OBJECTS:rasm-rhino-core>
    $<TARGET_OBJECTS:rasm-rhino-modeling>
    $<TARGET_OBJECTS:rasm-rhino-document>
    $<TARGET_OBJECTS:rasm-rhino-events>
    $<TARGET_OBJECTS:rasm-rhino-render>
    $<TARGET_OBJECTS:rasm-rhino-viewport>
    $<TARGET_OBJECTS:rasm-rhino-interactive>
)
target_sources(rasm-rhino PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../.. FILES session.hpp PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES ${headers})
target_link_libraries(
    rasm-rhino
    PRIVATE
        $<BUILD_INTERFACE:rasm-rhino-abi>
        $<BUILD_INTERFACE:rhino_sdk_cpp::RhCommon>
        $<BUILD_INTERFACE:rhino_sdk_cpp::RhMaterialEditor>
        $<BUILD_INTERFACE:magic_enum::magic_enum>
        $<BUILD_INTERFACE:Boost::scope>
        $<BUILD_INTERFACE:unordered_dense::unordered_dense>
)
target_link_options(rasm-rhino PRIVATE "SHELL:-framework AppKit")
