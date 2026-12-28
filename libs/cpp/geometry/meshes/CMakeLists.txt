project(rasm-meshes VERSION 0.1.0 DESCRIPTION "Measure curvature, shelter, thickness, edges, contact and drainage on triangle meshes, and lay them flat, through a C23 interface")

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Eigen3 CONFIG REQUIRED GLOBAL)
find_package(embree CONFIG REQUIRED GLOBAL)
find_package(TBB CONFIG REQUIRED GLOBAL)
find_package(xxHash CONFIG REQUIRED GLOBAL)

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB units CONFIGURE_DEPENDS "*.cpp")
add_library(${PROJECT_NAME}-objects OBJECT ${units})
target_interface(${PROJECT_NAME}-objects)
target_compile_options(${PROJECT_NAME}-objects PRIVATE "$<$<COMPILE_LANGUAGE:CXX>:-fexceptions>")
target_link_libraries(
    ${PROJECT_NAME}-objects
    PRIVATE Eigen3::Eigen embree rasm-outcomes rasm-parameters TBB::tbb xxHash::xxhash
)
add_library(${PROJECT_NAME} SHARED)
target_interface(${PROJECT_NAME})
target_exports(${PROJECT_NAME} mesh_)
target_listing(${PROJECT_NAME})
target_components(${PROJECT_NAME} ${PROJECT_NAME}-objects)
