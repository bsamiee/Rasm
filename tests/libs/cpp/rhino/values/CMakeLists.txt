if(NOT TARGET rasm-rhino-abi OR NOT TARGET rasm-test-catch2)
    return()
endif()

project(rasm-rhino-values-tests LANGUAGES CXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-status-tests decoding_test.cpp)
target_link_libraries(rasm-rhino-status-tests PRIVATE rasm-rhino-abi magic_enum::magic_enum)
catch2_suite(rasm-rhino-status-tests)

if(CMAKE_SYSTEM_NAME STREQUAL "Darwin")
    enable_language(OBJCXX)
    add_executable(rasm-rhino-boundary-tests outcomes_test.mm retirement_test.mm)
    if(TARGET rasm-rhino-values)
        target_sources(rasm-rhino-boundary-tests PRIVATE $<TARGET_OBJECTS:rasm-rhino-values>)
    else()
        target_sources(rasm-rhino-boundary-tests PRIVATE "${CMAKE_SOURCE_DIR}/libs/cpp/rhino/values/retirement.mm")
    endif()
    set_target_properties(rasm-rhino-boundary-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
    target_link_libraries(rasm-rhino-boundary-tests PRIVATE rasm-rhino-abi magic_enum::magic_enum)
    target_link_options(rasm-rhino-boundary-tests PRIVATE "SHELL:-framework Foundation" "SHELL:-framework CoreFoundation")
    catch2_suite(rasm-rhino-boundary-tests TIMEOUT 30)
endif()

if(TARGET rasm-rhino-values AND TARGET rhino_sdk_cpp::Runtime)
    add_executable(rasm-rhino-interop-tests interop_test.mm)
    target_link_libraries(
        rasm-rhino-interop-tests
        PRIVATE rasm-rhino-abi magic_enum::magic_enum "$<COMPILE_ONLY:rhino_sdk_cpp::RhCore>" rhino_sdk_cpp::OpenNURBS rhino_sdk_cpp::Runtime
    )
    target_link_options(rasm-rhino-interop-tests PRIVATE "SHELL:-framework Foundation")
    set_target_properties(rasm-rhino-interop-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
    reuse_rhino_headers(rasm-rhino-interop-tests)
    catch2_suite(rasm-rhino-interop-tests)
endif()
