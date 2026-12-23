if(NOT TARGET rasm-bench-metal OR NOT TARGET rasm-denoising)
    return()
endif()

project(rasm-denoising-bench LANGUAGES CXX OBJCXX)

# --- [BENCHMARKS] -----------------------------------------------------------------------

add_executable(${PROJECT_NAME} denoiser.mm)
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-denoising rasm-bench rasm-bench-metal)
set_property(TARGET ${PROJECT_NAME} APPEND PROPERTY BUILD_RPATH "$<TARGET_FILE_DIR:OpenImageDenoise::OpenImageDenoise>")
