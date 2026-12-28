if(APPLE)
    set(languages OBJCXX)
endif()
project(rasm-reconstruction VERSION 0.1.0 DESCRIPTION "Kernels and a C23 interface that enlarge, clean and interpolate a moving view from its frames and their history" LANGUAGES C CXX ${languages})

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies rasm-scheduling rasm-shading)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} STATIC history.cpp)
target_interface(${PROJECT_NAME})
target_link_libraries(${PROJECT_NAME} PUBLIC rasm-scheduling-abi rasm-shading)
if(APPLE)
    target_sources(${PROJECT_NAME} INTERFACE FILE_SET metalfx_headers TYPE HEADERS BASE_DIRS ../.. FILES denoised_scaling.hpp)
    set_source_files_properties(denoised_scaling.hpp PROPERTIES LANGUAGE OBJCXX)
    target_frameworks(${PROJECT_NAME} INTERFACE MetalFX)
endif()
if(TARGET rasm-scheduling)
    add_library(rasm-reconstruction-frames SHARED frames.mm light_filter.mm)
    target_sources(rasm-reconstruction-frames PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES frames.h)
    target_link_libraries(rasm-reconstruction-frames PUBLIC ${PROJECT_NAME} PRIVATE rasm-outcomes rasm-scheduling)
    target_exports(rasm-reconstruction-frames reconstruction_)
    target_frameworks(rasm-reconstruction-frames PRIVATE Foundation Metal MetalFX MetalPerformanceShaders)
endif()
