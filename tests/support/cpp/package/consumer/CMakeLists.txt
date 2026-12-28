cmake_minimum_required(VERSION 4.5)

project(consumer LANGUAGES ${languages})

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include(consumer)

# --- [TESTS] ----------------------------------------------------------------------------

test_consumer(${package} HOST_DEPENDENCIES ${host_dependencies})
test_client(${package} "${client}" FRAMEWORKS ${frameworks} LINK_OPTIONS ${runtime_options})
