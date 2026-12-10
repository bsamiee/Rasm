if(WIN32)
    return()
endif()

project(rasm-rhino VERSION 0.1.0 DESCRIPTION "Rhino SDK capabilities RhinoCommon lacks, through a C interface" LANGUAGES CXX)

# --- [RUNTIME] --------------------------------------------------------------------------

set(runtime_headers runtime/handles.hpp runtime/status.hpp)
add_library(rasm-rhino-runtime INTERFACE)
target_sources(rasm-rhino-runtime INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES ${runtime_headers})
if(NOT APPLE OR NOT boost-scope IN_LIST VCPKG_MANIFEST_FEATURES OR NOT magic-enum IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()
enable_language(C OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(rhino_sdk_cpp REQUIRED)
find_package(magic_enum CONFIG REQUIRED)
find_package(boost_scope CONFIG REQUIRED)
find_library(app_kit AppKit NO_CACHE REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB units CONFIGURE_DEPENDS RELATIVE "${CMAKE_CURRENT_SOURCE_DIR}" "*/*.mm")
file(GLOB headers CONFIGURE_DEPENDS RELATIVE "${CMAKE_CURRENT_SOURCE_DIR}" "*/*.h")
file(GLOB private_headers CONFIGURE_DEPENDS RELATIVE "${CMAKE_CURRENT_SOURCE_DIR}" "*/*.hpp")
list(REMOVE_ITEM private_headers ${runtime_headers})
add_library(rasm-rhino SHARED ${units})
target_sources(rasm-rhino PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS .. FILES ${private_headers} PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES ${headers})
target_link_libraries(
    rasm-rhino
    PRIVATE rasm-rhino-runtime rhino_sdk_cpp::RhMaterialEditor magic_enum::magic_enum Boost::scope "${app_kit}"
)
