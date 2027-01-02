if(NOT TARGET exprtk::exprtk)
    add_library(exprtk::exprtk INTERFACE IMPORTED)
    set_target_properties(exprtk::exprtk PROPERTIES INTERFACE_INCLUDE_DIRECTORIES "${CMAKE_CURRENT_LIST_DIR}/../../include")
endif()
