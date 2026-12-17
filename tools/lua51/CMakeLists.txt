# Desktop Lua 5.1.5 interpreter for running tests and benchmarks outside the game, with the game's C_EncodingUtil decoders.
# Configure and build:
#   cmake -S tools/lua51 -B tools/lua51/build
#   cmake --build tools/lua51/build --config Release
cmake_minimum_required(VERSION 3.16)
project(lua51 LANGUAGES C)

include(FetchContent)
FetchContent_Declare(lua51_source
    URL https://www.lua.org/ftp/lua-5.1.5.tar.gz
    URL_HASH SHA256=2640fc56a795f29d28ef15e13c34a47e223960b0240e8cb0a82d9b0738695333
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE
)
FetchContent_MakeAvailable(lua51_source) # The archive has no CMakeLists.txt, so this only downloads and extracts it.

include(${CMAKE_CURRENT_SOURCE_DIR}/../zlib.cmake)

set(LUA_SRC ${lua51_source_SOURCE_DIR}/src)
set(LUA_CORE
    lapi.c lcode.c ldebug.c ldo.c ldump.c lfunc.c lgc.c llex.c lmem.c lobject.c lopcodes.c
    lparser.c lstate.c lstring.c ltable.c ltm.c lundump.c lvm.c lzio.c
    lauxlib.c lbaselib.c ldblib.c liolib.c lmathlib.c loslib.c ltablib.c lstrlib.c loadlib.c linit.c
)
list(TRANSFORM LUA_CORE PREPEND ${LUA_SRC}/)

add_executable(lua51 ${LUA_CORE} ${LUA_SRC}/lua.c encoding_util.c)
set_source_files_properties(${LUA_SRC}/lua.c PROPERTIES COMPILE_DEFINITIONS luaL_openlibs=OpenLibrariesWithEncoding)
target_link_libraries(lua51 PRIVATE zlib_static)
target_include_directories(lua51 PRIVATE ${LUA_SRC})
if(MSVC)
    target_compile_definitions(lua51 PRIVATE _CRT_SECURE_NO_WARNINGS)
endif()
set_target_properties(lua51 PROPERTIES RUNTIME_OUTPUT_DIRECTORY ${CMAKE_SOURCE_DIR}/bin
    RUNTIME_OUTPUT_DIRECTORY_RELEASE ${CMAKE_SOURCE_DIR}/bin)
