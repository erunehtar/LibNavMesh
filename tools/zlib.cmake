# Static library zlib_static from the official zlib source, shared by the compiler and the desktop Lua interpreter.
include(FetchContent)
FetchContent_Declare(zlib_source
    URL https://github.com/madler/zlib/releases/download/v1.3.1/zlib-1.3.1.tar.gz
    URL_HASH SHA256=9a93b2b7dfdac77ceba5a558a580e74667dd6fede4585b91eefb60f03b72df23
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE
    SOURCE_SUBDIR none # Skip zlib's own CMakeLists.txt, which adds targets and renames a header.
)
FetchContent_MakeAvailable(zlib_source)

set(ZLIB_FILES adler32.c compress.c crc32.c deflate.c inffast.c inflate.c inftrees.c trees.c uncompr.c zutil.c)
list(TRANSFORM ZLIB_FILES PREPEND ${zlib_source_SOURCE_DIR}/)
add_library(zlib_static STATIC ${ZLIB_FILES})
target_include_directories(zlib_static PUBLIC ${zlib_source_SOURCE_DIR})
