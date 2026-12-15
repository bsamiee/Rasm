if(NOT TARGET rasm-bench OR NOT TARGET rasm-rhino-bench)
    return()
endif()

project(rasm-rhino-viewport-bench LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-viewport-bench main.mm depth_image.mm)
target_sources(rasm-rhino-viewport-bench PRIVATE FILE_SET HEADERS FILES cases.hpp)
target_link_libraries(rasm-rhino-viewport-bench PRIVATE rasm-rhino-bench rasm-bench)
reuse_rhino_headers(rasm-rhino-viewport-bench)
