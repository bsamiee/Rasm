project(rasm-meshes VERSION 0.1.0 DESCRIPTION "Measure curvature, shelter, thickness, edges, contact and drainage on triangle meshes, and lay them flat, through a C23 interface")

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Eigen3 CONFIG REQUIRED GLOBAL)
find_package(embree CONFIG REQUIRED GLOBAL)
find_package(TBB CONFIG REQUIRED GLOBAL)
find_package(xxHash CONFIG REQUIRED GLOBAL)

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB units CONFIGURE_DEPENDS "*.cpp")
add_library(${PROJECT_NAME} SHARED ${units})
target_compile_options(${PROJECT_NAME} PRIVATE "$<$<COMPILE_LANGUAGE:CXX>:-fexceptions>")
target_interface(${PROJECT_NAME})
target_exports(${PROJECT_NAME} mesh_)
target_link_libraries(
    ${PROJECT_NAME}
    PRIVATE Eigen3::Eigen embree rasm-outcomes rasm-shading TBB::tbb xxHash::xxhash
)

# --- [LISTING]

target_listing(${PROJECT_NAME} EXPORTS mesh_ PACKAGES ${PROJECT_NAME} FROM graphics/shading)
