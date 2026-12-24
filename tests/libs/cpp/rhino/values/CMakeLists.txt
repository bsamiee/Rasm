project(rasm-rhino-values-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

# --- [BOUNDARY]

add_executable(rasm-rhino-boundary-tests boundary_test.mm callbacks_test.mm)
target_sources(rasm-rhino-boundary-tests PRIVATE "$<LIST:FILTER,$<TARGET_OBJECTS:rasm-rhino-values>,INCLUDE,callbacks>")
set_target_properties(rasm-rhino-boundary-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
target_link_libraries(rasm-rhino-boundary-tests PRIVATE rasm-rhino-abi magic_enum::magic_enum)
target_frameworks(rasm-rhino-boundary-tests PRIVATE Foundation CoreFoundation)
catch2_suite(rasm-rhino-boundary-tests TIMEOUT 30)

# --- [VALUES]

add_executable(rasm-rhino-values-tests values_test.mm)
target_link_libraries(
    rasm-rhino-values-tests
    PRIVATE rasm-rhino-abi magic_enum::magic_enum "$<COMPILE_ONLY:rhino_sdk_cpp::RhCore>" rhino_sdk_cpp::OpenNURBS rhino_sdk_cpp::Runtime
)
target_frameworks(rasm-rhino-values-tests PRIVATE Foundation)
set_target_properties(rasm-rhino-values-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
reuse_rhino_headers(rasm-rhino-values-tests)
catch2_suite(rasm-rhino-values-tests)
