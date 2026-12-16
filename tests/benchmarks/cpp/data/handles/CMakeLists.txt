if(NOT TARGET rasm-bench OR NOT TARGET rasm-handles)
    return()
endif()

project(rasm-handles-bench LANGUAGES CXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-handles-bench slot_map.cpp)
target_link_libraries(rasm-handles-bench PRIVATE rasm-handles rasm-bench)
