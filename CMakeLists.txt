cmake_minimum_required(VERSION 4.5)

project(rasm LANGUAGES CXX)

# --- [POLICY] ---------------------------------------------------------------------------

set(CMAKE_COMPILE_WARNING_AS_ERROR ON)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_LINK_LIBRARIES_ONLY_TARGETS ON)
set(CMAKE_VISIBILITY_INLINES_HIDDEN ON)

# --- [COMPILE_OPTIONS] ------------------------------------------------------------------

add_compile_options(
    -Wall
    -Wextra
    -Wpedantic
    -Wshadow-all
    -Wconversion
    -Wdouble-promotion
    -Wold-style-cast
    -Wcast-align
    -Wcast-qual
    -Wnon-virtual-dtor
    -Wnull-dereference
    -Wformat=2
    -Wimplicit-fallthrough
    -Wthread-safety
    -Wextra-semi
    -Wcomma
    -Wundef
    -Wcovered-switch-default
    -Wswitch-enum
    -Wmissing-noreturn
    -Wmissing-prototypes
    -Wmissing-variable-declarations
    -Wunused-member-function
    -Wunused-template
    -Wunreachable-code-aggressive
    -Wloop-analysis
    -Wsuggest-override
    -Winconsistent-missing-destructor-override
    -Wdeprecated
    -Wexit-time-destructors
    -Wglobal-constructors
    -Wcast-function-type-strict
    -Wassign-enum
    -Wnullable-to-nonnull-conversion
    -Wunsafe-buffer-usage
    -Wfunction-effects
    -Wperf-constraint-implies-noexcept
    "$<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc;-Warc-repeated-use-of-weak;-Wobjc-missing-super-calls;-Wimplicit-retain-self;-Wexplicit-ownership-type;-Wstrict-selector-match;-Wundeclared-selector;-Wcompletion-handler>"
)

# --- [LINK_OPTIONS] ---------------------------------------------------------------------

add_link_options("$<$<AND:$<PLATFORM_ID:Darwin>,$<STREQUAL:$<TARGET_PROPERTY:TYPE>,SHARED_LIBRARY>>:LINKER:-exported_symbol,_rasm_*>")

# --- [PACKAGING] ------------------------------------------------------------------------

list(APPEND CMAKE_MODULE_PATH "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake")
set(CMAKE_PROJECT_INCLUDE "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake/package.cmake")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ".config/cmake/triplets/${VCPKG_TARGET_TRIPLET}.cmake" ".config/cmake/triplets/${VCPKG_HOST_TRIPLET}.cmake")

# --- [MEMBERS] --------------------------------------------------------------------------

option(BUILD_TESTING "Whether the test project of each package builds" ON)
file(GLOB manifests CONFIGURE_DEPENDS RELATIVE "${CMAKE_CURRENT_SOURCE_DIR}" "libs/cpp/*/*/CMakeLists.txt" "libs/cpp/rhino/*/*/CMakeLists.txt")
if(CMAKE_DISABLE_FIND_PACKAGE_macos_sdk)
    list(FILTER manifests EXCLUDE REGEX "^libs/cpp/macos/")
endif()
if(CMAKE_DISABLE_FIND_PACKAGE_rhino_sdk_cpp)
    list(FILTER manifests EXCLUDE REGEX "^libs/cpp/rhino/")
endif()
if(BUILD_TESTING)
    enable_testing()
    set(CMAKE_CATCH_DISCOVER_TESTS_DISCOVERY_MODE PRE_TEST)
    include(.config/cmake/tests.cmake)
    file(GLOB suites CONFIGURE_DEPENDS RELATIVE "${CMAKE_CURRENT_SOURCE_DIR}" "tests/libs/cpp/*/*/CMakeLists.txt")
endif()
foreach(manifest IN LISTS manifests suites)
    cmake_path(GET manifest PARENT_PATH member)
    add_subdirectory("${member}")
endforeach()
