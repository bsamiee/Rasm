project(rasm-rhino-modeling-bench LANGUAGES CXX OBJCXX)

# --- [BENCHMARKS] -----------------------------------------------------------------------

add_rhino_benchmark(main.mm cages.mm morphs.mm pieces.mm)
target_sources(${PROJECT_NAME} PRIVATE FILE_SET HEADERS FILES deformation.hpp pieces.hpp)
