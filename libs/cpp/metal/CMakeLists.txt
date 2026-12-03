cmake_minimum_required(VERSION 4.5)

if(NOT APPLE)
    return()
endif()

project(
    rasm-metal
    VERSION 0.1.0
    SPDX_LICENSE MIT
    DESCRIPTION "Metal, MetalFX, OIDN, CoreImage, and MPS native bridge through a C interface"
    HOMEPAGE_URL "https://github.com/bsamiee/Rasm"
    LANGUAGES CXX
)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(OpenImageDenoise CONFIG QUIET)
if(NOT OpenImageDenoise_FOUND)
    return()
endif()
enable_language(C OBJCXX)
find_package(magic_enum CONFIG REQUIRED)
find_package(boost_scope CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

set(interface_headers bridge.h)
set(private_headers status.hpp)
set_source_files_properties(${interface_headers} PROPERTIES LANGUAGE C)
add_library(rasm-metal SHARED denoise.mm interop.mm)
set_target_properties(
    rasm-metal
    PROPERTIES EXPORT_NAME metal MACHO_COMPATIBILITY_VERSION "${PROJECT_VERSION}" MACHO_CURRENT_VERSION "${PROJECT_VERSION}"
)
target_sources(
    rasm-metal
    PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS "${CMAKE_SOURCE_DIR}/libs/cpp" FILES ${private_headers}
    PUBLIC FILE_SET HEADERS BASE_DIRS "${CMAKE_SOURCE_DIR}/libs/cpp" FILES ${interface_headers}
)
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${interface_headers})
include(digest.cmake)
set_source_files_properties(denoise.mm PROPERTIES COMPILE_DEFINITIONS "RASM_METAL_INTERFACE_DIGEST=0x${digest}ULL")
target_compile_definitions(rasm-metal INTERFACE "RASM_METAL_INTERFACE_DIGEST=0x${digest}ULL")
get_target_property(oidn_include OpenImageDenoise INTERFACE_INCLUDE_DIRECTORIES)
target_include_directories(rasm-metal SYSTEM PRIVATE "${oidn_include}")
target_link_options(rasm-metal PRIVATE "$<TARGET_FILE:OpenImageDenoise>" "LINKER:-rpath,@loader_path")
target_link_libraries(
    rasm-metal
    PRIVATE magic_enum::magic_enum Boost::scope "-framework Metal" "-framework MetalFX" "-framework MetalPerformanceShaders" "-framework CoreImage" "-framework Foundation"
)

# --- [INSTALL] --------------------------------------------------------------------------

include(GNUInstallDirs)
install(TARGETS rasm-metal EXPORT rasm-metal FILE_SET HEADERS)
install(PACKAGE_INFO rasm-metal EXPORT rasm-metal)
install(SBOM rasm-metal EXPORTS rasm-metal)
