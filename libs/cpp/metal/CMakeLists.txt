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

# --- [INSTALL] --------------------------------------------------------------------------

get_target_property(oidn_core OpenImageDenoise::OpenImageDenoise_core IMPORTED_LOCATION_RELEASE)
cmake_path(GET oidn_core PARENT_PATH oidn_libraries)
cmake_path(GET oidn_libraries PARENT_PATH oidn_prefix)
file(GLOB oidn_devices CONFIGURE_DEPENDS "${oidn_libraries}/lib*_device_*${CMAKE_SHARED_LIBRARY_SUFFIX}")
install(IMPORTED_RUNTIME_ARTIFACTS OpenImageDenoise::OpenImageDenoise OpenImageDenoise::OpenImageDenoise_core)
install(FILES ${oidn_devices} TYPE LIB)
install(DIRECTORY "${oidn_prefix}/share/OpenImageDenoise" TYPE DATA)
install(DIRECTORY "${oidn_prefix}/include/OpenImageDenoise" TYPE INCLUDE)
