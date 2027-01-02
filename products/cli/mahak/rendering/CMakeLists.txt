project(rasm-mahak-print LANGUAGES CXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} OBJECT print.cpp)
target_sources(${PROJECT_NAME} PRIVATE FILE_SET HEADERS FILES print.hxx surface.h)
target_metal_sources(${PROJECT_NAME} SOURCES print.metal INCLUDES "${native_include_root}")
target_link_libraries(
    ${PROJECT_NAME}
    PRIVATE rasm-emulation rasm-imaging rasm-materials-processor rasm-outcomes rasm-scheduling-processor
)
