cmake_minimum_required(VERSION 4.5)

if(WIN32)
    return()
endif()

project(rasm-rhino VERSION 0.1.0 SPDX_LICENSE MIT DESCRIPTION "Rhino SDK capabilities RhinoCommon lacks, through a C interface" HOMEPAGE_URL "https://github.com/bsamiee/Rasm" LANGUAGES CXX)

# --- [RUNTIME] --------------------------------------------------------------------------

set(runtime_headers runtime/handles.hpp runtime/status.hpp)
add_library(rasm-rhino-runtime INTERFACE)
target_sources(rasm-rhino-runtime INTERFACE FILE_SET HEADERS BASE_DIRS "${CMAKE_SOURCE_DIR}/libs/cpp" FILES ${runtime_headers})
if(CMAKE_DISABLE_FIND_PACKAGE_rhino_sdk_cpp)
    return()
endif()
enable_language(C OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(rhino_sdk_cpp CONFIG REQUIRED)
find_package(magic_enum CONFIG REQUIRED)
find_package(boost_scope CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB units CONFIGURE_DEPENDS RELATIVE "${CMAKE_CURRENT_SOURCE_DIR}" "*/*.mm")
file(GLOB private_headers CONFIGURE_DEPENDS RELATIVE "${CMAKE_CURRENT_SOURCE_DIR}" "*/*.hpp")
list(REMOVE_ITEM private_headers ${runtime_headers})
file(GLOB interface_headers CONFIGURE_DEPENDS RELATIVE "${CMAKE_CURRENT_SOURCE_DIR}" "*/*.h")
set_source_files_properties(${interface_headers} PROPERTIES LANGUAGE C)
add_library(rasm-rhino SHARED ${units})
set_target_properties(
    rasm-rhino
    PROPERTIES EXPORT_NAME rhino MACHO_COMPATIBILITY_VERSION "${PROJECT_VERSION}" MACHO_CURRENT_VERSION "${PROJECT_VERSION}"
)
target_sources(
    rasm-rhino
    PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS "${CMAKE_SOURCE_DIR}/libs/cpp" FILES ${private_headers}
    PUBLIC FILE_SET HEADERS BASE_DIRS "${CMAKE_SOURCE_DIR}/libs/cpp" FILES ${interface_headers}
)
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${interface_headers})
include(digest.cmake)
set_source_files_properties(runtime/library.mm PROPERTIES COMPILE_DEFINITIONS "RASM_RHINO_INTERFACE_DIGEST=0x${digest}ULL")
set_source_files_properties(ui/objects.mm PROPERTIES COMPILE_DEFINITIONS "RASM_RHINO_INTERFACE_DIGEST_STRING=\"${digest}\"")
target_compile_definitions(rasm-rhino INTERFACE "RASM_RHINO_INTERFACE_DIGEST=0x${digest}ULL")
target_link_libraries(
    rasm-rhino
    PRIVATE rhino_sdk_cpp::RhCore rhino_sdk_cpp::OpenNURBS rhino_sdk_cpp::RhMaterialEditor magic_enum::magic_enum Boost::scope "-framework AppKit"
)

# --- [INSTALL] --------------------------------------------------------------------------

include(GNUInstallDirs)
install(TARGETS rasm-rhino EXPORT rasm-rhino FILE_SET HEADERS)
install(PACKAGE_INFO rasm-rhino EXPORT rasm-rhino)
install(SBOM rasm-rhino EXPORTS rasm-rhino)
install(FILES "${rhino_sdk_cpp_CONFIG}" "${rhino_sdk_cpp_DIR}/rhino_sdk_cpp-config-version.cmake" DESTINATION "${CMAKE_INSTALL_LIBDIR}/cmake/rhino_sdk_cpp")
