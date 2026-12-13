if(NOT TARGET rasm-rhino-core)
    return()
endif()

project(rasm-rhino-document LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_rhino_subsystem(rasm-rhino-document Boost::scope)
