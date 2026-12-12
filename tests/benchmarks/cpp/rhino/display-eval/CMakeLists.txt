if(NOT TARGET rasm-rhino-bench OR NOT TARGET rasm-bench)
    return()
endif()

project(rasm-rhino-display-eval-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-display-eval-bench main.mm)
target_link_libraries(rasm-rhino-display-eval-bench PRIVATE rasm-rhino-bench rasm-bench)
