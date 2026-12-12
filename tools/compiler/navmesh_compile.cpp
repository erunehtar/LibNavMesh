#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <limits>
#include <map>
#include <mutex>
#include <queue>
#include <regex>
#include <unordered_map>
#include <sstream>
#include <stdexcept>
#include <string>
#include <thread>
#include <tuple>
#include <vector>

namespace {

namespace fs = std::filesystem;

constexpr int kGridSide = 257;
constexpr int kCellsPerAxis = 128;
constexpr int kTriangleTypeCount = 4;
constexpr int kTrianglesPerType = kCellsPerAxis * kCellsPerAxis;
constexpr int kTriangleSlotCount = kTriangleTypeCount * kTrianglesPerType;
constexpr int kHeightSampleCount = 33025;
constexpr int kHeightByteCount = kHeightSampleCount * 2;
constexpr double kTileSize = 533.3333333333333;
constexpr double kGridStep = kTileSize / 256.0;
constexpr double kGridTolerance = 0.01;
constexpr double kDuplicateHeightTolerance = 0.01;
constexpr double kAdaptiveSlopeMargin = 1.0 - 1e-9;
constexpr int kAdaptiveMaxLevel = 7;
constexpr std::uint16_t kMissingHeight = 65535; // Quantized height of an absent sample; heights are internal to the compiler.

// Generated data schema; the runtime's TILE_SCHEMA_VERSION must match.
constexpr int kSchemaVersion = 1;

// Cell map: one uint16 per aligned 2-by-2 group of cells, row-major. Values 1 to 7 are the level of the merged leaf covering
// the group; kCellMapEmpty marks a fine group whose sixteen triangles are all absent; a value from kCellMapFineBase up is
// kCellMapFineBase plus the index of the group's record in the fine triangle data.
constexpr int kGroupsPerAxis = kCellsPerAxis / 2;
constexpr int kGroupCount = kGroupsPerAxis * kGroupsPerAxis;
constexpr unsigned int kCellMapEmpty = 0;
constexpr unsigned int kCellMapFineBase = 8;
constexpr int kFineRecordTriangles = 16; // Four cells of four triangles; triangle (cellZ % 2 * 2 + cellX % 2) * 4 + type.

// Fine triangle codes, uint16 each. Codes 2 to 63 are reserved for later terrain classes, such as liquids.
constexpr std::uint16_t kTriangleAbsent = 0; // No source triangle, or a missing height.
constexpr std::uint16_t kTriangleWalkable = 1; // Present and not steep.
constexpr unsigned int kTriangleSteepBase = 64; // Steep; the code minus this is the uphill direction (see EncodeSteepDirection).
constexpr int kSteepHalfSide = 8184; // Direction steps per half side of the unit square.
constexpr int kSteepSide = kSteepHalfSide * 2; // Direction steps per side of the unit square.

using Point2 = std::pair<int, int>;
using FaceShape = std::array<Point2, 3>;
using EdgeKey = std::array<int, 4>;

struct Vec3
{
    double x;
    double y;
    double z;
};

struct Face
{
    std::array<std::size_t, 3> indices;
};

struct Pattern
{
    FaceShape points;
    double centerX;
    double centerZ;
};

struct EdgeOwner
{
    int type;
    int cellX;
    int cellZ;
    int edgeIndex;
};

struct HeightSample
{
    double sum = 0.0;
    int count = 0;
};

struct Options
{
    fs::path input;
    fs::path output;
    fs::path mapInput;
    fs::path mapOutput;
    fs::path sourceOutput;
    int mapID = -1;
    std::string sourceProduct;
    std::string sourceBuild;
};

const std::array<Pattern, kTriangleTypeCount> kPatterns = {{
    {{Point2{0, 1}, Point2{1, 0}, Point2{1, 2}}, 5.0 / 3.0, 1.0},
    {{Point2{0, 1}, Point2{1, 0}, Point2{2, 1}}, 1.0, 5.0 / 3.0},
    {{Point2{0, 0}, Point2{0, 2}, Point2{1, 1}}, 1.0 / 3.0, 1.0},
    {{Point2{0, 0}, Point2{1, 1}, Point2{2, 0}}, 1.0, 1.0 / 3.0},
}};

// Runtime triangle vertex patterns (FIND_PATH_PATTERNS), in units of half the leaf side.
constexpr int kRuntimePatterns[kTriangleTypeCount][3][2] = {
    {{1, 1}, {2, 0}, {2, 2}},
    {{0, 2}, {1, 1}, {2, 2}},
    {{0, 0}, {0, 2}, {1, 1}},
    {{0, 0}, {1, 1}, {2, 0}},
};

// Unit-square direction of each side of the steep direction encoding: x = base + scale * u, z = base + scale * u, for u in
// [-1, 1). Side 0 runs up the x = 1 edge, then the square is walked counterclockwise. Mirrors the runtime's STEEP_DIRECTION_*.
constexpr double kSteepXBase[4] = {1.0, 0.0, -1.0, 0.0};
constexpr double kSteepXScale[4] = {0.0, -1.0, 0.0, 1.0};
constexpr double kSteepZBase[4] = {0.0, 1.0, 0.0, -1.0};
constexpr double kSteepZScale[4] = {1.0, 0.0, -1.0, 0.0};

[[noreturn]] void Fail(const std::string& message)
{
    throw std::runtime_error(message);
}

bool IsFinite(double value)
{
    return std::isfinite(value);
}

bool SameFilePath(const fs::path& first, const fs::path& second)
{
    return fs::absolute(first).lexically_normal() == fs::absolute(second).lexically_normal()
        || (fs::exists(first) && fs::exists(second) && fs::equivalent(first, second));
}

std::string Usage()
{
    return
        "Usage:\n"
        "  navmesh_compile --input <tile.obj> --output <tile.lua> --map-id <id>\n"
        "  navmesh_compile --map-input <map-dir> --map-output <data-map-dir> --map-id <id>\n"
        "  navmesh_compile --source-output <source.lua> --source-product <product>\n"
        "                  --source-build <build>\n"
        "\n"
        "The map form compiles every adt_<Y>_<X>.obj in the directory and adds the\n"
        "hierarchical search graph, which needs all tiles of the map at once.\n"
        "The source form writes the data source registration loaded before every\n"
        "tile of one product and build.\n";
}

Options ParseArguments(int argc, char** argv)
{
    Options options;
    for (int i = 1; i < argc; ++i)
    {
        const std::string argument = argv[i];
        if (argument == "--help" || argument == "-h")
        {
            std::cout << Usage();
            std::exit(0);
        }
        if (i + 1 >= argc)
        {
            Fail("missing value for " + argument + "\n" + Usage());
        }

        const std::string value = argv[++i];
        try
        {
            if (argument == "--input")
            {
                options.input = value;
            }
            else if (argument == "--output")
            {
                options.output = value;
            }
            else if (argument == "--map-input")
            {
                options.mapInput = value;
            }
            else if (argument == "--map-output")
            {
                options.mapOutput = value;
            }
            else if (argument == "--source-output")
            {
                options.sourceOutput = value;
            }
            else if (argument == "--map-id")
            {
                std::size_t consumed = 0;
                options.mapID = std::stoi(value, &consumed);
                if (consumed != value.size())
                {
                    Fail("invalid integer for --map-id: " + value);
                }
            }
            else if (argument == "--source-product")
            {
                options.sourceProduct = value;
            }
            else if (argument == "--source-build")
            {
                options.sourceBuild = value;
            }
            else
            {
                Fail("unknown argument: " + argument + "\n" + Usage());
            }
        }
        catch (const std::invalid_argument&)
        {
            Fail("invalid value for " + argument + ": " + value);
        }
        catch (const std::out_of_range&)
        {
            Fail("value out of range for " + argument + ": " + value);
        }
    }

    const bool tileMode = !options.input.empty() || !options.output.empty();
    const bool mapMode = !options.mapInput.empty() || !options.mapOutput.empty();
    const bool sourceMode = !options.sourceOutput.empty() || !options.sourceProduct.empty() || !options.sourceBuild.empty();
    if (tileMode + mapMode + sourceMode != 1
        || (tileMode && (options.input.empty() || options.output.empty() || options.mapID < 0))
        || (mapMode && (options.mapInput.empty() || options.mapOutput.empty() || options.mapID < 0))
        || (sourceMode && (options.sourceOutput.empty() || options.sourceProduct.empty() || options.sourceBuild.empty()
            || options.mapID >= 0)))
    {
        Fail("use exactly one of the tile, map or source forms, with all of its arguments\n" + Usage());
    }
    if (tileMode && SameFilePath(options.input, options.output))
    {
        Fail("input and output paths must be different");
    }
    return options;
}

int ParseTileCoordinate(const fs::path& inputPath, bool isTileY)
{
    static const std::regex filenamePattern(R"(^adt_([0-9]+)_([0-9]+)\.obj$)");
    std::smatch match;
    const std::string filename = inputPath.filename().string();
    if (!std::regex_match(filename, match, filenamePattern))
    {
        Fail("input filename must match adt_<tileY>_<tileX>.obj");
    }
    const int value = std::stoi(match[isTileY ? 1 : 2].str());
    if (value < 0 || value >= 64)
    {
        Fail("tile coordinates must be between 0 and 63");
    }
    return value;
}

std::size_t ParseFaceIndex(const std::string& token, std::size_t vertexCount)
{
    const std::size_t slash = token.find('/');
    const std::string indexText = token.substr(0, slash);
    std::size_t consumed = 0;
    long long index = 0;
    try
    {
        index = std::stoll(indexText, &consumed);
    }
    catch (const std::exception&)
    {
        Fail("invalid face vertex index: " + token);
    }
    if (consumed != indexText.size() || index <= 0
        || static_cast<unsigned long long>(index) > vertexCount)
    {
        Fail("face indices must be positive, one-based references to earlier vertices");
    }
    return static_cast<std::size_t>(index - 1);
}

void ReadOBJ(
    const fs::path& inputPath,
    std::vector<Vec3>& vertices,
    std::vector<Face>& faces)
{
    std::ifstream input(inputPath);
    if (!input)
    {
        Fail("unable to open input OBJ: " + inputPath.string());
    }

    std::string line;
    std::size_t lineNumber = 0;
    while (std::getline(input, line))
    {
        ++lineNumber;
        std::istringstream record(line);
        std::string kind;
        record >> kind;
        if (kind == "v")
        {
            Vec3 vertex{};
            if (!(record >> vertex.x >> vertex.y >> vertex.z)
                || !IsFinite(vertex.x) || !IsFinite(vertex.y) || !IsFinite(vertex.z))
            {
                Fail("invalid vertex at line " + std::to_string(lineNumber));
            }
            vertices.push_back(vertex);
        }
        else if (kind == "f")
        {
            std::array<std::string, 4> tokens;
            std::size_t tokenCount = 0;
            std::string token;
            while (record >> token)
            {
                if (!token.empty() && token[0] == '#')
                {
                    break;
                }
                if (tokenCount < tokens.size())
                {
                    tokens[tokenCount] = token;
                }
                ++tokenCount;
            }
            if (tokenCount != 3)
            {
                Fail("only triangular faces are supported (line " + std::to_string(lineNumber) + ")");
            }
            Face face{};
            for (std::size_t i = 0; i < face.indices.size(); ++i)
            {
                face.indices[i] = ParseFaceIndex(tokens[i], vertices.size());
            }
            faces.push_back(face);
        }
    }

    if (input.bad())
    {
        Fail("error reading input OBJ: " + inputPath.string());
    }
    if (vertices.empty() || faces.empty())
    {
        Fail("input OBJ contains no vertices or no triangle faces");
    }
}

std::size_t HeightSampleIndex(int gridX, int gridZ)
{
    if (gridX < 0 || gridX >= kGridSide || gridZ < 0 || gridZ >= kGridSide
        || (gridX + gridZ) % 2 != 0)
    {
        Fail("terrain vertex does not lie on the supported checkerboard height grid");
    }
    if (gridZ % 2 == 0)
    {
        if (gridX % 2 != 0)
        {
            Fail("terrain vertex parity is inconsistent with the height grid");
        }
        return static_cast<std::size_t>((gridZ / 2) * 257 + gridX / 2);
    }
    if (gridX % 2 != 1)
    {
        Fail("terrain vertex parity is inconsistent with the height grid");
    }
    return static_cast<std::size_t>((gridZ / 2) * 257 + 129 + (gridX - 1) / 2);
}

FaceShape NormalizeShape(const std::array<Point2, 3>& points)
{
    const int minX = std::min({points[0].first, points[1].first, points[2].first});
    const int minZ = std::min({points[0].second, points[1].second, points[2].second});
    FaceShape shape = {{
        {points[0].first - minX, points[0].second - minZ},
        {points[1].first - minX, points[1].second - minZ},
        {points[2].first - minX, points[2].second - minZ},
    }};
    std::sort(shape.begin(), shape.end());
    return shape;
}

int FindTriangleType(const FaceShape& shape)
{
    for (int type = 0; type < kTriangleTypeCount; ++type)
    {
        if (shape == kPatterns[type].points)
        {
            return type;
        }
    }
    Fail("terrain face does not match the supported ADT triangle pattern");
}

std::vector<std::array<Point2, 2>> GetCanonicalEdges(const FaceShape& points)
{
    std::vector<std::array<Point2, 2>> edges = {
        {{points[0], points[1]}},
        {{points[0], points[2]}},
        {{points[1], points[2]}},
    };
    return edges;
}

EdgeKey MakeEdgeKey(Point2 a, Point2 b)
{
    if (b < a)
    {
        std::swap(a, b);
    }
    return {a.first, a.second, b.first, b.second};
}

std::string LuaQuote(const std::string& value)
{
    std::ostringstream output;
    output << '"';
    for (unsigned char character : value)
    {
        if (character == '\\' || character == '"')
        {
            output << '\\' << static_cast<char>(character);
        }
        else if (character < 32 || character > 126)
        {
            output << '\\' << std::setw(3) << std::setfill('0')
                << static_cast<unsigned int>(character) << std::setfill(' ');
        }
        else
        {
            output << static_cast<char>(character);
        }
    }
    output << '"';
    return output.str();
}

// Write packed bytes as short Lua string literals joined with table.concat, which keeps the WoW parser's syntax depth flat.
// Printable bytes other than the backslash and the quote are written as themselves and the rest as decimal escapes, so the
// file stays plain ASCII. An escape takes at most three digits, so it is padded to three only when a digit follows it.
void WriteByteString(
    std::ofstream& output,
    const char* fieldName,
    const std::vector<std::uint8_t>& bytes)
{
    constexpr std::size_t kBytesPerLiteral = 128;
    output << "    " << fieldName << " = table.concat({\n";
    for (std::size_t offset = 0; offset < bytes.size(); offset += kBytesPerLiteral)
    {
        const std::size_t end = std::min(bytes.size(), offset + kBytesPerLiteral);
        output << "        \"";
        for (std::size_t i = offset; i < end; ++i)
        {
            const unsigned int value = bytes[i];
            if (value >= 32 && value <= 126 && value != '\\' && value != '"')
            {
                output << static_cast<char>(value);
            }
            else if (i + 1 < end && bytes[i + 1] >= '0' && bytes[i + 1] <= '9')
            {
                output << '\\' << std::setw(3) << std::setfill('0') << value << std::setfill(' ');
            }
            else
            {
                output << '\\' << value;
            }
        }
        output << "\",\n";
    }
    output << "    }),\n";
}

// Encode the uphill direction of a steep triangle as a point on the unit square's boundary, walked counterclockwise from the
// bottom of its x = 1 edge in kSteepSide steps per side. Only the direction is kept: the runtime uses the gradient for the
// sign of a dot product, and the step is under 0.004 degrees.
std::uint16_t EncodeSteepDirection(double gradientX, double gradientZ)
{
    const double scale = std::max(std::abs(gradientX), std::abs(gradientZ));
    if (!(scale > 0.0) || !IsFinite(scale))
    {
        Fail("steep triangle has no finite uphill direction");
    }
    const double x = gradientX / scale;
    const double z = gradientZ / scale;
    int side = 0;
    double u = 0.0;
    if (std::abs(gradientX) >= std::abs(gradientZ))
    {
        side = gradientX > 0.0 ? 0 : 2;
        u = gradientX > 0.0 ? z : -z;
    }
    else
    {
        side = gradientZ > 0.0 ? 1 : 3;
        u = gradientZ > 0.0 ? -x : x;
    }
    long step = std::lround((u + 1.0) * kSteepHalfSide);
    if (step >= kSteepSide)
    {
        step -= kSteepSide;
        side = (side + 1) % 4;
    }
    return static_cast<std::uint16_t>(kTriangleSteepBase + side * kSteepSide + step);
}

// Decode a steep triangle's direction exactly as the runtime does.
void DecodeSteepDirection(std::uint16_t code, double& gradientX, double& gradientZ)
{
    const int value = code - static_cast<int>(kTriangleSteepBase);
    const int step = value % kSteepSide;
    const int side = (value - step) / kSteepSide;
    const double u = step / static_cast<double>(kSteepHalfSide) - 1.0;
    gradientX = kSteepXBase[side] + kSteepXScale[side] * u;
    gradientZ = kSteepZBase[side] + kSteepZScale[side] * u;
}

std::vector<std::uint8_t> EncodeHeights(
    const std::vector<HeightSample>& samples,
    double minimumHeight,
    double heightScale,
    double& maximumError)
{
    std::vector<std::uint8_t> bytes;
    bytes.reserve(kHeightByteCount);
    maximumError = 0.0;
    for (const HeightSample& sample : samples)
    {
        std::uint16_t encoded = kMissingHeight;
        if (sample.count > 0)
        {
            const double height = sample.sum / sample.count;
            const long quantized = heightScale > 0.0
                ? std::lround((height - minimumHeight) / heightScale)
                : 0;
            encoded = static_cast<std::uint16_t>(std::clamp<long>(quantized, 0, 65534));
            const double decoded = minimumHeight + encoded * heightScale;
            maximumError = std::max(maximumError, std::abs(decoded - height));
        }
        bytes.push_back(static_cast<std::uint8_t>(encoded & 0xFF));
        bytes.push_back(static_cast<std::uint8_t>((encoded >> 8) & 0xFF));
    }
    return bytes;
}

std::string FormatNumber(double value)
{
    std::ostringstream output;
    output << std::setprecision(17) << value;
    return output.str();
}

std::vector<std::uint8_t> BuildAdaptiveLevelMap(
    const std::vector<bool>& occupiedSlots,
    const std::vector<std::uint8_t>& heightBytes,
    double heightMinimum,
    double heightScale)
{
    const std::array<FaceShape, kTriangleTypeCount> patterns = {{
        {{{1, 1}, {2, 0}, {2, 2}}},
        {{{0, 2}, {1, 1}, {2, 2}}},
        {{{0, 0}, {0, 2}, {1, 1}}},
        {{{0, 0}, {1, 1}, {2, 0}}},
    }};
    const double maxGradientSquared = std::pow(std::tan(50.0 * std::acos(-1.0) / 180.0), 2) * kAdaptiveSlopeMargin;
    std::array<std::vector<bool>, kAdaptiveMaxLevel + 1> flat;

    const auto blockIsFlat = [&](int cellX, int cellZ, int size)
    {
        for (int type = 0; type < kTriangleTypeCount; ++type)
        {
            if (size == 1 && !occupiedSlots[type * kTrianglesPerType + cellZ * kCellsPerAxis + cellX])
            {
                return false;
            }
            const FaceShape& points = patterns[type];
            std::array<double, 3> heights{};
            for (std::size_t i = 0; i < points.size(); ++i)
            {
                const int gridX = cellX * 2 + points[i].first * size;
                const int gridZ = cellZ * 2 + points[i].second * size;
                const std::size_t offset = HeightSampleIndex(gridX, gridZ) * 2;
                const unsigned int encoded = heightBytes[offset] + static_cast<unsigned int>(heightBytes[offset + 1]) * 256;
                if (encoded == kMissingHeight)
                {
                    return false;
                }
                heights[i] = heightMinimum + encoded * heightScale;
            }
            const double step = kGridStep * size;
            const double ax = (points[1].first - points[0].first) * step;
            const double az = (points[1].second - points[0].second) * step;
            const double bx = (points[2].first - points[0].first) * step;
            const double bz = (points[2].second - points[0].second) * step;
            const double determinant = ax * bz - bx * az;
            const double gradientX = ((heights[1] - heights[0]) * bz - (heights[2] - heights[0]) * az) / determinant;
            const double gradientZ = (ax * (heights[2] - heights[0]) - bx * (heights[1] - heights[0])) / determinant;
            if (!IsFinite(gradientX) || !IsFinite(gradientZ) || gradientX * gradientX + gradientZ * gradientZ > maxGradientSquared)
            {
                return false;
            }
        }
        return true;
    };

    flat[0].resize(kTrianglesPerType);
    for (int z = 0; z < kCellsPerAxis; ++z)
    {
        for (int x = 0; x < kCellsPerAxis; ++x)
        {
            flat[0][z * kCellsPerAxis + x] = blockIsFlat(x, z, 1);
        }
    }
    for (int level = 1; level <= kAdaptiveMaxLevel; ++level)
    {
        const int size = 1 << level;
        const int count = kCellsPerAxis / size;
        const int belowCount = count * 2;
        flat[level].resize(count * count);
        for (int z = 0; z < count; ++z)
        {
            for (int x = 0; x < count; ++x)
            {
                const int index = z * 2 * belowCount + x * 2;
                flat[level][z * count + x] =
                    flat[level - 1][index] && flat[level - 1][index + 1]
                    && flat[level - 1][index + belowCount] && flat[level - 1][index + belowCount + 1]
                    && blockIsFlat(x * size, z * size, size);
            }
        }
    }

    std::vector<std::uint8_t> levels(kTrianglesPerType);
    const auto assign = [&](const auto& self, int level, int blockX, int blockZ) -> void
    {
        const int size = 1 << level;
        const int count = kCellsPerAxis / size;
        if (level == 0 || flat[level][blockZ * count + blockX])
        {
            for (int z = blockZ * size; z < (blockZ + 1) * size; ++z)
            {
                for (int x = blockX * size; x < (blockX + 1) * size; ++x)
                {
                    levels[z * kCellsPerAxis + x] = static_cast<std::uint8_t>(level);
                }
            }
            return;
        }
        for (int dz = 0; dz < 2; ++dz)
        {
            for (int dx = 0; dx < 2; ++dx)
            {
                self(self, level - 1, blockX * 2 + dx, blockZ * 2 + dz);
            }
        }
    };
    assign(assign, kAdaptiveMaxLevel, 0, 0);
    return levels;
}

/// Terrain data of one compiled tile, before it is written as Lua.
struct CompiledTile
{
    fs::path source;
    int tileY = 0;
    int tileX = 0;
    double originX = 0.0;
    double originZ = 0.0;
    double maximumGridError = 0.0;
    double maximumHeightError = 0.0;
    std::size_t vertexCount = 0;
    std::size_t sampleCount = 0;
    std::size_t faceCount = 0;
    std::size_t steepCount = 0; // Fine triangles coded steep.
    std::size_t walkableCount = 0; // Fine triangles coded walkable.
    std::size_t incompleteCount = 0; // Present fine triangles coded absent for a missing height.
    std::vector<std::uint8_t> levels; // Adaptive level of every cell, row-major.
    std::vector<std::uint16_t> fineCodes; // Code of every canonical triangle slot of a fine cell; unused under merged leaves.
    std::vector<std::uint8_t> cellMap;
    std::vector<std::uint8_t> fineTriangles;
    std::vector<std::uint8_t> clusterGraph;
};

// Compute a triangle's gradient from quantized heights, with the expression and evaluation order the runtime used when it
// read heights, so that steep classification is unchanged. Returns false when a vertex height is missing.
bool TriangleGradient(const std::vector<std::uint8_t>& heightBytes, double heightMinimum, double heightScale,
    int cellX, int cellZ, int size, int type, double& gradientX, double& gradientZ)
{
    std::array<double, 3> heights{};
    for (int vertex = 0; vertex < 3; ++vertex)
    {
        const int gridX = cellX * 2 + kRuntimePatterns[type][vertex][0] * size;
        const int gridZ = cellZ * 2 + kRuntimePatterns[type][vertex][1] * size;
        const std::size_t offset = HeightSampleIndex(gridX, gridZ) * 2;
        const unsigned int encoded = heightBytes[offset] + static_cast<unsigned int>(heightBytes[offset + 1]) * 256;
        if (encoded == kMissingHeight)
        {
            return false;
        }
        heights[vertex] = heightMinimum + encoded * heightScale;
    }
    const int* a = kRuntimePatterns[type][0];
    const int* b = kRuntimePatterns[type][1];
    const int* c = kRuntimePatterns[type][2];
    const double ax = (b[0] - a[0]) * kGridStep * size;
    const double az = (b[1] - a[1]) * kGridStep * size;
    const double bx = (c[0] - a[0]) * kGridStep * size;
    const double bz = (c[1] - a[1]) * kGridStep * size;
    const double determinant = ax * bz - bx * az;
    gradientX = ((heights[1] - heights[0]) * bz - (heights[2] - heights[0]) * az) / determinant;
    gradientZ = (ax * (heights[2] - heights[0]) - bx * (heights[1] - heights[0])) / determinant;
    return true;
}

// Code every fine triangle and pack the cell map and the fine triangle records.
void BuildFineData(CompiledTile& tile, const std::vector<bool>& occupiedSlots, const std::vector<std::uint8_t>& heightBytes,
    double heightMinimum, double heightScale)
{
    // Same expression and evaluation order as the runtime's former tan(rad(50)) ^ 2.
    const double maxGradientSquared = std::pow(std::tan(50.0 * (3.14159265358979323846 / 180.0)), 2.0);
    tile.fineCodes.assign(kTriangleSlotCount, kTriangleAbsent);
    tile.cellMap.assign(kGroupCount * 2, 0);
    tile.fineTriangles.clear();
    for (int groupZ = 0; groupZ < kGroupsPerAxis; ++groupZ)
    {
        for (int groupX = 0; groupX < kGroupsPerAxis; ++groupX)
        {
            const int cellX = groupX * 2;
            const int cellZ = groupZ * 2;
            const int level = tile.levels[cellZ * kCellsPerAxis + cellX];
            for (int quadrant = 1; quadrant < 4; ++quadrant)
            {
                if (tile.levels[(cellZ + quadrant / 2) * kCellsPerAxis + cellX + quadrant % 2] != level)
                {
                    Fail("adaptive levels differ inside a 2-by-2 cell group");
                }
            }
            unsigned int value = static_cast<unsigned int>(level);
            if (level == 0)
            {
                std::array<std::uint16_t, kFineRecordTriangles> record{};
                bool anyPresent = false;
                for (int quadrant = 0; quadrant < 4; ++quadrant)
                {
                    const int x = cellX + quadrant % 2;
                    const int z = cellZ + quadrant / 2;
                    for (int type = 0; type < kTriangleTypeCount; ++type)
                    {
                        const int triangle = type * kTrianglesPerType + z * kCellsPerAxis + x;
                        std::uint16_t code = kTriangleAbsent;
                        double gradientX = 0.0;
                        double gradientZ = 0.0;
                        if (!occupiedSlots[triangle])
                        {
                            code = kTriangleAbsent;
                        }
                        else if (!TriangleGradient(heightBytes, heightMinimum, heightScale, x, z, 1, type, gradientX, gradientZ))
                        {
                            ++tile.incompleteCount;
                        }
                        else if (gradientX * gradientX + gradientZ * gradientZ > maxGradientSquared)
                        {
                            code = EncodeSteepDirection(gradientX, gradientZ);
                            ++tile.steepCount;
                        }
                        else
                        {
                            code = kTriangleWalkable;
                            ++tile.walkableCount;
                        }
                        tile.fineCodes[triangle] = code;
                        record[quadrant * 4 + type] = code;
                        anyPresent = anyPresent || code != kTriangleAbsent;
                    }
                }
                value = kCellMapEmpty;
                if (anyPresent)
                {
                    value = kCellMapFineBase + static_cast<unsigned int>(tile.fineTriangles.size() / (kFineRecordTriangles * 2));
                    for (const std::uint16_t code : record)
                    {
                        tile.fineTriangles.push_back(static_cast<std::uint8_t>(code & 0xFF));
                        tile.fineTriangles.push_back(static_cast<std::uint8_t>(code >> 8));
                    }
                }
            }
            const int offset = (groupZ * kGroupsPerAxis + groupX) * 2;
            tile.cellMap[offset] = static_cast<std::uint8_t>(value & 0xFF);
            tile.cellMap[offset + 1] = static_cast<std::uint8_t>(value >> 8);
        }
    }
}

void WriteLuaFile(const fs::path& outputPath, const Options& options, const CompiledTile& tile)
{
    const fs::path outputDirectory = outputPath.parent_path();
    if (!outputDirectory.empty())
    {
        std::error_code error;
        fs::create_directories(outputDirectory, error);
        if (error)
        {
            Fail("unable to create output directory: " + error.message());
        }
    }

    std::ofstream output(outputPath, std::ios::binary);
    if (!output)
    {
        Fail("unable to open output Lua file: " + outputPath.string());
    }

    output << "-- Generated by navmesh_compile. Do not edit by hand.\n"
        << "local LibNavMesh = LibStub(\"LibNavMesh\")\n"
        << "local success, errorCode, errorMessage = LibNavMesh.RegisterTile({\n"
        << "    mapID = " << options.mapID << ",\n"
        << "    tileY = " << tile.tileY << ",\n"
        << "    tileX = " << tile.tileX << ",\n"
        << "    originX = " << FormatNumber(tile.originX) << ",\n"
        << "    originZ = " << FormatNumber(tile.originZ) << ",\n";
    WriteByteString(output, "cellMap", tile.cellMap);
    WriteByteString(output, "fineTriangles", tile.fineTriangles);
    if (!tile.clusterGraph.empty())
    {
        WriteByteString(output, "clusterGraph", tile.clusterGraph);
    }
    output << "})\n"
        << "if not success then\n"
        << "    error(\"LibNavMesh tile registration failed: \" .. tostring(errorCode) .. \": \" .. tostring(errorMessage))\n"
        << "end\n";

    output.flush();
    if (!output)
    {
        Fail("error writing output Lua file: " + outputPath.string());
    }
}

// Write the data source registration that the generated manifest loads before every tile of one product and build.
void WriteSourceFile(const Options& options)
{
    const fs::path outputDirectory = options.sourceOutput.parent_path();
    if (!outputDirectory.empty())
    {
        std::error_code error;
        fs::create_directories(outputDirectory, error);
        if (error)
        {
            Fail("unable to create output directory: " + error.message());
        }
    }
    std::ofstream output(options.sourceOutput, std::ios::binary);
    if (!output)
    {
        Fail("unable to open output Lua file: " + options.sourceOutput.string());
    }
    output << "-- Generated by navmesh_compile. Do not edit by hand.\n"
        << "local LibNavMesh = LibStub(\"LibNavMesh\")\n"
        << "local success, errorCode, errorMessage = LibNavMesh.RegisterDataSource({\n"
        << "    schemaVersion = " << kSchemaVersion << ",\n"
        << "    sourceProduct = " << LuaQuote(options.sourceProduct) << ",\n"
        << "    sourceBuild = " << LuaQuote(options.sourceBuild) << ",\n"
        << "})\n"
        << "if not success then\n"
        << "    error(\"LibNavMesh data source registration failed: \" .. tostring(errorCode) .. \": \" .. tostring(errorMessage))\n"
        << "end\n";
    output.flush();
    if (!output)
    {
        Fail("error writing output Lua file: " + options.sourceOutput.string());
    }
    std::cout << "Output: " << options.sourceOutput.string() << '\n';
}

CompiledTile CompileTile(const fs::path& inputPath)
{
    CompiledTile tile;
    tile.source = inputPath;
    tile.tileY = ParseTileCoordinate(inputPath, true);
    tile.tileX = ParseTileCoordinate(inputPath, false);

    std::vector<Vec3> vertices;
    std::vector<Face> faces;
    ReadOBJ(inputPath, vertices, faces);

    double minimumX = std::numeric_limits<double>::infinity();
    double maximumX = -std::numeric_limits<double>::infinity();
    double minimumZ = std::numeric_limits<double>::infinity();
    double maximumZ = -std::numeric_limits<double>::infinity();
    double minimumHeight = std::numeric_limits<double>::infinity();
    double maximumHeight = -std::numeric_limits<double>::infinity();
    for (const Vec3& vertex : vertices)
    {
        minimumX = std::min(minimumX, vertex.x);
        maximumX = std::max(maximumX, vertex.x);
        minimumZ = std::min(minimumZ, vertex.z);
        maximumZ = std::max(maximumZ, vertex.z);
        minimumHeight = std::min(minimumHeight, vertex.y);
        maximumHeight = std::max(maximumHeight, vertex.y);
    }
    if (vertices.empty()
        || maximumX - minimumX > kTileSize + 0.02
        || maximumZ - minimumZ > kTileSize + 0.02)
    {
        Fail("input terrain bounds exceed the supported 533.333-unit tile size");
    }
    // Tiles missing terrain chunks span less than a full tile, so place the lattice by the tile index.
    // Full tiles keep their own minimum as the origin.
    const double nominalX = (31 - tile.tileY) * kTileSize;
    const double nominalZ = (31 - tile.tileX) * kTileSize;
    minimumX -= std::llround((minimumX - nominalX) / kGridStep) * kGridStep;
    minimumZ -= std::llround((minimumZ - nominalZ) / kGridStep) * kGridStep;
    if (faces.size() > static_cast<std::size_t>(kTriangleSlotCount))
    {
        Fail("input has more triangles than the supported tile topology");
    }

    std::vector<HeightSample> samples(kHeightSampleCount);
    std::vector<Point2> vertexGrid;
    vertexGrid.reserve(vertices.size());
    double maximumGridError = 0.0;
    for (const Vec3& vertex : vertices)
    {
        const double gridXValue = (vertex.x - minimumX) / kGridStep;
        const double gridZValue = (vertex.z - minimumZ) / kGridStep;
        const int gridX = static_cast<int>(std::llround(gridXValue));
        const int gridZ = static_cast<int>(std::llround(gridZValue));
        if (gridX < 0 || gridX >= kGridSide || gridZ < 0 || gridZ >= kGridSide)
        {
            Fail("terrain vertex falls outside the expected 257 by 257 lattice");
        }
        maximumGridError = std::max({
            maximumGridError,
            std::abs(vertex.x - (minimumX + gridX * kGridStep)),
            std::abs(vertex.z - (minimumZ + gridZ * kGridStep)),
        });
        if (maximumGridError > kGridTolerance)
        {
            Fail("terrain vertex does not align with the supported height grid");
        }
        const std::size_t sampleIndex = HeightSampleIndex(gridX, gridZ);
        HeightSample& sample = samples[sampleIndex];
        if (sample.count > 0
            && std::abs(sample.sum / sample.count - vertex.y) > kDuplicateHeightTolerance)
        {
            Fail("terrain has multiple elevations at one horizontal grid position");
        }
        sample.sum += vertex.y;
        ++sample.count;
        vertexGrid.emplace_back(gridX, gridZ);
    }

    const double heightScale = maximumHeight > minimumHeight
        ? (maximumHeight - minimumHeight) / 65534.0
        : 0.0;
    double maximumHeightError = 0.0;
    std::vector<std::uint8_t> heightBytes =
        EncodeHeights(samples, minimumHeight, heightScale, maximumHeightError);

    std::vector<bool> occupiedSlots(kTriangleSlotCount, false);
    std::map<EdgeKey, std::vector<EdgeOwner>> edgeOwners;
    std::array<std::size_t, kTriangleTypeCount> typeCounts{};

    for (const Face& face : faces)
    {
        const std::array<Point2, 3> absolutePoints = {
            vertexGrid[face.indices[0]],
            vertexGrid[face.indices[1]],
            vertexGrid[face.indices[2]],
        };
        const FaceShape shape = NormalizeShape(absolutePoints);
        const int type = FindTriangleType(shape);
        const double centroidX = (absolutePoints[0].first + absolutePoints[1].first + absolutePoints[2].first) / 3.0;
        const double centroidZ = (absolutePoints[0].second + absolutePoints[1].second + absolutePoints[2].second) / 3.0;
        const int cellX = static_cast<int>(std::llround(
            (centroidX - kPatterns[type].centerX) / 2.0));
        const int cellZ = static_cast<int>(std::llround(
            (centroidZ - kPatterns[type].centerZ) / 2.0));
        if (cellX < 0 || cellX >= kCellsPerAxis || cellZ < 0 || cellZ >= kCellsPerAxis)
        {
            Fail("terrain triangle does not map to a supported tile grid cell");
        }
        if (std::abs(centroidX - (2.0 * cellX + kPatterns[type].centerX)) > 1e-6
            || std::abs(centroidZ - (2.0 * cellZ + kPatterns[type].centerZ)) > 1e-6)
        {
            Fail("terrain triangle center does not match the supported topology");
        }

        const int triangleID = type * kTrianglesPerType + cellZ * kCellsPerAxis + cellX;
        if (occupiedSlots[triangleID])
        {
            Fail("multiple terrain faces map to the same triangle slot");
        }
        occupiedSlots[triangleID] = true;
        ++typeCounts[type];

        const int anchorX = std::min({
            absolutePoints[0].first, absolutePoints[1].first, absolutePoints[2].first});
        const int anchorZ = std::min({
            absolutePoints[0].second, absolutePoints[1].second, absolutePoints[2].second});
        const std::vector<std::array<Point2, 2>> edges = GetCanonicalEdges(kPatterns[type].points);
        for (std::size_t edgeIndex = 0; edgeIndex < edges.size(); ++edgeIndex)
        {
            const Point2 edgeA{
                edges[edgeIndex][0].first + anchorX,
                edges[edgeIndex][0].second + anchorZ,
            };
            const Point2 edgeB{
                edges[edgeIndex][1].first + anchorX,
                edges[edgeIndex][1].second + anchorZ,
            };
            edgeOwners[MakeEdgeKey(edgeA, edgeB)].push_back({
                type,
                cellX,
                cellZ,
                static_cast<int>(edgeIndex),
            });
        }
    }

    if (maximumGridError > kGridTolerance)
    {
        Fail("grid reconstruction error exceeds tolerance");
    }

    std::array<std::array<bool, 3>, kTriangleTypeCount> hasNeighborRule{};
    std::array<std::array<std::array<int, 3>, 3>, kTriangleTypeCount> neighborRules{};
    for (const auto& entry : edgeOwners)
    {
        const std::vector<EdgeOwner>& owners = entry.second;
        if (owners.empty() || owners.size() > 2)
        {
            Fail("terrain topology contains a non-manifold edge");
        }
        if (owners.size() == 1)
        {
            continue;
        }
        for (int direction = 0; direction < 2; ++direction)
        {
            const EdgeOwner& current = owners[direction];
            const EdgeOwner& neighbor = owners[1 - direction];
            const std::array<int, 3> rule = {
                neighbor.cellX - current.cellX,
                neighbor.cellZ - current.cellZ,
                neighbor.type,
            };
            bool& hasRule = hasNeighborRule[current.type][current.edgeIndex];
            std::array<int, 3>& knownRule = neighborRules[current.type][current.edgeIndex];
            if (hasRule && knownRule != rule)
            {
                Fail("terrain adjacency is not representable by the supported fixed topology");
            }
            hasRule = true;
            knownRule = rule;
        }
    }
    for (int type = 0; type < kTriangleTypeCount; ++type)
    {
        for (int edge = 0; edge < 3; ++edge)
        {
            if (!hasNeighborRule[type][edge])
            {
                Fail("could not infer a fixed adjacency rule for every triangle edge");
            }
        }
    }

    tile.levels = BuildAdaptiveLevelMap(occupiedSlots, heightBytes, minimumHeight, heightScale);
    BuildFineData(tile, occupiedSlots, heightBytes, minimumHeight, heightScale);
    tile.originX = minimumX;
    tile.originZ = minimumZ;
    tile.maximumGridError = maximumGridError;
    tile.maximumHeightError = maximumHeightError;
    tile.vertexCount = vertices.size();
    tile.sampleCount = static_cast<std::size_t>(std::count_if(samples.begin(), samples.end(), [](const HeightSample& sample)
    {
        return sample.count > 0;
    }));
    tile.faceCount = faces.size();
    return tile;
}

void PrintTileReport(const Options& options, const CompiledTile& tile, const fs::path& outputPath)
{
    const std::uintmax_t outputBytes = fs::file_size(outputPath);
    std::cout << "Tile: adt_" << tile.tileY << "_" << tile.tileX << '\n'
        << "Map ID: " << options.mapID << '\n'
        << "Vertices: " << tile.vertexCount << " (height samples: " << tile.sampleCount << '/' << kHeightSampleCount << ")\n"
        << "Triangles: " << tile.faceCount << " (missing slots: " << kTriangleSlotCount - tile.faceCount << ")\n"
        << "Fine triangles: " << tile.walkableCount << " walkable, " << tile.steepCount << " steep, "
            << tile.incompleteCount << " absent for a missing height\n"
        << "Maximum height quantization error: " << tile.maximumHeightError << '\n'
        << "Maximum horizontal grid reconstruction error: " << tile.maximumGridError << '\n'
        << "Packed payload bytes: " << tile.cellMap.size() + tile.fineTriangles.size() + tile.clusterGraph.size()
            << " (cell map " << tile.cellMap.size() << ", fine triangles " << tile.fineTriangles.size()
            << ", cluster graph " << tile.clusterGraph.size() << ")\n"
        << "Lua output bytes: " << outputBytes << '\n'
        << "Output: " << outputPath.string() << '\n';
}

//----------------------------------------------------------------------------------------------------------------------
// Hierarchical search graph.
//
// The runtime searches a graph whose nodes are portals: the shared edge between two adjacent leaf triangles, located at
// its midpoint. Leaves are grouped into square clusters; the portals on cluster borders that the search may use as
// entrances, and the walking cost between every pair of entrances of a cluster, are computed here. Leaf enumeration,
// neighbor enumeration, steepness, and portal identity mirror the Lua runtime exactly.
//----------------------------------------------------------------------------------------------------------------------

constexpr int kClusterCells = 32;
constexpr int kClustersPerAxis = kCellsPerAxis / kClusterCells;
constexpr int kClustersPerTile = kClustersPerAxis * kClustersPerAxis;
constexpr double kEntranceMaxSpan = 60.0; // Yards of border represented by one entrance.
constexpr double kEntranceDetourFactor = 1.5; // Allowed walking cost between a border portal and its entrance, per yard apart.
constexpr double kEntranceDetourAllowance = 4.0; // Extra yards of walking allowed between a border portal and its entrance.
constexpr double kEdgePruneAllowance = 2.0; // Yards by which a route through another entrance may exceed a dropped edge.
constexpr double kEdgePruneFactor = 0.03; // Fraction of a dropped edge's cost that such a route may also exceed it by.
constexpr double kGraphCostScale = 8.0; // Stored intra-cluster costs are in eighths of a yard.
// An edge packs its target entrance index in the low 9 bits and its cost in the high 15 bits of a 3-byte value.
constexpr int kGraphTargetBits = 9;
constexpr unsigned int kGraphMaxEntrances = 1u << kGraphTargetBits; // Entrances per cluster: target indices 0 to 511.
constexpr unsigned int kGraphMaxCost = (1u << (24 - kGraphTargetBits)) - 1; // 32,767 eighths: 4,095.875 yd.
constexpr int kReachabilityHubs = 16; // Largest strongly connected entrance groups whose reachability each entrance records.

// Neighbor type, cell X/Z offset, and doubled edge midpoint per triangle type and side (runtime FIND_PATH_NEIGHBORS).
constexpr int kNeighbors[kTriangleTypeCount][3][5] = {
    {{1, 0, 0, 3, 3}, {3, 0, 0, 3, 1}, {2, 1, 0, 4, 2}},
    {{0, 0, 0, 3, 3}, {2, 0, 0, 1, 3}, {3, 0, 1, 2, 4}},
    {{0, -1, 0, 0, 2}, {1, 0, 0, 1, 3}, {3, 0, 0, 1, 1}},
    {{1, 0, -1, 2, 0}, {0, 0, 0, 3, 1}, {2, 0, 0, 1, 1}},
};
/// Side of a triangle of type neighborType that faces a triangle of type currentType.
int FacingSide(int neighborType, int currentType, bool external)
{
    for (int side = 0; side < 3; ++side)
    {
        const int* entry = kNeighbors[neighborType][side];
        const bool entryExternal = entry[1] != 0 || entry[2] != 0;
        if (entryExternal == external && (external || entry[0] == currentType))
        {
            return side;
        }
    }
    Fail("triangle neighbor table is inconsistent");
}

struct GraphLeaf
{
    int tile;
    int triangle;
    int type;
    int leafX;
    int leafZ;
    int size;
    int cluster;
    bool steep;
    double gradientX;
    double gradientZ;
};

struct GraphPortal
{
    std::uint32_t key;
    int leafA; // Owner: the leaf whose whole side is the shared edge.
    int leafB;
    int sideA;
    int sideB;
    double worldX;
    double worldY;
};

struct LeafPortal
{
    int portal;
    int side;
};

struct GraphTileView
{
    CompiledTile* tile = nullptr;
    std::vector<std::uint8_t> levels;
    std::vector<int> leafIndex; // Canonical triangle ID to leaf index, or -1.
};

constexpr std::chrono::seconds kProgressInterval{10}; // Least time between two progress lines of one phase.

// Format a duration in seconds as "45s", "3m 05s" or "1h 02m".
std::string FormatDuration(double seconds)
{
    const long long total = static_cast<long long>(std::llround(std::max(0.0, seconds)));
    std::ostringstream text;
    if (total >= 3600)
    {
        text << total / 3600 << "h " << std::setw(2) << std::setfill('0') << total % 3600 / 60 << 'm';
    }
    else if (total >= 60)
    {
        text << total / 60 << "m " << std::setw(2) << std::setfill('0') << total % 60 << 's';
    }
    else
    {
        text << total << 's';
    }
    return text.str();
}

// Thread-safe progress of a phase over a known number of items, printed at most every kProgressInterval with an estimate
// of the remaining time from the average time per finished item.
class Progress
{
public:
    Progress(std::string label, std::size_t total) : label_(std::move(label)), total_(total), start_(Clock::now()), lastReport_(start_)
    {
        std::cout << label_ << ": " << total_ << " items\n" << std::flush;
    }

    void Advance()
    {
        const std::size_t done = ++done_;
        const Clock::time_point now = Clock::now();
        const std::lock_guard<std::mutex> lock(mutex_);
        if (done >= total_ || now - lastReport_ < kProgressInterval)
        {
            return;
        }
        lastReport_ = now;
        const double elapsed = Seconds(now);
        std::cout << "  " << label_ << ": " << done << '/' << total_ << " (" << done * 100 / total_ << "%), "
            << FormatDuration(elapsed) << " elapsed, ";
        // Parallel workers finish their first items together, so wait for a full round and a few percent before estimating.
        if (done >= std::max<std::size_t>(std::thread::hardware_concurrency(), 1) && done * 20 >= total_)
        {
            const double remaining = elapsed / static_cast<double>(done) * static_cast<double>(total_ - done);
            std::cout << "about " << FormatDuration(remaining) << " left\n" << std::flush;
        }
        else
        {
            std::cout << "estimating time left\n" << std::flush;
        }
    }

    void Finish()
    {
        std::cout << "  " << label_ << ": done in " << FormatDuration(Seconds(Clock::now())) << '\n' << std::flush;
    }

private:
    using Clock = std::chrono::steady_clock;

    double Seconds(Clock::time_point now) const
    {
        return std::chrono::duration<double>(now - start_).count();
    }

    std::string label_;
    std::size_t total_;
    std::atomic<std::size_t> done_{0};
    Clock::time_point start_;
    Clock::time_point lastReport_;
    std::mutex mutex_;
};

// Run one step of the map graph build, reporting how long it took.
template <typename Step>
void RunGraphStep(const char* name, Step step)
{
    const auto start = std::chrono::steady_clock::now();
    std::cout << name << "...\n" << std::flush;
    step();
    std::cout << "  " << name << ": done in "
        << FormatDuration(std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count()) << '\n' << std::flush;
}

class MapGraphBuilder
{
public:
    explicit MapGraphBuilder(std::vector<CompiledTile>& tiles)
    {
        tileSlots_.fill(-1);
        for (CompiledTile& tile : tiles)
        {
            const int tileIndex = tile.tileY * 64 + tile.tileX;
            tileSlots_[tileIndex] = static_cast<int>(views_.size());
            GraphTileView view;
            view.tile = &tile;
            view.levels = tile.levels;
            view.leafIndex.assign(kTriangleSlotCount, -1);
            views_.push_back(std::move(view));
        }
    }

    void Build()
    {
        RunGraphStep("Collecting leaves", [&]() { CollectLeaves(); });
        RunGraphStep("Collecting portals", [&]() { CollectPortals(); });
        RunGraphStep("Grouping cluster entrances", [&]() { CollectEntrances(); });
        RunGraphStep("Computing intra-cluster costs", [&]() { ComputeIntraClusterCosts(); });
        RunGraphStep("Computing hub reachability", [&]() { ComputeHubReachability(); });
        RunGraphStep("Encoding cluster graphs", [&]() { EncodeTiles(); });
    }

private:
    std::array<int, 4096> tileSlots_{};
    std::vector<GraphTileView> views_;
    std::vector<GraphLeaf> leaves_;
    std::vector<GraphPortal> portals_;
    std::vector<std::size_t> leafPortalStart_;
    std::vector<LeafPortal> leafPortals_;
    std::map<int, std::vector<int>> clusterLeaves_;
    std::map<int, std::vector<int>> clusterEntrances_;
    std::map<int, std::vector<std::vector<std::pair<int, std::uint16_t>>>> clusterEdges_;
    std::unordered_map<int, std::pair<std::uint16_t, std::uint16_t>> hubMasks_; // Entrance portal: hubs it reaches, hubs reaching it.

    static std::int64_t LeafKey(const GraphTileView& view, int triangle)
    {
        return static_cast<std::int64_t>(view.tile->tileY * 64 + view.tile->tileX) * kTriangleSlotCount + triangle;
    }

    const GraphTileView* View(int tileY, int tileX) const
    {
        if (tileY < 0 || tileY >= 64 || tileX < 0 || tileX >= 64)
        {
            return nullptr;
        }
        const int slot = tileSlots_[tileY * 64 + tileX];
        return slot < 0 ? nullptr : &views_[slot];
    }

    static void AdaptiveCell(const GraphTileView& view, int cellX, int cellZ, int& level, int& leafX, int& leafZ, int& size)
    {
        level = view.levels[cellZ * kCellsPerAxis + cellX];
        size = 1 << level;
        leafX = cellX - cellX % size;
        leafZ = cellZ - cellZ % size;
    }

    void CollectLeaves()
    {
        for (int slot = 0; slot < static_cast<int>(views_.size()); ++slot)
        {
            GraphTileView& view = views_[slot];
            for (int cellZ = 0; cellZ < kCellsPerAxis; ++cellZ)
            {
                for (int cellX = 0; cellX < kCellsPerAxis; ++cellX)
                {
                    int level = 0;
                    int leafX = 0;
                    int leafZ = 0;
                    int size = 1;
                    AdaptiveCell(view, cellX, cellZ, level, leafX, leafZ, size);
                    if (leafX != cellX || leafZ != cellZ)
                    {
                        continue;
                    }
                    for (int type = 0; type < kTriangleTypeCount; ++type)
                    {
                        // As the runtime's GetSearchLeaf: a merged leaf is walkable; a fine one follows its code.
                        const int triangle = type * kTrianglesPerType + cellZ * kCellsPerAxis + cellX;
                        const std::uint16_t code = level > 0 ? kTriangleWalkable : view.tile->fineCodes[triangle];
                        const bool steep = code >= kTriangleSteepBase;
                        if (code != kTriangleWalkable && !steep)
                        {
                            continue;
                        }
                        double gradientX = 0.0;
                        double gradientZ = 0.0;
                        if (steep)
                        {
                            DecodeSteepDirection(code, gradientX, gradientZ);
                        }

                        GraphLeaf leaf{};
                        leaf.tile = slot;
                        leaf.triangle = triangle;
                        leaf.type = type;
                        leaf.leafX = leafX;
                        leaf.leafZ = leafZ;
                        leaf.size = size;
                        leaf.cluster = (view.tile->tileY * 64 + view.tile->tileX) * kClustersPerTile
                            + (leafZ / kClusterCells) * kClustersPerAxis + leafX / kClusterCells;
                        leaf.gradientX = gradientX;
                        leaf.gradientZ = gradientZ;
                        leaf.steep = steep;
                        view.leafIndex[triangle] = static_cast<int>(leaves_.size());
                        clusterLeaves_[leaf.cluster].push_back(static_cast<int>(leaves_.size()));
                        leaves_.push_back(leaf);
                    }
                }
            }
        }
    }

    // Name a global cluster index for error messages.
    static std::string DescribeCluster(int cluster)
    {
        const int tileIndex = cluster / kClustersPerTile;
        return "tile " + std::to_string(tileIndex / 64) + "_" + std::to_string(tileIndex % 64) + " cluster "
            + std::to_string(cluster % kClustersPerTile);
    }

    // Visit every present neighbor leaf across one side of a leaf, as the runtime's VisitAdaptiveNeighbors does.
    template <typename Visitor>
    void ForEachSideNeighbor(const GraphLeaf& leaf, int side, Visitor visit) const
    {
        const GraphTileView& view = views_[leaf.tile];
        const int* entry = kNeighbors[leaf.type][side];
        const int neighborType = entry[0];
        const int deltaX = entry[1];
        const int deltaZ = entry[2];
        if (deltaX == 0 && deltaZ == 0)
        {
            const int neighbor = view.leafIndex[neighborType * kTrianglesPerType + leaf.leafZ * kCellsPerAxis + leaf.leafX];
            if (neighbor >= 0)
            {
                visit(neighbor, FacingSide(neighborType, leaf.type, false));
            }
            return;
        }

        const bool horizontal = deltaX != 0;
        const int first = horizontal ? leaf.leafZ : leaf.leafX;
        const int last = first + leaf.size;
        const int facing = FacingSide(neighborType, leaf.type, true);
        int previous = -1;
        int segment = first;
        while (segment < last)
        {
            int nextSegment = segment + 1;
            const int fineX = horizontal ? leaf.leafX + (deltaX > 0 ? leaf.size : -1) : segment;
            const int fineZ = horizontal ? segment : leaf.leafZ + (deltaZ > 0 ? leaf.size : -1);
            const GraphTileView* neighborView = &view;
            int neighborCellX = fineX;
            int neighborCellZ = fineZ;
            if (fineX < 0 || fineX >= kCellsPerAxis || fineZ < 0 || fineZ >= kCellsPerAxis)
            {
                // Increasing grid X is decreasing tileY; increasing grid Z is decreasing tileX.
                const int tileY = view.tile->tileY;
                const int tileX = view.tile->tileX;
                if (leaf.type == 0)
                {
                    neighborView = View(tileY - 1, tileX);
                    neighborCellX = 0;
                }
                else if (leaf.type == 2)
                {
                    neighborView = View(tileY + 1, tileX);
                    neighborCellX = kCellsPerAxis - 1;
                }
                else if (leaf.type == 1)
                {
                    neighborView = View(tileY, tileX - 1);
                    neighborCellZ = 0;
                }
                else
                {
                    neighborView = View(tileY, tileX + 1);
                    neighborCellZ = kCellsPerAxis - 1;
                }
            }

            if (neighborView)
            {
                int level = 0;
                int neighborX = 0;
                int neighborZ = 0;
                int size = 1;
                AdaptiveCell(*neighborView, neighborCellX, neighborCellZ, level, neighborX, neighborZ, size);
                const int triangle = neighborType * kTrianglesPerType + neighborZ * kCellsPerAxis + neighborX;
                nextSegment = std::min(last, (horizontal ? neighborZ : neighborX) + size);
                const int neighbor = neighborView->leafIndex[triangle];
                if (triangle != previous && neighbor >= 0)
                {
                    visit(neighbor, facing);
                }
                previous = triangle;
            }
            segment = nextSegment;
        }
    }

    void CollectPortals()
    {
        std::vector<std::vector<LeafPortal>> lists(leaves_.size());
        for (int index = 0; index < static_cast<int>(leaves_.size()); ++index)
        {
            const GraphLeaf& leaf = leaves_[index];
            const GraphTileView& view = views_[leaf.tile];
            const std::int64_t leafKey = LeafKey(view, leaf.triangle);
            for (int side = 0; side < 3; ++side)
            {
                ForEachSideNeighbor(leaf, side, [&](int neighborIndex, int neighborSide)
                {
                    const GraphLeaf& neighbor = leaves_[neighborIndex];
                    const std::int64_t neighborKey = LeafKey(views_[neighbor.tile], neighbor.triangle);
                    const bool owner = leaf.size < neighbor.size || (leaf.size == neighbor.size && leafKey < neighborKey);
                    if (!owner)
                    {
                        return;
                    }
                    const int* entry = kNeighbors[leaf.type][side];
                    GraphPortal portal{};
                    portal.key = static_cast<std::uint32_t>(leafKey * 4 + side + 1);
                    portal.leafA = index;
                    portal.leafB = neighborIndex;
                    portal.sideA = side;
                    portal.sideB = neighborSide;
                    portal.worldX = view.tile->originZ + (leaf.leafZ * 4 + entry[4] * leaf.size) * kGridStep / 2;
                    portal.worldY = view.tile->originX + (leaf.leafX * 4 + entry[3] * leaf.size) * kGridStep / 2;
                    const int portalIndex = static_cast<int>(portals_.size());
                    portals_.push_back(portal);
                    lists[index].push_back({portalIndex, side});
                    lists[neighborIndex].push_back({portalIndex, neighborSide});
                });
            }
        }

        leafPortalStart_.assign(leaves_.size() + 1, 0);
        for (std::size_t index = 0; index < leaves_.size(); ++index)
        {
            leafPortalStart_[index + 1] = leafPortalStart_[index] + lists[index].size();
        }
        leafPortals_.reserve(leafPortalStart_.back());
        for (const std::vector<LeafPortal>& list : lists)
        {
            leafPortals_.insert(leafPortals_.end(), list.begin(), list.end());
        }
    }

    // Search portal-to-portal inside one cluster from a source portal, stopping beyond a cost limit.
    // A reverse search finds the cost of walking from each portal to the source.
    void SearchCluster(int cluster, int source, bool reverse, double limit, std::vector<double>& distance,
        std::vector<int>& touched) const
    {
        using QueueEntry = std::pair<double, int>;
        std::priority_queue<QueueEntry, std::vector<QueueEntry>, std::greater<QueueEntry>> queue;
        distance[source] = 0.0;
        touched.push_back(source);
        queue.push({0.0, source});
        while (!queue.empty())
        {
            const auto [cost, current] = queue.top();
            queue.pop();
            if (cost > distance[current])
            {
                continue;
            }
            const GraphPortal& portal = portals_[current];
            for (int which = 0; which < 2; ++which)
            {
                const int leafIndex = which == 0 ? portal.leafA : portal.leafB;
                const int enteredSide = which == 0 ? portal.sideA : portal.sideB;
                const GraphLeaf& leaf = leaves_[leafIndex];
                if (leaf.cluster != cluster)
                {
                    continue;
                }
                for (std::size_t link = leafPortalStart_[leafIndex]; link < leafPortalStart_[leafIndex + 1]; ++link)
                {
                    const LeafPortal& next = leafPortals_[link];
                    if (next.side == enteredSide)
                    {
                        continue;
                    }
                    const GraphPortal& target = portals_[next.portal];
                    const double deltaX = target.worldX - portal.worldX;
                    const double deltaY = target.worldY - portal.worldY;
                    const double uphill = leaf.gradientX * deltaY + leaf.gradientZ * deltaX;
                    if (leaf.steep && (reverse ? uphill < 0 : uphill > 0))
                    {
                        continue;
                    }
                    const double candidate = cost + std::sqrt(deltaX * deltaX + deltaY * deltaY);
                    if (candidate <= limit && candidate < distance[next.portal])
                    {
                        if (distance[next.portal] == std::numeric_limits<double>::infinity())
                        {
                            touched.push_back(next.portal);
                        }
                        distance[next.portal] = candidate;
                        queue.push({candidate, next.portal});
                    }
                }
            }
        }
    }

    void CollectEntrances()
    {
        struct BorderPortal
        {
            int portal;
            double along;
            double half;
        };
        std::map<std::tuple<int, int, long long>, std::vector<BorderPortal>> groups;
        for (int index = 0; index < static_cast<int>(portals_.size()); ++index)
        {
            const GraphPortal& portal = portals_[index];
            const GraphLeaf& a = leaves_[portal.leafA];
            const GraphLeaf& b = leaves_[portal.leafB];
            if (a.cluster == b.cluster)
            {
                continue;
            }
            // Cluster borders are cell lines, so only a leaf's external side can lie on one.
            const bool alongWorldX = a.type == 0 || a.type == 2;
            const double along = alongWorldX ? portal.worldX : portal.worldY;
            const double perpendicular = alongWorldX ? portal.worldY : portal.worldX;
            groups[{std::min(a.cluster, b.cluster), std::max(a.cluster, b.cluster), std::llround(perpendicular * 100.0)}]
                .push_back({index, along, a.size * kGridStep});
        }

        // A border portal is represented by another one only when each can walk to the other inside both clusters with a
        // small detour. Any route crossing the border at the portal can then cross at the representative instead, so the
        // cluster graph keeps every connection of the full portal graph.
        std::vector<double> distances[4];
        for (std::vector<double>& distance : distances)
        {
            distance.assign(portals_.size(), std::numeric_limits<double>::infinity());
        }
        std::vector<int> touched;
        std::size_t represented = 0;
        Progress progress("  Border runs", groups.size());
        for (auto& entry : groups)
        {
            progress.Advance();
            const int clusters[2] = {std::get<0>(entry.first), std::get<1>(entry.first)};
            std::vector<BorderPortal>& list = entry.second;
            std::sort(list.begin(), list.end(), [](const BorderPortal& p, const BorderPortal& q) { return p.along < q.along; });
            std::size_t representative = 0;
            const auto startGroup = [&](std::size_t index)
            {
                for (std::vector<double>& distance : distances)
                {
                    for (int touchedIndex : touched)
                    {
                        distance[touchedIndex] = std::numeric_limits<double>::infinity();
                    }
                }
                touched.clear();
                representative = index;
                const double limit = kEntranceMaxSpan * kEntranceDetourFactor + kEntranceDetourAllowance;
                for (int search = 0; search < 4; ++search)
                {
                    SearchCluster(clusters[search / 2], list[index].portal, search % 2 == 1, limit, distances[search], touched);
                }
                const GraphPortal& portal = portals_[list[index].portal];
                clusterEntrances_[leaves_[portal.leafA].cluster].push_back(list[index].portal);
                clusterEntrances_[leaves_[portal.leafB].cluster].push_back(list[index].portal);
            };
            startGroup(0);
            for (std::size_t index = 1; index < list.size(); ++index)
            {
                const BorderPortal& candidate = list[index];
                const BorderPortal& first = list[representative];
                const double gap = std::abs(candidate.along - first.along);
                const double limit = gap * kEntranceDetourFactor + kEntranceDetourAllowance;
                bool joins = (candidate.along + candidate.half) - (first.along - first.half) <= kEntranceMaxSpan;
                for (int search = 0; search < 4 && joins; ++search)
                {
                    joins = distances[search][candidate.portal] <= limit;
                }
                if (joins)
                {
                    ++represented;
                }
                else
                {
                    startGroup(index);
                }
            }
        }
        for (std::vector<double>& distance : distances)
        {
            for (int touchedIndex : touched)
            {
                distance[touchedIndex] = std::numeric_limits<double>::infinity();
            }
        }
        progress.Finish();
        std::cout << "Entrances: " << represented << " border portals represented by another entrance\n";
    }

    void ComputeIntraClusterCosts()
    {
        std::vector<int> clusters;
        for (const auto& entry : clusterEntrances_)
        {
            clusters.push_back(entry.first);
            clusterEdges_[entry.first].resize(entry.second.size());
        }

        std::atomic<std::size_t> nextCluster{0};
        Progress progress("  Clusters", clusters.size());
        std::mutex errorMutex;
        std::string error;
        const auto worker = [&]()
        {
            // Each cluster is searched on its own local copy of the portal graph, so memory follows cluster size, not map size.
            std::vector<int> local;
            std::vector<std::size_t> arcStart;
            std::vector<std::pair<int, double>> arcs;
            std::vector<double> distance;
            std::vector<char> closed;
            using QueueEntry = std::pair<double, int>;
            try
            {
                for (std::size_t item = nextCluster++; item < clusters.size(); item = nextCluster++)
                {
                    progress.Advance();
                    const int cluster = clusters[item];
                    const std::vector<int>& entrances = clusterEntrances_.at(cluster);
                    std::vector<std::vector<std::pair<int, std::uint16_t>>>& edges = clusterEdges_.at(cluster);
                    const std::size_t count = entrances.size();

                    local.clear();
                    for (int leafIndex : clusterLeaves_.at(cluster))
                    {
                        for (std::size_t link = leafPortalStart_[leafIndex]; link < leafPortalStart_[leafIndex + 1]; ++link)
                        {
                            local.push_back(leafPortals_[link].portal);
                        }
                    }
                    std::sort(local.begin(), local.end());
                    local.erase(std::unique(local.begin(), local.end()), local.end());
                    const auto toLocal = [&](int portal)
                    {
                        return static_cast<int>(std::lower_bound(local.begin(), local.end(), portal) - local.begin());
                    };

                    // A move enters a leaf of the cluster through one portal and leaves through a portal on another side.
                    arcStart.assign(local.size() + 1, 0);
                    arcs.clear();
                    for (std::size_t from = 0; from < local.size(); ++from)
                    {
                        const GraphPortal& portal = portals_[local[from]];
                        for (int which = 0; which < 2; ++which)
                        {
                            const int leafIndex = which == 0 ? portal.leafA : portal.leafB;
                            const int enteredSide = which == 0 ? portal.sideA : portal.sideB;
                            const GraphLeaf& leaf = leaves_[leafIndex];
                            if (leaf.cluster != cluster)
                            {
                                continue;
                            }
                            for (std::size_t link = leafPortalStart_[leafIndex]; link < leafPortalStart_[leafIndex + 1]; ++link)
                            {
                                const LeafPortal& next = leafPortals_[link];
                                // Moving between two portals on one side would run along the leaf boundary.
                                if (next.side == enteredSide)
                                {
                                    continue;
                                }
                                const GraphPortal& target = portals_[next.portal];
                                const double deltaX = target.worldX - portal.worldX;
                                const double deltaY = target.worldY - portal.worldY;
                                if (leaf.steep && leaf.gradientX * deltaY + leaf.gradientZ * deltaX > 0)
                                {
                                    continue;
                                }
                                arcs.push_back({toLocal(next.portal), std::sqrt(deltaX * deltaX + deltaY * deltaY)});
                            }
                        }
                        arcStart[from + 1] = arcs.size();
                    }

                    std::vector<double> costs(count * count, std::numeric_limits<double>::infinity());
                    for (std::size_t source = 0; source < count; ++source)
                    {
                        distance.assign(local.size(), std::numeric_limits<double>::infinity());
                        closed.assign(local.size(), 0);
                        std::priority_queue<QueueEntry, std::vector<QueueEntry>, std::greater<QueueEntry>> queue;
                        const int start = toLocal(entrances[source]);
                        distance[start] = 0.0;
                        queue.push({0.0, start});
                        while (!queue.empty())
                        {
                            const auto [cost, current] = queue.top();
                            queue.pop();
                            if (closed[current])
                            {
                                continue;
                            }
                            closed[current] = 1;
                            for (std::size_t arc = arcStart[current]; arc < arcStart[current + 1]; ++arc)
                            {
                                const auto [next, length] = arcs[arc];
                                const double candidate = cost + length;
                                if (!closed[next] && candidate < distance[next])
                                {
                                    distance[next] = candidate;
                                    queue.push({candidate, next});
                                }
                            }
                        }
                        for (std::size_t target = 0; target < count; ++target)
                        {
                            if (target != source)
                            {
                                costs[source * count + target] = distance[toLocal(entrances[target])];
                            }
                        }
                    }

                    // Drop an edge when a route through another entrance of the cluster is nearly as cheap; the search then
                    // takes that route instead, which keeps the graph's distances within the tolerance and removes most edges.
                    for (std::size_t source = 0; source < count; ++source)
                    {
                        for (std::size_t target = 0; target < count; ++target)
                        {
                            const double direct = costs[source * count + target];
                            if (direct == std::numeric_limits<double>::infinity())
                            {
                                continue;
                            }
                            const double limit = direct + kEdgePruneAllowance + kEdgePruneFactor * direct;
                            bool redundant = false;
                            for (std::size_t middle = 0; middle < count && !redundant; ++middle)
                            {
                                const double first = costs[source * count + middle];
                                const double second = costs[middle * count + target];
                                // Both parts must be strictly shorter than the edge so replacements cannot form a cycle.
                                redundant = middle != source && middle != target && first < direct && second < direct
                                    && first + second <= limit;
                            }
                            if (!redundant)
                            {
                                const double scaled = std::max(1.0, std::round(direct * kGraphCostScale));
                                if (scaled > kGraphMaxCost)
                                {
                                    Fail(DescribeCluster(cluster) + " has an edge of " + FormatNumber(direct)
                                        + " yd; the cluster graph format stores at most " + FormatNumber(kGraphMaxCost / kGraphCostScale)
                                        + " yd per edge (kGraphMaxCost)");
                                }
                                const unsigned int encoded = static_cast<unsigned int>(scaled);
                                edges[source].push_back({static_cast<int>(target), static_cast<std::uint16_t>(encoded)});
                            }
                        }
                    }
                }
            }
            catch (const std::exception& exception)
            {
                const std::lock_guard<std::mutex> lock(errorMutex);
                error = exception.what();
            }
        };

        const unsigned int threadCount = std::max(1u, std::thread::hardware_concurrency());
        std::vector<std::thread> threads;
        for (unsigned int index = 0; index < threadCount; ++index)
        {
            threads.emplace_back(worker);
        }
        for (std::thread& thread : threads)
        {
            thread.join();
        }
        progress.Finish();
        if (!error.empty())
        {
            Fail("intra-cluster cost computation failed: " + error);
        }
    }

    // Number strongly connected components with an iterative Tarjan search; returns each node's component.
    static std::vector<int> StronglyConnectedComponents(const std::vector<std::vector<int>>& out, int& componentCount)
    {
        const int count = static_cast<int>(out.size());
        std::vector<int> order(count, -1);
        std::vector<int> low(count, 0);
        std::vector<int> component(count, -1);
        std::vector<int> stack;
        std::vector<char> onStack(count, 0);
        std::vector<std::pair<int, std::size_t>> calls;
        int nextOrder = 0;
        componentCount = 0;
        for (int root = 0; root < count; ++root)
        {
            if (order[root] != -1)
            {
                continue;
            }
            order[root] = low[root] = nextOrder++;
            stack.push_back(root);
            onStack[root] = 1;
            calls.push_back({root, 0});
            while (!calls.empty())
            {
                auto& [node, next] = calls.back();
                if (next < out[node].size())
                {
                    const int target = out[node][next++];
                    if (order[target] == -1)
                    {
                        order[target] = low[target] = nextOrder++;
                        stack.push_back(target);
                        onStack[target] = 1;
                        calls.push_back({target, 0});
                    }
                    else if (onStack[target])
                    {
                        low[node] = std::min(low[node], order[target]);
                    }
                    continue;
                }

                const int finished = node;
                if (low[finished] == order[finished])
                {
                    int member;
                    do
                    {
                        member = stack.back();
                        stack.pop_back();
                        onStack[member] = 0;
                        component[member] = componentCount;
                    } while (member != finished);
                    ++componentCount;
                }
                calls.pop_back();
                if (!calls.empty())
                {
                    low[calls.back().first] = std::min(low[calls.back().first], low[finished]);
                }
            }
        }
        return component;
    }

    // Steep terrain makes many moves one-way, so reachability is directed. The largest strongly connected groups of
    // entrances become hubs, and each entrance records which hubs it can reach and which hubs can reach it. A query whose
    // origin reaches a hub that reaches its destination is certain to have a route; otherwise every route avoids all hubs.
    void ComputeHubReachability()
    {
        std::unordered_map<int, int> nodeOf;
        std::vector<int> portalOf;
        std::vector<std::vector<int>> out;
        const auto node = [&](int portal)
        {
            const auto [entry, inserted] = nodeOf.emplace(portal, static_cast<int>(portalOf.size()));
            if (inserted)
            {
                portalOf.push_back(portal);
                out.emplace_back();
            }
            return entry->second;
        };
        for (const auto& [cluster, entrances] : clusterEntrances_)
        {
            const auto& edges = clusterEdges_.at(cluster);
            for (std::size_t source = 0; source < entrances.size(); ++source)
            {
                const int from = node(entrances[source]);
                for (const auto& edge : edges[source])
                {
                    // Number the target first: numbering a new node grows out, which would invalidate out[from].
                    const int to = node(entrances[edge.first]);
                    out[from].push_back(to);
                }
            }
        }

        const int count = static_cast<int>(out.size());
        std::vector<std::vector<int>> in(count);
        for (int from = 0; from < count; ++from)
        {
            for (int to : out[from])
            {
                in[to].push_back(from);
            }
        }
        int componentCount = 0;
        const std::vector<int> component = StronglyConnectedComponents(out, componentCount);
        std::vector<int> sizes(componentCount, 0);
        for (int index = 0; index < count; ++index)
        {
            ++sizes[component[index]];
        }
        std::vector<int> ranked(componentCount);
        for (int index = 0; index < componentCount; ++index)
        {
            ranked[index] = index;
        }
        std::stable_sort(ranked.begin(), ranked.end(), [&](int left, int right) { return sizes[left] > sizes[right]; });

        std::vector<std::uint16_t> reaches(count, 0);
        std::vector<std::uint16_t> reachedBy(count, 0);
        std::vector<int> seen(count, -1);
        std::size_t hubNodes = 0;
        const int hubCount = std::min(kReachabilityHubs, componentCount);
        for (int hub = 0; hub < hubCount; ++hub)
        {
            const std::uint16_t bit = static_cast<std::uint16_t>(1u << hub);
            hubNodes += sizes[ranked[hub]];
            for (int direction = 0; direction < 2; ++direction)
            {
                const std::vector<std::vector<int>>& adjacency = direction == 0 ? out : in;
                std::vector<std::uint16_t>& masks = direction == 0 ? reachedBy : reaches;
                const int stamp = hub * 2 + direction;
                std::vector<int> queue;
                for (int index = 0; index < count; ++index)
                {
                    if (component[index] == ranked[hub])
                    {
                        seen[index] = stamp;
                        queue.push_back(index);
                    }
                }
                for (std::size_t head = 0; head < queue.size(); ++head)
                {
                    masks[queue[head]] |= bit;
                    for (int next : adjacency[queue[head]])
                    {
                        if (seen[next] != stamp)
                        {
                            seen[next] = stamp;
                            queue.push_back(next);
                        }
                    }
                }
            }
        }
        for (int index = 0; index < count; ++index)
        {
            hubMasks_[portalOf[index]] = {reaches[index], reachedBy[index]};
        }
        std::cout << "Reachability: " << count << " entrances in " << componentCount << " strongly connected groups; "
            << hubCount << " hubs hold " << hubNodes << " entrances\n";
    }

    static void PutU16(std::vector<std::uint8_t>& bytes, unsigned int value)
    {
        bytes.push_back(static_cast<std::uint8_t>(value & 0xFF));
        bytes.push_back(static_cast<std::uint8_t>((value >> 8) & 0xFF));
    }

    static void PutU32(std::vector<std::uint8_t>& bytes, std::uint32_t value)
    {
        for (int shift = 0; shift < 32; shift += 8)
        {
            bytes.push_back(static_cast<std::uint8_t>((value >> shift) & 0xFF));
        }
    }

    void EncodeTiles()
    {
        std::size_t entranceCount = 0;
        std::size_t edgeCount = 0;
        std::size_t byteCount = 0;
        std::size_t largestCluster = 0;
        for (GraphTileView& view : views_)
        {
            // Layout: 16 uint32 cluster offsets, then per cluster: uint16 entrance count, uint32 portal keys, per entrance
            // uint16 hubs it reaches and uint16 hubs reaching it, and per entrance a uint16 edge count followed by 3-byte
            // edges: target entrance index + cost in eighths of a yard * 512, little-endian.
            std::vector<std::uint8_t>& bytes = view.tile->clusterGraph;
            bytes.assign(kClustersPerTile * 4, 0);
            const int tileIndex = view.tile->tileY * 64 + view.tile->tileX;
            for (int local = 0; local < kClustersPerTile; ++local)
            {
                const std::uint32_t offset = static_cast<std::uint32_t>(bytes.size());
                for (int shift = 0; shift < 32; shift += 8)
                {
                    bytes[local * 4 + shift / 8] = static_cast<std::uint8_t>((offset >> shift) & 0xFF);
                }
                const int cluster = tileIndex * kClustersPerTile + local;
                const auto entrances = clusterEntrances_.find(cluster);
                if (entrances == clusterEntrances_.end())
                {
                    PutU16(bytes, 0);
                    continue;
                }
                if (entrances->second.size() > kGraphMaxEntrances)
                {
                    Fail(DescribeCluster(cluster) + " has " + std::to_string(entrances->second.size())
                        + " entrances; the cluster graph format allows at most " + std::to_string(kGraphMaxEntrances)
                        + " per cluster (kGraphMaxEntrances)");
                }
                PutU16(bytes, static_cast<unsigned int>(entrances->second.size()));
                for (int portal : entrances->second)
                {
                    PutU32(bytes, portals_[portal].key);
                }
                for (int portal : entrances->second)
                {
                    const auto& masks = hubMasks_.at(portal);
                    PutU16(bytes, masks.first);
                    PutU16(bytes, masks.second);
                }
                const auto& edges = clusterEdges_.at(cluster);
                for (const auto& row : edges)
                {
                    PutU16(bytes, static_cast<unsigned int>(row.size()));
                    for (const auto& edge : row)
                    {
                        const std::uint32_t packed = static_cast<std::uint32_t>(edge.first)
                            + (static_cast<std::uint32_t>(edge.second) << kGraphTargetBits);
                        for (int shift = 0; shift < 24; shift += 8)
                        {
                            bytes.push_back(static_cast<std::uint8_t>((packed >> shift) & 0xFF));
                        }
                    }
                    edgeCount += row.size();
                }
                entranceCount += entrances->second.size();
                largestCluster = std::max(largestCluster, entrances->second.size());
            }
            byteCount += bytes.size();
        }
        std::cout << "Graph: " << leaves_.size() << " leaves, " << portals_.size() << " portals, "
            << clusterLeaves_.size() << " clusters, " << entranceCount << " cluster entrances (largest cluster "
            << largestCluster << "), " << edgeCount << " intra-cluster edges, " << byteCount << " bytes\n";
    }
};

bool IsEmptyGeometryError(const std::exception& exception)
{
    return std::string(exception.what()) == "input OBJ contains no vertices or no triangle faces";
}

void CompileSingleTile(const Options& options)
{
    const CompiledTile tile = CompileTile(options.input);
    WriteLuaFile(options.output, options, tile);
    PrintTileReport(options, tile, options.output);
}

void CompileMap(const Options& options)
{
    static const std::regex filenamePattern(R"(^adt_([0-9]+)_([0-9]+)\.obj$)");
    std::vector<fs::path> inputs;
    for (const fs::directory_entry& entry : fs::directory_iterator(options.mapInput))
    {
        if (entry.is_regular_file() && std::regex_match(entry.path().filename().string(), filenamePattern))
        {
            inputs.push_back(entry.path());
        }
    }
    std::sort(inputs.begin(), inputs.end());
    if (inputs.empty())
    {
        Fail("no adt_<tileY>_<tileX>.obj files found in " + options.mapInput.string());
    }

    std::vector<CompiledTile> tiles(inputs.size());
    std::vector<std::string> errors(inputs.size());
    std::vector<char> empty(inputs.size(), 0);
    std::atomic<std::size_t> nextInput{0};
    Progress progress("Compiling tiles", inputs.size());
    const auto worker = [&]()
    {
        for (std::size_t index = nextInput++; index < inputs.size(); index = nextInput++)
        {
            try
            {
                tiles[index] = CompileTile(inputs[index]);
                progress.Advance();
            }
            catch (const std::exception& exception)
            {
                if (IsEmptyGeometryError(exception))
                {
                    empty[index] = 1;
                }
                else
                {
                    errors[index] = inputs[index].string() + ": " + exception.what();
                }
            }
        }
    };
    const unsigned int threadCount = std::max(1u, std::thread::hardware_concurrency());
    std::vector<std::thread> threads;
    for (unsigned int index = 0; index < threadCount; ++index)
    {
        threads.emplace_back(worker);
    }
    for (std::thread& thread : threads)
    {
        thread.join();
    }
    progress.Finish();
    for (const std::string& error : errors)
    {
        if (!error.empty())
        {
            Fail(error);
        }
    }

    std::vector<CompiledTile> compiled;
    for (std::size_t index = 0; index < inputs.size(); ++index)
    {
        if (empty[index])
        {
            std::cout << "Skipping empty terrain tile: " << inputs[index].string() << '\n';
        }
        else
        {
            compiled.push_back(std::move(tiles[index]));
        }
    }

    MapGraphBuilder(compiled).Build();

    Progress writing("Writing tiles", compiled.size());
    for (const CompiledTile& tile : compiled)
    {
        writing.Advance();
        const fs::path output = options.mapOutput / ("tile_" + std::to_string(tile.tileY) + "_" + std::to_string(tile.tileX) + ".lua");
        const fs::path temporary = output.string() + ".tmp";
        WriteLuaFile(temporary, options, tile);
        fs::rename(temporary, output);
        std::cout << "Output: " << output.string() << '\n' << std::flush;
    }
    writing.Finish();
    std::cout << "Compiled " << compiled.size() << " tiles\n";
}

} // namespace

int main(int argc, char** argv)
{
    try
    {
        const Options options = ParseArguments(argc, argv);
        if (!options.sourceOutput.empty())
        {
            WriteSourceFile(options);
        }
        else if (options.mapInput.empty())
        {
            CompileSingleTile(options);
        }
        else
        {
            CompileMap(options);
        }
        return 0;
    }
    catch (const std::exception& exception)
    {
        std::cerr << "navmesh_compile: " << exception.what() << '\n';
        return 1;
    }
}
