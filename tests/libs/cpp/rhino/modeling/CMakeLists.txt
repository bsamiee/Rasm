if(NOT TARGET rasm-rhino OR NOT TARGET rasm-test-catch2 OR NOT TARGET rhino_sdk_cpp::OpenImageIO)
    return()
endif()

project(rasm-rhino-modeling-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(
    rasm-rhino-modeling-tests
    breps_test.mm
    curves_test.mm
    deformation/cages_test.mm
    deformation/morphs_test.mm
    meshes_test.mm
    proximity_test.mm
    subds_test.mm
    surfaces_test.mm
)
target_link_libraries(
    rasm-rhino-modeling-tests
    PRIVATE magic_enum::magic_enum rasm-rhino-suite rasm-rhino rhino_sdk_cpp::RhCore rhino_sdk_cpp::OpenImageIO
)
set_target_properties(rasm-rhino-modeling-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
reuse_rhino_headers(rasm-rhino-modeling-tests)
catch2_suite(rasm-rhino-modeling-tests TIMEOUT 30)
