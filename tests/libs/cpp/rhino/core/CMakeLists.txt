if(NOT TARGET rasm-rhino-abi OR NOT TARGET rasm-test-catch2-main)
    return()
endif()

project(rasm-rhino-core-tests LANGUAGES CXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-status-tests status_decoding_test.cpp)
target_link_libraries(rasm-rhino-status-tests PRIVATE rasm-rhino-abi rasm-test-catch2-main magic_enum::magic_enum)
rasm_test(rasm-rhino-status-tests)

if(CMAKE_SYSTEM_NAME STREQUAL "Darwin")
    enable_language(OBJCXX)
    add_executable(rasm-rhino-boundary-tests boundary_callbacks_test.mm)
    if(TARGET rasm-rhino-core)
        target_sources(rasm-rhino-boundary-tests PRIVATE $<TARGET_OBJECTS:rasm-rhino-core>)
    else()
        target_sources(rasm-rhino-boundary-tests PRIVATE "${CMAKE_SOURCE_DIR}/libs/cpp/rhino/core/main_thread.mm")
    endif()
    set_target_properties(rasm-rhino-boundary-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
    target_link_libraries(rasm-rhino-boundary-tests PRIVATE rasm-rhino-abi rasm-test-catch2-main magic_enum::magic_enum)
    target_link_options(rasm-rhino-boundary-tests PRIVATE "SHELL:-framework Foundation" "SHELL:-framework CoreFoundation")
    rasm_test(rasm-rhino-boundary-tests TIMEOUT 30)
endif()

if(TARGET rasm-rhino-core AND TARGET rhino_sdk_cpp::Runtime)
    add_executable(rasm-rhino-interop-tests interop_test.mm)
    target_link_libraries(
        rasm-rhino-interop-tests
        PRIVATE rasm-rhino-abi rasm-test-catch2-main magic_enum::magic_enum "$<COMPILE_ONLY:rhino_sdk_cpp::RhCore>" rhino_sdk_cpp::OpenNURBS rhino_sdk_cpp::Runtime
    )
    target_link_options(rasm-rhino-interop-tests PRIVATE "SHELL:-framework Foundation")
    set_target_properties(rasm-rhino-interop-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
    target_precompile_headers(rasm-rhino-interop-tests REUSE_FROM rasm-rhino-core)
    rasm_test(rasm-rhino-interop-tests)
endif()
