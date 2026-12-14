# --- [TESTS] ----------------------------------------------------------------------------

execute_process(
    COMMAND "${CMAKE_COMMAND}" -E env DYLD_PRINT_LIBRARIES=1 "${consumer}"
    RESULT_VARIABLE result
    OUTPUT_VARIABLE output
    ERROR_VARIABLE loaded
)
if(NOT result STREQUAL "0")
    message(FATAL_ERROR "Installed consumer failed (${result}):\n${output}\n${loaded}")
endif()

foreach(name IN ITEMS librasm-denoising liboidn-metal liboidn-metal_core liboidn-metal_device_metal)
    string(FIND "${loaded}" " ${prefix}/lib/${name}.dylib\n" found)
    if(found EQUAL -1)
        message(FATAL_ERROR "Expected dyld to load ${prefix}/lib/${name}.dylib. Actual images:\n${loaded}")
    endif()
endforeach()
