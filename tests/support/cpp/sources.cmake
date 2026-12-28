include_guard(GLOBAL)

# --- [OPERATIONS] -----------------------------------------------------------------------

function(add_folder_executable target)
    cmake_parse_arguments(PARSE_ARGN folder "" "" "LIBRARIES")
    file(GLOB_RECURSE sources CONFIGURE_DEPENDS "*.cpp" "*.mm")
    file(GLOB_RECURSE headers CONFIGURE_DEPENDS "*.h" "*.hpp")
    list(FILTER sources EXCLUDE REGEX "/client[.][a-z]+$")
    add_executable(${target} ${sources})
    if(headers)
        string(REGEX MATCH "^.*/tests/[^/]+/cpp" root "${CMAKE_CURRENT_SOURCE_DIR}")
        target_sources(${target} PRIVATE FILE_SET HEADERS BASE_DIRS "${root}" FILES ${headers})
    endif()
    target_link_libraries(${target} PRIVATE ${folder_LIBRARIES})
    if(sources MATCHES "[.]mm(;|$)")
        set_property(TARGET ${target} PROPERTY LINKER_LANGUAGE OBJCXX)
    endif()
endfunction()
