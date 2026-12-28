if(NOT TARGET cavalier-contours::cavalier-contours)
    add_library(cavalier-contours::cavalier-contours INTERFACE IMPORTED)
    set_target_properties(cavalier-contours::cavalier-contours PROPERTIES INTERFACE_INCLUDE_DIRECTORIES "${CMAKE_CURRENT_LIST_DIR}/../../include")
endif()
