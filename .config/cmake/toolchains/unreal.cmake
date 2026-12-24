include_guard(GLOBAL)
cmake_policy(VERSION 4.5)

# --- [TOOLCHAIN] ------------------------------------------------------------------------

# --- [VISIBILITY_AND_RTTI]

set(CMAKE_C_FLAGS_INIT "-fvisibility-ms-compat")
set(CMAKE_CXX_FLAGS_INIT "${CMAKE_C_FLAGS_INIT} -fno-rtti")

# --- [PLATFORM_SDKS]

set(toolchain_system "${CMAKE_HOST_SYSTEM_NAME}")
if(toolchain_system STREQUAL "Darwin")
    block(SCOPE_FOR VARIABLES PROPAGATE CMAKE_OSX_DEPLOYMENT_TARGET)
        file(READ "$ENV{UNREAL_ENGINE_ROOT}/Engine/Config/Mac/Mac_SDK.json" sdk)
        string(JSON CMAKE_OSX_DEPLOYMENT_TARGET GET "${sdk}" DeploymentTarget)
        string(JSON editor ERROR_VARIABLE absent GET "${sdk}" EditorDeploymentTarget)
        if(NOT absent AND editor VERSION_LESS CMAKE_OSX_DEPLOYMENT_TARGET)
            set(CMAKE_OSX_DEPLOYMENT_TARGET "${editor}")
        endif()
    endblock()
    set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64")
    set(CMAKE_C_COMPILER /usr/bin/clang)
    set(CMAKE_CXX_COMPILER /usr/bin/clang++)
    set(CMAKE_AR /usr/bin/ar)
    set(CMAKE_RANLIB /usr/bin/ranlib)
else()
    block(SCOPE_FOR VARIABLES PROPAGATE CMAKE_SYSROOT)
        string(STRIP "$ENV{LINUX_MULTIARCH_ROOT}" root)
        if(root STREQUAL "")
            file(READ "$ENV{UNREAL_ENGINE_ROOT}/Engine/Config/Linux/Linux_SDK.json" sdk)
            string(JSON release GET "${sdk}" MainVersion)
            set(root "$ENV{UNREAL_ENGINE_ROOT}/Engine/Extras/ThirdPartyNotUE/SDKs/HostLinux/Linux_x64/${release}")
        endif()
        set(CMAKE_SYSROOT "${root}/x86_64-unknown-linux-gnu")
    endblock()
    set(CMAKE_C_COMPILER "${CMAKE_SYSROOT}/bin/clang")
    set(CMAKE_CXX_COMPILER "${CMAKE_SYSROOT}/bin/clang++")
    set(CMAKE_C_COMPILER_TARGET x86_64-unknown-linux-gnu)
    set(CMAKE_CXX_COMPILER_TARGET x86_64-unknown-linux-gnu)
    set(CMAKE_AR "${CMAKE_SYSROOT}/bin/llvm-ar")
    set(CMAKE_RANLIB "${CMAKE_SYSROOT}/bin/llvm-ranlib")
    set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)
    set(CMAKE_POSITION_INDEPENDENT_CODE ON)
    string(APPEND CMAKE_CXX_FLAGS_INIT " -fno-exceptions -nostdinc++ -isystem \"${CMAKE_SYSROOT}/include\" -isystem \"${CMAKE_SYSROOT}/include/c++/v1\"")
    set(CMAKE_CXX_STANDARD_LIBRARIES_INIT "-nostdlib++ \"${CMAKE_SYSROOT}/lib64/libc++.a\" \"${CMAKE_SYSROOT}/lib64/libc++abi.a\"")
endif()

# --- [BASE_TOOLCHAIN]

include("${CMAKE_CURRENT_LIST_DIR}/clang.cmake")
