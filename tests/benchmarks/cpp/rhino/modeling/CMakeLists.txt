if(NOT TARGET rasm-bench OR NOT TARGET rasm-rhino-bench)
    return()
endif()

project(rasm-rhino-modeling-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-modeling-bench main.mm cages.mm edge_sliders.mm morphs.mm)
target_sources(rasm-rhino-modeling-bench PRIVATE FILE_SET HEADERS FILES cases.hpp)
target_link_libraries(rasm-rhino-modeling-bench PRIVATE rasm-rhino-bench rasm-bench)
reuse_rhino_headers(rasm-rhino-modeling-bench)
