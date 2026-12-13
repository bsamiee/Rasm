if(NOT CMAKE_SYSTEM_NAME STREQUAL "Darwin" OR NOT oidn IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()
if((CMAKE_OSX_ARCHITECTURES AND NOT CMAKE_OSX_ARCHITECTURES STREQUAL "arm64") OR (NOT CMAKE_OSX_ARCHITECTURES AND NOT CMAKE_SYSTEM_PROCESSOR STREQUAL "arm64"))
    return()
endif()

project(rasm-denoising VERSION 0.1.0 DESCRIPTION "OpenImageDenoise and MetalFX native bridge through a C23 interface" LANGUAGES C OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(OpenImageDenoise CONFIG REQUIRED GLOBAL)
find_library(metal_framework Metal NO_CACHE REQUIRED)
find_library(metalfx_framework MetalFX NO_CACHE REQUIRED)
include(GNUInstallDirs)

get_target_property(oidn_library OpenImageDenoise::OpenImageDenoise IMPORTED_LOCATION_RELEASE)
get_target_property(oidn_include OpenImageDenoise::OpenImageDenoise INTERFACE_INCLUDE_DIRECTORIES)
cmake_path(GET oidn_include PARENT_PATH oidn_prefix)
cmake_path(GET oidn_include FILENAME oidn_includedir)
cmake_path(GET oidn_library PARENT_PATH oidn_libdir)
cmake_path(RELATIVE_PATH oidn_libdir BASE_DIRECTORY "${oidn_prefix}")
cmake_path(RELATIVE_PATH OpenImageDenoise_DIR BASE_DIRECTORY "${oidn_prefix}" OUTPUT_VARIABLE oidn_configdir)
cmake_path(GET oidn_configdir PARENT_PATH oidn_licensedir)
cmake_path(APPEND oidn_licensedir oidn)
cmake_path(RELATIVE_PATH oidn_libdir BASE_DIRECTORY "${CMAKE_INSTALL_LIBDIR}" OUTPUT_VARIABLE oidn_rpath)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-denoising SHARED denoiser.mm metalfx.mm)
target_sources(
    rasm-denoising
    PUBLIC
        FILE_SET HEADERS BASE_DIRS ../.. FILES denoiser.h
        FILE_SET clang_module TYPE HEADERS BASE_DIRS ../.. FILES module.modulemap Denoising.apinotes
    PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../.. FILES errors.hpp
)
target_link_libraries(rasm-denoising PRIVATE OpenImageDenoise::OpenImageDenoise "${metal_framework}" "${metalfx_framework}")
set_target_properties(rasm-denoising PROPERTIES BUILD_WITH_INSTALL_RPATH ON INSTALL_RPATH @loader_path)
if(NOT oidn_rpath STREQUAL ".")
    set_property(TARGET rasm-denoising APPEND PROPERTY INSTALL_RPATH "@loader_path/${oidn_rpath}")
endif()

# --- [INSTALL] --------------------------------------------------------------------------

install(IMPORTED_RUNTIME_ARTIFACTS OpenImageDenoise::OpenImageDenoise OpenImageDenoise::OpenImageDenoise_core OpenImageDenoise::OpenImageDenoise_device_metal LIBRARY DESTINATION "${oidn_libdir}")
install(DIRECTORY "${OpenImageDenoise_DIR}/" DESTINATION "${oidn_configdir}")
install(DIRECTORY "${oidn_include}/OpenImageDenoise" DESTINATION "${oidn_includedir}")
install(FILES "${oidn_prefix}/${oidn_licensedir}/copyright" DESTINATION "${oidn_licensedir}")
