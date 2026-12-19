cmake_minimum_required(VERSION 4.5)

project(rasm-denoising-consumer LANGUAGES C CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include(consumer)

# --- [TESTS] ----------------------------------------------------------------------------

test_consumer(rasm-denoising SYMBOLS metal_)
find_package(OpenImageDenoise CONFIG REQUIRED PATHS "${CMAKE_PREFIX_PATH}" NO_DEFAULT_PATH NO_CMAKE_FIND_ROOT_PATH)

set(runtime OpenImageDenoise::OpenImageDenoise OpenImageDenoise::OpenImageDenoise_core OpenImageDenoise::OpenImageDenoise_device_metal)
foreach(target IN LISTS runtime)
    get_target_property(configurations ${target} IMPORTED_CONFIGURATIONS)
    if(NOT configurations)
        message(FATAL_ERROR "OIDN runtime target ${target} has no installed configurations")
    endif()
    require_relocated_target("${CMAKE_PREFIX_PATH}" ${target})
endforeach()

add_executable(denoiser denoiser.mm)
target_link_libraries(denoiser PRIVATE rasm-denoising::rasm-denoising OpenImageDenoise::OpenImageDenoise)
target_frameworks(denoiser PRIVATE Metal Foundation)

add_test(
    NAME runtime
    COMMAND "${CMAKE_COMMAND}" "-Dconsumer=$<TARGET_FILE:denoiser>" "-Dprefix=${CMAKE_PREFIX_PATH}" -P "${CMAKE_CURRENT_SOURCE_DIR}/runtime.cmake"
)
set_tests_properties(runtime PROPERTIES TIMEOUT 120 ENVIRONMENT_MODIFICATION "DYLD_LIBRARY_PATH=unset:;DYLD_FALLBACK_LIBRARY_PATH=unset:;DYLD_INSERT_LIBRARIES=unset:")
