project(rasm-meshes VERSION 0.1.0 DESCRIPTION "Curvature, shelter, thickness, edges, contact and drainage measured on triangle meshes" LANGUAGES C CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Eigen3 CONFIG REQUIRED GLOBAL)
find_package(embree CONFIG REQUIRED GLOBAL)
find_package(TBB CONFIG REQUIRED GLOBAL)
find_package(unordered_dense CONFIG REQUIRED GLOBAL)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(
    ${PROJECT_NAME}
    SHARED
    atlas.cpp
    curvature.cpp
    drainage.cpp
    lines.cpp
    openness.cpp
    scene.cpp
)
target_compile_features(${PROJECT_NAME} PRIVATE cxx_std_26)
target_compile_options(${PROJECT_NAME} PRIVATE "$<$<COMPILE_LANGUAGE:CXX>:-fexceptions>")
target_interface(${PROJECT_NAME})
target_exports(${PROJECT_NAME} mesh_)
target_link_libraries(
    ${PROJECT_NAME}
    PUBLIC rasm-shading
    PRIVATE rasm-outcomes Eigen3::Eigen embree TBB::tbb unordered_dense::unordered_dense
)
