if(NOT TARGET rasm-bench OR NOT TARGET rasm-imaging-shaders OR NOT TARGET rasm-bench-metal)
    return()
endif()

project(rasm-imaging-shaders-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

get_property(kernels TARGET rasm-imaging-shaders PROPERTY SOURCE_SET_kernels)
list(FILTER kernels INCLUDE REGEX "/(optics/(bloom|bokeh|convolution|kuwahara)|analysis/(sorting|statistics|texture_operations))\\.metal$")
set(library "${CMAKE_CURRENT_BINARY_DIR}/imaging.metallib")
rasm_test_metallib(rasm-imaging-shaders-bench-metallib "${library}" SOURCES ${kernels} INCLUDE_TARGETS rasm-imaging-shaders)

add_executable(
    rasm-imaging-shaders-bench
    main.mm
    bloom.mm
    bokeh.mm
    convolution.mm
    copy.mm
    images.mm
    kuwahara.mm
    sorting.mm
    statistics.mm
)
target_sources(rasm-imaging-shaders-bench PRIVATE FILE_SET generated_artifacts TYPE SOURCES BASE_DIRS "${CMAKE_CURRENT_BINARY_DIR}" FILES "${library}")
target_compile_definitions(rasm-imaging-shaders-bench PRIVATE "RASM_IMAGING_METALLIB=\"${library}\"")
target_link_libraries(rasm-imaging-shaders-bench PRIVATE rasm-imaging-shaders rasm-bench rasm-bench-metal)
add_dependencies(rasm-imaging-shaders-bench rasm-imaging-shaders-bench-metallib)
