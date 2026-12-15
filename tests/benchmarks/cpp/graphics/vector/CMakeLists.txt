if(NOT TARGET rasm-bench OR NOT TARGET rasm-vector-shaders OR NOT TARGET rasm-bench-metal)
    return()
endif()

project(rasm-vector-shaders-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-vector-shaders-bench main.mm)
target_link_libraries(rasm-vector-shaders-bench PRIVATE rasm-vector-shaders rasm-shading rasm-bench rasm-bench-metal)
get_property(vector_kernels TARGET rasm-vector-shaders PROPERTY SOURCE_SET_kernels)
rasm_test_metallib(rasm-vector-shaders-bench DEFINITION RASM_VECTOR_METALLIB SOURCES ${vector_kernels} INCLUDE_TARGETS rasm-vector-shaders rasm-shading)
