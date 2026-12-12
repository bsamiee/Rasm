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

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-denoising SHARED denoiser.mm metalfx.mm)
target_sources(rasm-denoising PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES denoiser.h PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../.. FILES error.hpp)
target_link_libraries(rasm-denoising PRIVATE OpenImageDenoise::OpenImageDenoise "${metal_framework}" "${metalfx_framework}")
set_target_properties(rasm-denoising PROPERTIES BUILD_WITH_INSTALL_RPATH ON INSTALL_RPATH @loader_path)

# --- [INSTALL] --------------------------------------------------------------------------

install(IMPORTED_RUNTIME_ARTIFACTS OpenImageDenoise::OpenImageDenoise OpenImageDenoise::OpenImageDenoise_core OpenImageDenoise::OpenImageDenoise_device_metal)
get_target_property(oidn_include OpenImageDenoise::OpenImageDenoise INTERFACE_INCLUDE_DIRECTORIES)
install(DIRECTORY "${OpenImageDenoise_DIR}" TYPE DATA)
install(DIRECTORY "${oidn_include}/OpenImageDenoise" TYPE INCLUDE)
install(DIRECTORY "${OpenImageDenoise_DIR}/../oidn" TYPE DATA FILES_MATCHING PATTERN copyright)
