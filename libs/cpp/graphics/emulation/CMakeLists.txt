project(rasm-emulation VERSION 0.1.0 DESCRIPTION "Metal shaders compiled as C++ and run on a processor")

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include("${CMAKE_CURRENT_SOURCE_DIR}/lower.cmake")
set(package_dependencies rasm-outcomes rasm-scheduling)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} STATIC kernel.cpp plans.cpp raster.cpp rows.cpp)
target_sources(
    ${PROJECT_NAME}
    PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES image.hpp kernel.hpp plans.hpp raster.hpp rows.h surface.h
    INTERFACE
        FILE_SET metal
            TYPE SOURCES
            BASE_DIRS ../..
            FILES
                SwiftUI/SwiftUI_Metal.h
                dispatch.hpp
                kernels.awk
                language.rsp
                lower.cmake
                lower.sed
                lower.sh
                metal_curves
                metal_kernels
                metal_mesh
                metal_raytracing
                metal_stdlib
                simd/matrix_types.h
                simd/packed.h
                simd/types.h
                simd/vector_types.h
)
target_link_libraries(${PROJECT_NAME} PUBLIC rasm-scheduling-abi PRIVATE rasm-outcomes)
