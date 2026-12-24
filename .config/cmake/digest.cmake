# --- [ENTRY_POINTS] ---------------------------------------------------------------------

set(headers "")
foreach(header IN LISTS interface_headers)
    file(REAL_PATH "${header}" header)
    list(APPEND headers "${header}")
endforeach()
list(SORT headers)

set(manifest "")
foreach(header IN LISTS headers)
    set(relative "")
    foreach(base IN LISTS interface_root)
        file(REAL_PATH "${base}" base)
        cmake_path(IS_PREFIX base "${header}" contained)
        if(contained)
            cmake_path(RELATIVE_PATH header BASE_DIRECTORY "${base}" OUTPUT_VARIABLE relative)
            break()
        endif()
    endforeach()
    if(NOT relative)
        message(FATAL_ERROR "Interface header ${header} sits under no base directory of ${interface_root}")
    endif()
    file(READ "${header}" declarations)
    string(REPLACE "\r\n" "\n" declarations "${declarations}")
    string(REPLACE "\r" "\n" declarations "${declarations}")
    string(REPLACE "\\\n" "" declarations "${declarations}")
    string(
        REGEX REPLACE "(\"([^\"\\\n]|\\\\.)*\"|'([^'\\\n]|\\\\.)*')([ \t]|//[^\n]*|/\\*[^*]*\\*+([^/*][^*]*\\*+)*/)*|([ \t]|//[^\n]*|/\\*[^*]*\\*+([^/*][^*]*\\*+)*/)+"
        "\\1 "
        declarations
        "${declarations}"
    )
    string(REGEX REPLACE "( ?\n ?)+" "\n" declarations "${declarations}")
    string(STRIP "${declarations}" declarations)
    string(SHA256 hash "${declarations}")
    string(APPEND manifest "${hash}  ${relative}\n")
endforeach()
string(SHA256 digest "${manifest}")
string(SUBSTRING "${digest}" 0 16 digest)

foreach(output content IN ZIP_LISTS interface_output interface_content)
    string(REPLACE "\\n" "\n" content "${content}")
    file(CONFIGURE OUTPUT "${output}" CONTENT "${content}\n" @ONLY)
endforeach()
if(NOT DEFINED interface_output)
    execute_process(COMMAND "${CMAKE_COMMAND}" -E echo "${digest}" COMMAND_ERROR_IS_FATAL ANY)
endif()
