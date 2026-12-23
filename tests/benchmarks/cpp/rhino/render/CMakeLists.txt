if(NOT TARGET rasm-rhino-bench)
    return()
endif()

project(rasm-rhino-render-bench LANGUAGES CXX OBJCXX)

# --- [BENCHMARKS] -----------------------------------------------------------------------

add_rhino_benchmark(main.mm)
