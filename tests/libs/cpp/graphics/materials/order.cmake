foreach(case IN LISTS rasm-material-shaders-tests_TESTS)
    set(order FIXTURES_REQUIRED ending RESOURCE_LOCK gpu)
    if(case MATCHES "every material ends")
        set(order
            FIXTURES_SETUP
            ending
            FIXTURES_REQUIRED
            refusing
            RESOURCE_LOCK
            gpu
        )
    elseif(case MATCHES "opens none|listed once|forms no program")
        set(order FIXTURES_SETUP refusing)
    endif()
    set_tests_properties("${case}" PROPERTIES ${order})
endforeach()
