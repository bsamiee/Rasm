if(NOT TARGET rasm-bench OR NOT TARGET rasm-imaging-shaders OR NOT TARGET rasm-bench-metal)
    return()
endif()

project(rasm-imaging-shaders-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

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
    device.mm
)
target_sources(rasm-imaging-shaders-bench PRIVATE FILE_SET HEADERS FILES cases.hpp images.hpp)
target_link_libraries(rasm-imaging-shaders-bench PRIVATE rasm-imaging-shaders rasm-bench rasm-bench-metal magic_enum::magic_enum)
get_property(imaging_kernels TARGET rasm-imaging-shaders PROPERTY SOURCE_SET_kernels)
rasm_test_metallib(rasm-imaging-shaders-bench DEFINITION RASM_IMAGING_METALLIB SOURCES ${imaging_kernels} INCLUDE_TARGETS rasm-imaging-shaders)
