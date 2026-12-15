cmake_minimum_required(VERSION 4.5)

project(rasm-denoising-consumer LANGUAGES C CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include(consumer)
find_library(metal_framework Metal REQUIRED)
find_library(foundation_framework Foundation REQUIRED)

# --- [TESTS] ----------------------------------------------------------------------------

test_consumer(rasm-denoising SYMBOLS rasm_metal_)

set(runtime OpenImageDenoise::OpenImageDenoise OpenImageDenoise::OpenImageDenoise_core OpenImageDenoise::OpenImageDenoise_device_metal)
foreach(target IN LISTS runtime)
    get_target_property(configurations ${target} IMPORTED_CONFIGURATIONS)
    if(NOT configurations)
        message(FATAL_ERROR "OIDN runtime target ${target} has no installed configurations")
    endif()
    foreach(configuration IN LISTS configurations)
        get_target_property(location ${target} IMPORTED_LOCATION_${configuration})
        cmake_path(IS_PREFIX CMAKE_PREFIX_PATH "${location}" NORMALIZE installed)
        if(NOT installed)
            message(FATAL_ERROR "OIDN runtime target ${target} (${configuration}) did not resolve inside the relocated prefix: ${location}")
        endif()
    endforeach()
endforeach()

add_executable(denoiser denoiser.mm)
target_link_libraries(denoiser PRIVATE rasm-denoising::rasm-denoising OpenImageDenoise::OpenImageDenoise "${metal_framework}" "${foundation_framework}")
target_compile_options(denoiser PRIVATE -fobjc-arc)

add_test(
    NAME runtime
    COMMAND "${CMAKE_COMMAND}" "-Dconsumer=$<TARGET_FILE:denoiser>" "-Dprefix=${CMAKE_PREFIX_PATH}" -P "${CMAKE_CURRENT_SOURCE_DIR}/runtime.cmake"
)
set_tests_properties(runtime PROPERTIES TIMEOUT 120 ENVIRONMENT_MODIFICATION "DYLD_LIBRARY_PATH=unset:;DYLD_FALLBACK_LIBRARY_PATH=unset:;DYLD_INSERT_LIBRARIES=unset:")
