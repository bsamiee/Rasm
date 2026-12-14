foreach(language IN ITEMS C CXX OBJC OBJCXX)
    set(CMAKE_${language}_LINK_OPTIONS_WARNING_AS_ERROR "LINKER:-fatal_warnings")
endforeach()
