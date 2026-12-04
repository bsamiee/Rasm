if(NOT oidn IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()

project(rasm-metal VERSION 0.1.0 DESCRIPTION "Metal, MetalFX, OIDN, and MPS native bridge through a C interface" LANGUAGES C OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(OpenImageDenoise CONFIG REQUIRED)
find_library(metal_fx MetalFX NO_CACHE REQUIRED)
find_library(metal_performance_shaders MetalPerformanceShaders NO_CACHE REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-metal SHARED denoise.mm interop.mm)
target_sources(rasm-metal PUBLIC FILE_SET HEADERS BASE_DIRS "${CMAKE_SOURCE_DIR}/libs/cpp" FILES ${headers})
set_source_files_properties(denoise.mm PROPERTIES COMPILE_DEFINITIONS "RASM_METAL_INTERFACE_DIGEST=0x${digest}ULL")
target_compile_definitions(rasm-metal INTERFACE "RASM_METAL_INTERFACE_DIGEST=0x${digest}ULL")
target_link_libraries(rasm-metal PRIVATE "$<COMPILE_ONLY:OpenImageDenoise>" "$<TARGET_FILE:OpenImageDenoise>" "${metal_fx}" "${metal_performance_shaders}")
set_target_properties(rasm-metal PROPERTIES BUILD_WITH_INSTALL_RPATH ON INSTALL_RPATH @loader_path)
