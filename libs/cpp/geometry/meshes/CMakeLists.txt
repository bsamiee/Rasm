project(rasm-meshes VERSION 0.1.0 DESCRIPTION "Principal curvatures of polygon meshes from vertex normals and edges" LANGUAGES C CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Eigen3 CONFIG REQUIRED GLOBAL)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} SHARED curvature.cpp)
target_compile_features(${PROJECT_NAME} PRIVATE cxx_std_26)
target_compile_options(${PROJECT_NAME} PRIVATE "$<$<COMPILE_LANGUAGE:CXX>:-fexceptions>")
target_sources(${PROJECT_NAME} PUBLIC FILE_SET HEADERS BASE_DIRS ../.. FILES curvature.h INTERFACE FILE_SET clang_module TYPE HEADERS BASE_DIRS ../.. FILES module.modulemap)
target_link_libraries(${PROJECT_NAME} PRIVATE Eigen3::Eigen)

# --- [EXPORTS] --------------------------------------------------------------------------

if(APPLE)
    target_link_options(${PROJECT_NAME} PRIVATE "LINKER:-exported_symbol,_mesh_*")
elseif(WIN32)
    target_link_options(${PROJECT_NAME} PRIVATE "LINKER:/EXPORT:mesh_principal_curvatures_estimate")
else()
    set(exports "${CMAKE_CURRENT_BINARY_DIR}/exports.map")
    file(CONFIGURE OUTPUT "${exports}" CONTENT "{ global: mesh_*; local: *; };")
    set_property(TARGET ${PROJECT_NAME} APPEND PROPERTY LINK_DEPENDS "${exports}")
    target_link_options(${PROJECT_NAME} PRIVATE "LINKER:--version-script,${exports}")
endif()
