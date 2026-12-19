if(NOT TARGET rasm-bench-metal OR NOT TARGET rasm-vector-shaders)
    return()
endif()

project(rasm-vector-shaders-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-vector-shaders-bench raster.mm)
target_link_libraries(rasm-vector-shaders-bench PRIVATE rasm-vector-shaders rasm-shading rasm-bench rasm-bench-metal)
target_metallib(rasm-vector-shaders-bench DEFINITION VECTOR_METALLIB INCLUDE_TARGETS rasm-vector-shaders rasm-shading)
