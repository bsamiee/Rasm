if(NOT oidn IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()

project(rasm-metal VERSION 0.1.0 DESCRIPTION "Metal, MetalFX, OIDN, and MPS native bridge through a C interface" LANGUAGES C OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(OpenImageDenoise CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-metal SHARED denoise.mm interop.mm)
target_sources(rasm-metal PUBLIC FILE_SET HEADERS BASE_DIRS "${CMAKE_SOURCE_DIR}/libs/cpp" FILES ${headers})
set_source_files_properties(denoise.mm PROPERTIES COMPILE_DEFINITIONS "RASM_METAL_INTERFACE_DIGEST=0x${digest}ULL")
target_compile_definitions(rasm-metal INTERFACE "RASM_METAL_INTERFACE_DIGEST=0x${digest}ULL")
get_target_property(oidn_include OpenImageDenoise INTERFACE_INCLUDE_DIRECTORIES)
target_include_directories(rasm-metal SYSTEM PRIVATE "${oidn_include}")
target_link_options(
    rasm-metal
    PRIVATE "$<TARGET_FILE:OpenImageDenoise>" "LINKER:-rpath,@loader_path" "SHELL:-framework MetalFX" "SHELL:-framework MetalPerformanceShaders" "SHELL:-framework Foundation"
)
