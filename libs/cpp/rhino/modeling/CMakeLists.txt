if(NOT TARGET rasm-rhino-values)
    return()
endif()

project(rasm-rhino-modeling LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_rhino_subsystem(rasm-rhino-modeling Boost::scope)
