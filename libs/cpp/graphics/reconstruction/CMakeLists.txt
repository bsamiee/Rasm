project(rasm-reconstruction VERSION 0.1.0 DESCRIPTION "Enlarge, clean and interpolate a moving view from its frames and their history, with Metal kernels behind a C23 interface")

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} STATIC history.cpp)
target_interface(${PROJECT_NAME})
target_limits(${PROJECT_NAME})
target_link_libraries(${PROJECT_NAME} PUBLIC rasm-parameters rasm-scheduling-abi rasm-shading)

if(TARGET rasm-scheduling)
    add_library(rasm-reconstruction-frames STATIC frames.mm)
    target_sources(rasm-reconstruction-frames PUBLIC FILE_SET HEADERS BASE_DIRS "${native_include_root}" FILES frames.h)
    target_link_libraries(rasm-reconstruction-frames PUBLIC ${PROJECT_NAME} PRIVATE rasm-outcomes rasm-scheduling)
    target_frameworks(rasm-reconstruction-frames PRIVATE Foundation Metal MetalFX)
endif()
