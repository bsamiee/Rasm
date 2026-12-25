project(rasm-scheduling-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_executable(rasm-scheduling-tests schedule_test.mm)
target_link_libraries(rasm-scheduling-tests PRIVATE rasm-scheduling rasm-test-metal)
catch2_suite(rasm-scheduling-tests TIMEOUT 30)
