if(NOT TARGET rasm-bench OR NOT TARGET rhino_sdk_cpp::OpenNURBS)
    return()
endif()

project(rasm-rhino-opennurbs-bench LANGUAGES CXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-opennurbs-bench main.cpp)
target_compile_definitions(rasm-rhino-opennurbs-bench PRIVATE OPENNURBS_IMPORTS ON_RUNTIME_APPLE)
target_link_libraries(rasm-rhino-opennurbs-bench PRIVATE rhino_sdk_cpp::OpenNURBS rasm-bench "$<TARGET_NAME_IF_EXISTS:rhino_sdk_cpp::Runtime>")
