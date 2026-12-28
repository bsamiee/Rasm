project(rasm-emulation-tests LANGUAGES CXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_suite(${PROJECT_NAME} LIBRARIES rasm-emulation)
target_metal_sources(${PROJECT_NAME} SOURCES groups.metal published.metal INCLUDES "${CMAKE_SOURCE_DIR}/libs/cpp")
