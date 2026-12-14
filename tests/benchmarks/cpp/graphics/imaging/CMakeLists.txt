if(NOT TARGET rasm-bench OR NOT TARGET rasm-imaging-shaders OR NOT TARGET rasm-bench-metal)
    return()
endif()

project(rasm-imaging-shaders-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

get_property(imaging_kernels TARGET rasm-imaging-shaders PROPERTY SOURCE_SET_kernels)
set(imaging_library "${CMAKE_CURRENT_BINARY_DIR}/imaging.metallib")
rasm_test_metallib(rasm-imaging-shaders-bench-metallib "${imaging_library}" SOURCES ${imaging_kernels} INCLUDE_TARGETS rasm-imaging-shaders)

add_executable(
    rasm-imaging-shaders-bench
    main.mm
    images.mm
    optics.mm
    procedural.mm
    finish.mm
    analysis.mm
    color.mm
    present.mm
    pipeline.mm
)
target_sources(rasm-imaging-shaders-bench PRIVATE FILE_SET generated_artifacts TYPE SOURCES BASE_DIRS "${CMAKE_CURRENT_BINARY_DIR}" FILES "${imaging_library}")
target_compile_definitions(rasm-imaging-shaders-bench PRIVATE "RASM_IMAGING_METALLIB=\"${imaging_library}\"")
target_link_libraries(rasm-imaging-shaders-bench PRIVATE rasm-imaging-shaders rasm-bench rasm-bench-metal)
add_dependencies(rasm-imaging-shaders-bench rasm-imaging-shaders-bench-metallib)

if(TARGET rasm-vector-shaders)
    get_property(vector_kernels TARGET rasm-vector-shaders PROPERTY SOURCE_SET_kernels)
    set(vector_library "${CMAKE_CURRENT_BINARY_DIR}/vector.metallib")
    rasm_test_metallib(rasm-vector-shaders-bench-metallib "${vector_library}" SOURCES ${vector_kernels} INCLUDE_TARGETS rasm-vector-shaders rasm-shading)

    add_executable(rasm-vector-shaders-bench vector.mm)
    target_sources(rasm-vector-shaders-bench PRIVATE FILE_SET generated_artifacts TYPE SOURCES BASE_DIRS "${CMAKE_CURRENT_BINARY_DIR}" FILES "${vector_library}")
    target_compile_definitions(rasm-vector-shaders-bench PRIVATE "RASM_VECTOR_METALLIB=\"${vector_library}\"")
    target_link_libraries(rasm-vector-shaders-bench PRIVATE rasm-vector-shaders rasm-shading rasm-bench rasm-bench-metal)
    add_dependencies(rasm-vector-shaders-bench rasm-vector-shaders-bench-metallib)
endif()

if(TARGET rasm-shading)
    set(shading_library "${CMAKE_CURRENT_BINARY_DIR}/shading.metallib")
    rasm_test_metallib(rasm-shading-shaders-bench-metallib "${shading_library}" SOURCES shading_kernels.metal INCLUDE_TARGETS rasm-shading)

    add_executable(rasm-shading-shaders-bench shading.mm)
    target_sources(rasm-shading-shaders-bench PRIVATE FILE_SET generated_artifacts TYPE SOURCES BASE_DIRS "${CMAKE_CURRENT_BINARY_DIR}" FILES "${shading_library}")
    target_compile_definitions(rasm-shading-shaders-bench PRIVATE "RASM_SHADING_METALLIB=\"${shading_library}\"")
    target_link_libraries(rasm-shading-shaders-bench PRIVATE rasm-shading rasm-bench rasm-bench-metal)
    add_dependencies(rasm-shading-shaders-bench rasm-shading-shaders-bench-metallib)
endif()
