project(rasm-metal VERSION 0.1.0 DESCRIPTION "Metal, MetalFX, OIDN, and MPS native bridge through a C interface" LANGUAGES C)

# --- [SHADERS] --------------------------------------------------------------------------

file(GLOB_RECURSE shader_headers CONFIGURE_DEPENDS RELATIVE "${CMAKE_CURRENT_SOURCE_DIR}" "shaders/*.h")
add_library(rasm-metal-shaders INTERFACE)
target_sources(rasm-metal-shaders INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES ${shader_headers})
if(NOT oidn IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()
enable_language(OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(OpenImageDenoise CONFIG REQUIRED)
find_library(metal_fx MetalFX NO_CACHE REQUIRED)
find_library(metal_performance_shaders MetalPerformanceShaders NO_CACHE REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-metal SHARED denoise.mm interop.mm)
target_sources(rasm-metal PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES bridge.h)
target_link_libraries(rasm-metal PRIVATE OpenImageDenoise::OpenImageDenoise "${metal_fx}" "${metal_performance_shaders}")
set_target_properties(rasm-metal PROPERTIES BUILD_WITH_INSTALL_RPATH ON INSTALL_RPATH @loader_path)
