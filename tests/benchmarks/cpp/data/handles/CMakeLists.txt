if(NOT TARGET rasm-bench OR NOT TARGET rasm-handles)
    return()
endif()

project(rasm-handles-bench LANGUAGES CXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-handles-bench churn.cpp entries.cpp find.cpp main.cpp)
target_sources(rasm-handles-bench PRIVATE FILE_SET HEADERS FILES handles.hpp)
target_link_libraries(rasm-handles-bench PRIVATE rasm-handles rasm-bench)
