project(rasm-emulation VERSION 0.1.0 DESCRIPTION "Metal shaders compiled as C++ and run on a processor" LANGUAGES C CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include("${CMAKE_CURRENT_SOURCE_DIR}/lower.cmake")

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} STATIC rows.cpp)
target_compile_features(${PROJECT_NAME} PRIVATE cxx_std_26)
target_sources(
    ${PROJECT_NAME}
    PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES rows.h surface.h
    INTERFACE
        FILE_SET metal
            TYPE SOURCES
            BASE_DIRS ../..
            FILES
                SwiftUI/SwiftUI_Metal.h
                dispatch.hpp
                language.rsp
                lower.cmake
                lower.sed
                lower.sh
                metal_curves
                metal_mesh
                metal_raytracing
                metal_stdlib
                simd/matrix_types.h
                simd/packed.h
                simd/types.h
                simd/vector_types.h
)
