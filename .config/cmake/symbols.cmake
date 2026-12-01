cmake_policy(VERSION 4.5)

# --- [SYMBOLS] --------------------------------------------------------------------------

file(STRINGS "${CPACK_DEBUG_SYMBOLS}" bundles)
list(GET CPACK_PACKAGE_FILES 0 package)
cmake_path(GET package PARENT_PATH folder)
foreach(bundle IN LISTS bundles)
    cmake_path(GET bundle PARENT_PATH parent)
    cmake_path(GET bundle FILENAME name)
    execute_process(
        COMMAND "${CMAKE_COMMAND}" -E tar cfJ "${folder}/${name}.tar.xz" "${name}"
        WORKING_DIRECTORY "${parent}"
        COMMAND_ERROR_IS_FATAL ANY
    )
endforeach()
