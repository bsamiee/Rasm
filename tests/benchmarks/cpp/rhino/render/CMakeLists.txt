if(NOT TARGET rasm-bench OR NOT TARGET rasm-rhino-bench)
    return()
endif()

project(rasm-rhino-render-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-render-bench main.mm channels.mm)
target_sources(rasm-rhino-render-bench PRIVATE FILE_SET HEADERS FILES cases.hpp)
target_link_libraries(rasm-rhino-render-bench PRIVATE rasm-rhino-bench rasm-bench)
reuse_rhino_headers(rasm-rhino-render-bench)
