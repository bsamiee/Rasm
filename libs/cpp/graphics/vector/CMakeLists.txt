project(rasm-vector-shaders VERSION 0.1.0 DESCRIPTION "Vector outlines as exact coverage, paint, contours and distances, and a C23 interface that draws them on the GPU" LANGUAGES C CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies rasm-scheduling rasm-shading)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} STATIC paths.cpp)
set_property(TARGET ${PROJECT_NAME} PROPERTY CXX_VISIBILITY_PRESET default)
target_interface(${PROJECT_NAME})
target_link_libraries(${PROJECT_NAME} PUBLIC rasm-scheduling-pace rasm-shading)
if(NOT CMAKE_OSX_ARCHITECTURES)
    include("${CMAKE_SOURCE_DIR}/.config/cmake/metallib.cmake")
    include(GNUInstallDirs)
    add_library(rasm-vector-pictures SHARED picture.mm)
    target_sources(rasm-vector-pictures PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES picture.h)
    target_link_libraries(rasm-vector-pictures PUBLIC ${PROJECT_NAME} PRIVATE rasm-scheduling)
    target_link_options(rasm-vector-pictures PRIVATE "LINKER:-exported_symbol,_vector_*")
    target_frameworks(rasm-vector-pictures PRIVATE Foundation Metal)
    target_metallib(rasm-vector-pictures INCLUDE_TARGETS ${PROJECT_NAME})
    install(FILES "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/rasm-vector-pictures.metallib" DESTINATION "${CMAKE_INSTALL_DATADIR}/rasm-vector-pictures")
endif()
