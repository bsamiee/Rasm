if(NOT TARGET rasm-rhino-suite OR NOT TARGET rhino_sdk_cpp::OpenImageIO)
    return()
endif()

project(rasm-rhino-modeling-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_rhino_suite(
    breps_test.mm
    curves_test.mm
    deformation/cages_test.mm
    deformation/morphs_test.mm
    meshes_test.mm
    proximity_test.mm
    subds_test.mm
    surfaces_test.mm
)
target_link_libraries(${PROJECT_NAME} PRIVATE magic_enum::magic_enum rasm-rhino rhino_sdk_cpp::RhCore)
catch2_suite(${PROJECT_NAME} TIMEOUT 30)
