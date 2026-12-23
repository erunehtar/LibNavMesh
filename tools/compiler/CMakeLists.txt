cmake_minimum_required(VERSION 3.16)
project(navmesh_compile LANGUAGES C CXX)

include(${CMAKE_CURRENT_SOURCE_DIR}/../zlib.cmake)

# mimalloc as a static library; navmesh_compile.cpp routes new and delete to it through mimalloc-new-delete.h. malloc stays the
# CRT's: a static library cannot replace it on Windows.
include(FetchContent)
FetchContent_Declare(mimalloc_source
    URL https://github.com/microsoft/mimalloc/archive/refs/tags/v3.7.3.tar.gz
    URL_HASH SHA256=c588f4c202a6e009258125f163b4964a435aa2c9abc0f158de2a7c8d2682e684
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE
)
set(MI_OVERRIDE OFF CACHE BOOL "" FORCE)
set(MI_BUILD_SHARED OFF CACHE BOOL "" FORCE)
set(MI_BUILD_OBJECT OFF CACHE BOOL "" FORCE)
set(MI_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(MI_STATS OFF CACHE STRING "" FORCE) # Statistics and sampled profiling are on by default and cost time on every allocation.
set(MI_PROFILE OFF CACHE STRING "" FORCE)
FetchContent_MakeAvailable(mimalloc_source)

add_executable(navmesh_compile navmesh_compile.cpp)
target_compile_features(navmesh_compile PRIVATE cxx_std_20)
target_link_libraries(navmesh_compile PRIVATE zlib_static mimalloc-static)

if(MSVC)
    target_compile_options(navmesh_compile PRIVATE /W4 /permissive-)
else()
    target_compile_options(navmesh_compile PRIVATE -Wall -Wextra -Wpedantic)
endif()
