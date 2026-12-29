project(rasm-shading-tests LANGUAGES C CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_metal_suite(${PROJECT_NAME}-precise LIBRARIES rasm-parameters rasm-shading TIMEOUT 600)
add_metal_suite(${PROJECT_NAME}-fast LIBRARIES rasm-parameters rasm-shading TIMEOUT 600 OPTIONS -fmetal-math-fp32-functions=fast)
foreach(tests IN ITEMS ${PROJECT_NAME}-precise ${PROJECT_NAME}-fast)
    target_compile_options(${tests} PRIVATE "$<$<COMPILE_LANGUAGE:C>:-Wpadded>")
endforeach()
