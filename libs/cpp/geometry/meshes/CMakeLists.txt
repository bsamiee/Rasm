project(rasm-meshes VERSION 0.1.0 DESCRIPTION "Principal curvatures of polygon meshes from vertex normals and edges" LANGUAGES C CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Eigen3 CONFIG REQUIRED GLOBAL)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} SHARED curvature.cpp)
target_compile_features(${PROJECT_NAME} PRIVATE cxx_std_26)
target_compile_options(${PROJECT_NAME} PRIVATE "$<$<COMPILE_LANGUAGE:CXX>:-fexceptions>")
target_interface(${PROJECT_NAME})
target_exports(${PROJECT_NAME} mesh_)
target_link_libraries(${PROJECT_NAME} PRIVATE Eigen3::Eigen)
