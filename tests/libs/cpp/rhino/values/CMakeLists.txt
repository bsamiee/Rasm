project(rasm-rhino-values-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_executable(${PROJECT_NAME} arguments_test.mm boundary_test.mm callbacks_test.mm values_test.mm)
target_sources(${PROJECT_NAME} PRIVATE "$<LIST:FILTER,$<TARGET_OBJECTS:rasm-rhino-values>,INCLUDE,callbacks>")
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-rhino-abi "$<COMPILE_ONLY:rhino_sdk_cpp::RhCore>" rhino_sdk_cpp::OpenNURBS rhino_sdk_cpp::Runtime)
target_frameworks(${PROJECT_NAME} PRIVATE CoreFoundation Foundation)
set_target_properties(${PROJECT_NAME} PROPERTIES LINKER_LANGUAGE OBJCXX)
reuse_rhino_headers(${PROJECT_NAME})
discover_cases(${PROJECT_NAME})
