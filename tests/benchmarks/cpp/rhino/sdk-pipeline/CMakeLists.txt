if(NOT TARGET rasm-rhino-bench OR NOT TARGET rasm-bench)
    return()
endif()

project(rasm-rhino-sdk-pipeline-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-sdk-pipeline-bench main.mm)
target_link_libraries(rasm-rhino-sdk-pipeline-bench PRIVATE rasm-rhino-bench rasm-bench)
