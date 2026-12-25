project(rasm-vector-pictures VERSION 0.1.0 DESCRIPTION "Fills, strokes, gradients, contours and distances of vector outlines on the GPU through a C23 interface" LANGUAGES C OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include("${CMAKE_SOURCE_DIR}/.config/cmake/metallib.cmake")
include(GNUInstallDirs)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} SHARED pictures.mm)
target_sources(${PROJECT_NAME} PUBLIC FILE_SET HEADERS BASE_DIRS ../../.. FILES pictures.h ../../scheduling/pace.h)
target_link_libraries(${PROJECT_NAME} PUBLIC rasm-vector-shaders PRIVATE rasm-scheduling)
target_link_options(${PROJECT_NAME} PRIVATE "LINKER:-exported_symbol,_vector_*")
target_frameworks(${PROJECT_NAME} PRIVATE Foundation Metal)

# --- [SHADERS]

target_metallib(${PROJECT_NAME} INCLUDE_TARGETS rasm-vector-shaders)

# --- [INSTALL] --------------------------------------------------------------------------

install(FILES "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${PROJECT_NAME}.metallib" DESTINATION "${CMAKE_INSTALL_DATADIR}/${PROJECT_NAME}")
