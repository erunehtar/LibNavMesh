cmake_minimum_required(VERSION 3.16)
project(navmesh_compile LANGUAGES C CXX)

include(${CMAKE_CURRENT_SOURCE_DIR}/../zlib.cmake)

add_executable(navmesh_compile navmesh_compile.cpp)
target_compile_features(navmesh_compile PRIVATE cxx_std_20)
target_link_libraries(navmesh_compile PRIVATE zlib_static)

if(MSVC)
    target_compile_options(navmesh_compile PRIVATE /W4 /permissive-)
else()
    target_compile_options(navmesh_compile PRIVATE -Wall -Wextra -Wpedantic)
endif()
