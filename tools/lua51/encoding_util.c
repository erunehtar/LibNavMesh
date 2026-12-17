/* Desktop stand-in for the parts of WoW's C_EncodingUtil that LibNavMesh uses, added to the interpreter's standard libraries. */
#include <stdlib.h>

#include "lauxlib.h"
#include "lua.h"
#include "lualib.h"
#include "zlib.h"

#define METHOD_ZLIB 1 /* Enum.CompressionMethod.Zlib */

static int Base64Value(unsigned char character)
{
    if (character >= 'A' && character <= 'Z') return character - 'A';
    if (character >= 'a' && character <= 'z') return character - 'a' + 26;
    if (character >= '0' && character <= '9') return character - '0' + 52;
    if (character == '+') return 62;
    if (character == '/') return 63;
    return -1;
}

/* DecodeBase64(source): the decoded string, or nil when the source is not padded standard Base64. */
static int DecodeBase64(lua_State* L)
{
    size_t length, i;
    const unsigned char* source = (const unsigned char*)luaL_checklstring(L, 1, &length);
    unsigned long bits = 0;
    int bitCount = 0;
    size_t padding = 0;
    luaL_Buffer buffer;

    while (padding < 2 && padding < length && source[length - 1 - padding] == '=')
    {
        ++padding;
    }
    if (length % 4 != 0)
    {
        lua_pushnil(L);
        return 1;
    }
    luaL_buffinit(L, &buffer);
    for (i = 0; i < length - padding; ++i)
    {
        const int value = Base64Value(source[i]);
        if (value < 0)
        {
            lua_settop(L, 1);
            lua_pushnil(L);
            return 1;
        }
        bits = (bits << 6 | (unsigned long)value) & 0xFFFFFFUL;
        bitCount += 6;
        if (bitCount >= 8)
        {
            bitCount -= 8;
            luaL_addchar(&buffer, (char)(bits >> bitCount & 0xFF));
        }
    }
    luaL_pushresult(&buffer);
    return 1;
}

/* DecompressString(source, method): the decompressed string, or nil when the source is corrupt. Only zlib is supported. */
static int DecompressString(lua_State* L)
{
    size_t length;
    const char* source = luaL_checklstring(L, 1, &length);
    uLongf capacity = (uLongf)length * 4 + 64;

    luaL_argcheck(L, luaL_optinteger(L, 2, 0) == METHOD_ZLIB, 2, "only the zlib method is supported");
    for (;;)
    {
        uLongf size = capacity;
        Bytef* output = (Bytef*)malloc(capacity);
        int status;
        if (output == NULL)
        {
            return luaL_error(L, "not enough memory");
        }
        status = uncompress(output, &size, (const Bytef*)source, (uLong)length);
        if (status == Z_OK)
        {
            lua_pushlstring(L, (const char*)output, size);
        }
        free(output);
        if (status == Z_OK)
        {
            return 1;
        }
        /* Deflate expands at most about 1,032 times, so a larger buffer cannot help beyond that. */
        if (status != Z_BUF_ERROR || capacity / 1100 > length)
        {
            lua_pushnil(L);
            return 1;
        }
        capacity *= 2;
    }
}

/* Called by lua.c in place of luaL_openlibs. */
void OpenLibrariesWithEncoding(lua_State* L)
{
    static const luaL_Reg functions[] = {
        { "DecodeBase64", DecodeBase64 },
        { "DecompressString", DecompressString },
        { NULL, NULL },
    };
    luaL_openlibs(L);
    luaL_register(L, "C_EncodingUtil", functions);
    lua_pop(L, 1);
}
