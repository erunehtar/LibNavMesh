cmake_minimum_required(VERSION 3.16)
project(navmesh_compile LANGUAGES CXX)

add_executable(navmesh_compile navmesh_compile.cpp)
target_compile_features(navmesh_compile PRIVATE cxx_std_17)

if(MSVC)
    target_compile_options(navmesh_compile PRIVATE /W4 /permissive-)
else()
    target_compile_options(navmesh_compile PRIVATE -Wall -Wextra -Wpedantic)
endif()
