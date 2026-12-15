if(NOT TARGET rasm-bench OR NOT TARGET rasm-denoising OR NOT TARGET rasm-bench-metal)
    return()
endif()

project(rasm-denoising-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-denoising-bench main.mm scene.mm workloads.mm)
target_sources(rasm-denoising-bench PRIVATE FILE_SET HEADERS FILES cases.hpp scene.hpp)
target_link_libraries(rasm-denoising-bench PRIVATE rasm-denoising rasm-bench rasm-bench-metal)
set_property(TARGET rasm-denoising-bench APPEND PROPERTY BUILD_RPATH "$<TARGET_FILE_DIR:OpenImageDenoise::OpenImageDenoise>")
