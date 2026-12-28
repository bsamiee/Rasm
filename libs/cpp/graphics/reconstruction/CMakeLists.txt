project(rasm-reconstruction VERSION 0.1.0 DESCRIPTION "Kernels and MetalFX bindings that rebuild a clean view from noisy frames and their history" LANGUAGES C CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies rasm-scheduling rasm-shading)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} STATIC history.cpp)
target_compile_features(${PROJECT_NAME} PRIVATE cxx_std_26)
target_interface(${PROJECT_NAME})
target_link_libraries(${PROJECT_NAME} PUBLIC rasm-scheduling-abi rasm-shading)
if(APPLE)
    target_sources(${PROJECT_NAME} INTERFACE FILE_SET metalfx_headers TYPE HEADERS BASE_DIRS ../.. FILES denoised_scaling.hpp)
    set_source_files_properties(denoised_scaling.hpp PROPERTIES LANGUAGE OBJCXX)
    target_frameworks(${PROJECT_NAME} INTERFACE MetalFX)
endif()
