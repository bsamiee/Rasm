cmake_minimum_required(VERSION 4.5)

# --- [RUN] ------------------------------------------------------------------------------

execute_process(
    COMMAND "${CMAKE_COMMAND}" -E env DYLD_PRINT_LIBRARIES=1 "${client}"
    RESULT_VARIABLE result
    OUTPUT_VARIABLE output
    ERROR_VARIABLE loaded
)
if(NOT result STREQUAL "0")
    message(FATAL_ERROR "The client of the installed package failed (${result}):\n${output}\n${loaded}")
endif()

# --- [IMAGES] ---------------------------------------------------------------------------

string(REGEX MATCHALL "> /[^\n]+" images "${loaded}")
list(TRANSFORM images REPLACE "^> " "")
set(absent ${libraries})
list(REMOVE_ITEM absent ${images})
set(outside "")
foreach(image IN LISTS images)
    foreach(root IN LISTS roots ITEMS /usr/lib /System /Library/Apple)
        cmake_path(IS_PREFIX root "${image}" NORMALIZE inside)
        if(inside)
            break()
        endif()
    endforeach()
    if(NOT inside)
        list(APPEND outside "${image}")
    endif()
endforeach()
if(absent OR outside)
    list(JOIN absent "\n  " absent)
    list(JOIN outside "\n  " outside)
    message(FATAL_ERROR "The client loads other libraries than its package installs\nnever loaded:\n  ${absent}\nloaded from outside the package and the system:\n  ${outside}")
endif()
