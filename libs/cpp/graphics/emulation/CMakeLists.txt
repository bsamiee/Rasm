project(rasm-emulation VERSION 0.1.0 DESCRIPTION "Compile Metal shaders as C++ and run them on a processor, without a Mac or a GPU")

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include("${CMAKE_CURRENT_SOURCE_DIR}/lower.cmake")

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB libraries CONFIGURE_DEPENDS metal_* simd/*.h)
string(TOLOWER "${CMAKE_SYSTEM_NAME}" system)
add_library(
    ${PROJECT_NAME}
    STATIC
    formats.cpp
    groups.cpp
    kernel.cpp
    memory/available_${system}.cpp
    memory/bytes.cpp
    raster.cpp
)
target_sources(
    ${PROJECT_NAME}
    PUBLIC FILE_SET HEADERS BASE_DIRS "${native_include_root}" FILES formats.hxx groups.h image.hxx kernel.hxx memory/bytes.hxx raster.hxx surface.h
    INTERFACE
        FILE_SET metal
            TYPE SOURCES
            BASE_DIRS "${native_include_root}"
            FILES MetalPerformancePrimitives/MetalPerformancePrimitives.h SwiftUI/SwiftUI_Metal.h dispatch.hxx kernels.awk language.rsp lower.cmake lower.sed lower.sh ${libraries}
)
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-outcomes)
