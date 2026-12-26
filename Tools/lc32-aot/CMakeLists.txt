# SPDX-License-Identifier: Apache-2.0
cmake_minimum_required(VERSION 3.16)
project(lc32-aot LANGUAGES CXX C)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

set(LC32_DYNARMIC_SRC "" CACHE PATH "Path to patched Dynarmic source tree")
if (NOT LC32_DYNARMIC_SRC OR NOT EXISTS "${LC32_DYNARMIC_SRC}/CMakeLists.txt")
    message(FATAL_ERROR "Set -DLC32_DYNARMIC_SRC=<path-to-patched-dynarmic>")
endif()

set(DYNARMIC_FRONTENDS "A32" CACHE STRING "" FORCE)
set(DYNARMIC_USE_BUNDLED_EXTERNALS ON CACHE BOOL "" FORCE)
set(DYNARMIC_TESTS OFF CACHE BOOL "" FORCE)
set(DYNARMIC_USE_LLVM OFF CACHE BOOL "" FORCE)
set(BUILD_TESTING OFF CACHE BOOL "" FORCE)

add_subdirectory("${LC32_DYNARMIC_SRC}" "${CMAKE_CURRENT_BINARY_DIR}/dynarmic")

add_executable(lc32-aot
    main.cpp
    MachOLoader.cpp
    AotEmitter.cpp
)

target_include_directories(lc32-aot PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}"
    "${CMAKE_CURRENT_SOURCE_DIR}/../../include"
    "${LC32_DYNARMIC_SRC}/src"
)

target_link_libraries(lc32-aot PRIVATE dynarmic)

if (CMAKE_CXX_COMPILER_ID MATCHES "Clang|GNU")
    target_compile_options(lc32-aot PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
