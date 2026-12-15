if(NOT TARGET rasm-bench OR NOT TARGET rasm-rhino-bench)
    return()
endif()

project(rasm-rhino-events-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-events-bench main.mm watchers.mm)
target_sources(rasm-rhino-events-bench PRIVATE FILE_SET HEADERS FILES cases.hpp)
target_link_libraries(rasm-rhino-events-bench PRIVATE rasm-rhino-bench rasm-bench)
reuse_rhino_headers(rasm-rhino-events-bench)
