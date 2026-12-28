project(rasm-vector VERSION 0.1.0 DESCRIPTION "Fill, stroke, paint, contour and tile vector outlines on the GPU through Metal functions or a C23 interface")
include("${CMAKE_CURRENT_LIST_DIR}/../shading/listing/listing.cmake")

# --- [TARGETS] --------------------------------------------------------------------------

add_library(
    ${PROJECT_NAME}
    STATIC
    areas.cpp
    contours.cpp
    drawings.cpp
    fitting.cpp
    glyphs.cpp
    paths.cpp
    windows.cpp
)
target_interface(${PROJECT_NAME})
target_limits(${PROJECT_NAME} graphics/vector)
target_link_libraries(${PROJECT_NAME} PUBLIC rasm-scheduling-abi rasm-shading PRIVATE rasm-outcomes)
if(TARGET rasm-scheduling)
    add_library(rasm-vector-pictures STATIC picture.mm)
    target_sources(rasm-vector-pictures PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES picture.h)
    target_link_libraries(rasm-vector-pictures PUBLIC ${PROJECT_NAME} PRIVATE rasm-outcomes rasm-scheduling)
    target_frameworks(rasm-vector-pictures PRIVATE Foundation Metal)
endif()
