# --- [TESTS] ----------------------------------------------------------------------------

execute_process(
    COMMAND "${CMAKE_COMMAND}" -E env DYLD_PRINT_LIBRARIES=1 "${consumer}"
    RESULT_VARIABLE result
    OUTPUT_VARIABLE output
    ERROR_VARIABLE loaded
)
if(NOT result STREQUAL "0" AND NOT result STREQUAL "${skip_code}")
    message(FATAL_ERROR "Installed consumer failed (${result}):\n${output}\n${loaded}")
endif()

foreach(name IN ITEMS librasm-denoising librasm-oidn librasm-oidn_core librasm-oidn_device_metal)
    string(FIND "${loaded}" " ${prefix}/lib/${name}.dylib\n" found)
    if(found EQUAL -1)
        message(FATAL_ERROR "Expected dyld to load ${prefix}/lib/${name}.dylib. Actual images:\n${loaded}")
    endif()
endforeach()

if(result STREQUAL "${skip_code}")
    message(NOTICE "${output}")
    cmake_language(EXIT ${skip_code})
endif()
