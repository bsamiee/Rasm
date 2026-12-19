if(NOT TARGET rasm-rhino-bench)
    return()
endif()

project(rasm-rhino-viewport-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_rhino_benchmark(main.mm)
