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

# zstd as a static library from its sources, for the tile cache; its own CMakeLists.txt also builds programs and a shared
# library. The assembly decoder is skipped: MSVC cannot build it.
FetchContent_Declare(zstd_source
    URL https://github.com/meta/zstd/releases/download/v1.6.0/zstd-1.6.0.tar.gz
    URL_HASH SHA256=2ba599ae2a257976278e7e71e998433a387bfd18aa7b78678229fd5d84f5e9b8
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE
    SOURCE_SUBDIR none
)
FetchContent_MakeAvailable(zstd_source)
file(GLOB ZSTD_FILES ${zstd_source_SOURCE_DIR}/lib/common/*.c ${zstd_source_SOURCE_DIR}/lib/compress/*.c ${zstd_source_SOURCE_DIR}/lib/decompress/*.c)
add_library(zstd_static STATIC ${ZSTD_FILES})
target_include_directories(zstd_static PUBLIC ${zstd_source_SOURCE_DIR}/lib)
target_compile_definitions(zstd_static PRIVATE ZSTD_DISABLE_ASM=1)

add_executable(navmesh_compile navmesh_compile.cpp)
target_compile_features(navmesh_compile PRIVATE cxx_std_20)
target_link_libraries(navmesh_compile PRIVATE zlib_static mimalloc-static zstd_static)

if(MSVC)
    target_compile_options(navmesh_compile PRIVATE /W4 /permissive-)
else()
    target_compile_options(navmesh_compile PRIVATE -Wall -Wextra -Wpedantic)
endif()
