# --- [HEADERS] --------------------------------------------------------------------------

file(REAL_PATH "${interface_root}" root)
if(NOT DEFINED interface_include)
    set(interface_include "${root}")
endif()
find_program(clang clang REQUIRED)
set(deployment "$ENV{MACOSX_DEPLOYMENT_TARGET}")
list(TRANSFORM deployment PREPEND "-mmacosx-version-min=")
list(TRANSFORM interface_include PREPEND "-I")
list(TRANSFORM interface_headers PREPEND "-include;" OUTPUT_VARIABLE included)
list(GET interface_headers 0 source)
execute_process(
    COMMAND "${clang}" ${deployment} -MM -MG -MT interface -w -x c -nostdlibinc ${interface_include} ${included} "${source}"
    OUTPUT_VARIABLE rule
    COMMAND_ERROR_IS_FATAL ANY
)
string(REGEX REPLACE "^interface:|\\\\\n" " " rule "${rule}")
string(REGEX REPLACE "\\\\([^ #])" "/\\1" rule "${rule}")
separate_arguments(reached UNIX_COMMAND "${rule}")
list(FILTER reached INCLUDE REGEX "^(/|[A-Za-z]:)")
set(headers "")
foreach(header IN LISTS reached)
    file(REAL_PATH "${header}" header)
    cmake_path(IS_PREFIX root "${header}" owned)
    if(owned)
        list(APPEND headers "${header}")
    endif()
endforeach()
if(NOT headers)
    message(FATAL_ERROR "${clang} names no header under ${root} among those ${interface_headers} reach, so no digest can stand for them:\n${rule}")
endif()
list(REMOVE_DUPLICATES headers)
list(SORT headers)

# --- [DIGEST] ---------------------------------------------------------------------------

set(manifest "")
foreach(header IN LISTS headers)
    cmake_path(RELATIVE_PATH header BASE_DIRECTORY "${root}" OUTPUT_VARIABLE relative)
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

# --- [OUTPUT] ---------------------------------------------------------------------------

list(JOIN headers "\n" header_lines)
foreach(output content IN ZIP_LISTS interface_output interface_content)
    string(REPLACE "\\n" "\n" content "${content}")
    file(CONFIGURE OUTPUT "${output}" CONTENT "${content}\n" @ONLY)
endforeach()
if(DEFINED interface_depfile)
    list(GET interface_output 0 output)
    list(TRANSFORM headers REPLACE " " "\\\\ ")
    list(JOIN headers " " dependencies)
    file(WRITE "${interface_depfile}" "${output}: ${dependencies}\n")
endif()
if(NOT DEFINED interface_output)
    execute_process(COMMAND "${CMAKE_COMMAND}" -E echo "${digest}" COMMAND_ERROR_IS_FATAL ANY)
endif()
