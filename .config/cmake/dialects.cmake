# --- [LANGUAGE_MODES] -------------------------------------------------------------------

foreach(language IN ITEMS C OBJC)
    if(CMAKE_${language}_COMPILER_VERSION VERSION_GREATER_EQUAL 19)
        set(CMAKE_${language}23_STANDARD_COMPILE_OPTION -std=c2y)
    endif()
    if(CMAKE_${language}XX_COMPILER_VERSION VERSION_GREATER_EQUAL 23)
        set(CMAKE_${language}XX26_STANDARD_COMPILE_OPTION -std=c++2d)
    endif()
endforeach()

foreach(language IN ITEMS C CXX OBJC OBJCXX)
    set(CMAKE_${language}_STANDARD_REQUIRED ON)
    set(CMAKE_${language}_EXTENSIONS OFF)
endforeach()
