project(rasm-denoising VERSION 0.1.0 DESCRIPTION "OpenImageDenoise and MetalFX native bridge through a C23 interface" LANGUAGES C)
if(NOT oidn IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()
enable_language(OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(OpenImageDenoise CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-denoising SHARED denoiser.mm metalfx.mm)
target_sources(rasm-denoising PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES denoiser.h PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../.. FILES error.hpp)
target_link_libraries(rasm-denoising PRIVATE OpenImageDenoise::OpenImageDenoise)
target_link_options(rasm-denoising PRIVATE "SHELL:-framework Metal" "SHELL:-framework MetalFX")
set_target_properties(rasm-denoising PROPERTIES BUILD_WITH_INSTALL_RPATH ON INSTALL_RPATH @loader_path)

# --- [INSTALL] --------------------------------------------------------------------------

get_target_property(oidn_core OpenImageDenoise::OpenImageDenoise_core IMPORTED_LOCATION_RELEASE)
cmake_path(GET oidn_core PARENT_PATH oidn_libraries)
cmake_path(GET oidn_libraries PARENT_PATH oidn_prefix)
file(GLOB oidn_devices CONFIGURE_DEPENDS "${oidn_libraries}/lib*_device_*${CMAKE_SHARED_LIBRARY_SUFFIX}")
install(IMPORTED_RUNTIME_ARTIFACTS OpenImageDenoise::OpenImageDenoise OpenImageDenoise::OpenImageDenoise_core)
install(FILES ${oidn_devices} TYPE LIB)
install(DIRECTORY "${oidn_prefix}/share/OpenImageDenoise" TYPE DATA)
install(DIRECTORY "${oidn_prefix}/include/OpenImageDenoise" TYPE INCLUDE)
