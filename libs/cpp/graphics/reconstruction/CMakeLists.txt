project(rasm-reconstruction VERSION 0.1.0 DESCRIPTION "Kernels and a C23 interface that enlarge, clean and interpolate a moving view from its frames and their history")
include("${CMAKE_CURRENT_LIST_DIR}/../shading/listing/listing.cmake")

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} STATIC history.cpp)
target_interface(${PROJECT_NAME})
target_limits(${PROJECT_NAME} graphics/reconstruction)
target_link_libraries(${PROJECT_NAME} PUBLIC rasm-scheduling-abi rasm-shading)
if(TARGET rasm-scheduling)
    add_library(rasm-reconstruction-frames STATIC frames.mm)
    target_sources(rasm-reconstruction-frames PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES frames.h)
    target_link_libraries(rasm-reconstruction-frames PUBLIC ${PROJECT_NAME} PRIVATE rasm-outcomes rasm-scheduling)
    target_frameworks(rasm-reconstruction-frames PRIVATE Foundation Metal MetalFX)
endif()
