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
#include <iterator>
#include <limits>
#include <map>
#include <memory>
#include <mutex>
#include <queue>
#include <regex>
#include <unordered_map>
#include <sstream>
#include <stdexcept>
#include <string>
#include <thread>
#include <tuple>
#include <unordered_set>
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

// Placed-object obstacles. The player's collision radius and height are read per version from the export's DB2 tables
// (ReadPlayerSize); the values below are not in client data. Sources are recorded in docs/player-movement.md.
constexpr double kStepHeight = 1.15; // Yards a player walks up without jumping: between the highest rise walked in game (1.134) and the lowest blocked (1.169).
constexpr int kRasterPerCell = 16; // Obstacle samples per cell side: kGridStep / 8, about 0.26 yd, as the emulators' voxel.
constexpr int kRasterSide = kCellsPerAxis * kRasterPerCell; // Obstacle samples per tile side.
constexpr double kRasterStep = kTileSize / kRasterSide; // Yards between obstacle samples.
constexpr double kPlacementOffset = 17066.666666666666; // Placement PositionX and PositionZ are this minus terrain X and Z.
constexpr double kSnapSearchLimit = 512.0; // Yards searched for a present triangle when reporting the endpoint snap radius.
constexpr int kSnapWorstSites = 10; // Farthest carved triangles listed by the snap report.
const char* const kPlayerRaceFlags = "0x600000"; // ChrRaces.Flags bits set exactly on the playable races (see ReadPlayerSize).
constexpr unsigned long kPlayerRaceFlagMask = 0x600000;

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
    int mapID = -1;
    std::string sourceProduct;
    std::string sourceBuild;
    std::string obstacleRule = "medial"; // none, any, medial or centroid; see docs/navmesh-compiler.md#obstacles.
    fs::path obstacleDebug;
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
        "                  --source-product <product> --source-build <build>\n"
        "  navmesh_compile --map-input <map-dir> --map-output <data-map-dir> --map-id <id>\n"
        "                  --source-product <product> --source-build <build>\n"
        "Options for both forms:\n"
        "  --obstacle-rule none|any|medial|centroid   how placed-object collision carves\n"
        "                  fine triangles (default medial; none compiles terrain only)\n"
        "  --obstacle-debug <dir>   write each tile's blocked-sample bitmap, and in the\n"
        "                  tile form an OBJ of its placed collision and carved triangles\n"
        "\n"
        "The map form compiles every adt_<Y>_<X>.obj in the directory and adds the\n"
        "hierarchical search graph, which needs all tiles of the map at once.\n"
        "Every tile records the source product and build it was compiled from.\n"
        "The player's collision size is read from the DB2 CSVs at the version root,\n"
        "two folders above the map directory.\n";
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
            else if (argument == "--obstacle-rule")
            {
                if (value != "none" && value != "any" && value != "medial" && value != "centroid")
                {
                    Fail("--obstacle-rule must be none, any, medial or centroid");
                }
                options.obstacleRule = value;
            }
            else if (argument == "--obstacle-debug")
            {
                options.obstacleDebug = value;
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
    if (tileMode == mapMode
        || (tileMode && (options.input.empty() || options.output.empty()))
        || (mapMode && (options.mapInput.empty() || options.mapOutput.empty()))
        || options.mapID < 0 || options.sourceProduct.empty() || options.sourceBuild.empty())
    {
        Fail("use exactly one of the tile or map forms, with all of its arguments\n" + Usage());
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
    std::vector<Face>& faces,
    bool allowEmpty = false)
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
                Fail("invalid vertex at line " + std::to_string(lineNumber) + " of " + inputPath.string());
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
    if (!allowEmpty && (vertices.empty() || faces.empty()))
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
    const std::vector<bool>& blockedCells,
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

    // A cell holding a blocked obstacle sample never merges, so merged leaves stay entirely free.
    const auto blockIsFlat = [&](int cellX, int cellZ, int size)
    {
        if (size == 1 && !blockedCells.empty() && blockedCells[cellZ * kCellsPerAxis + cellX])
        {
            return false;
        }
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

//----------------------------------------------------------------------------------------------------------------------
// Placed-object obstacles.
//
// Every collision mesh placed by the map's placement CSVs is transformed into the exported terrain frame (X, height, Z).
// Each tile is sampled on a kRasterStep raster: a sample is blocked when collision within the player's radius of it rises
// into the headroom band (ground + step height, ground + player height]. Blocked samples then carve fine triangles under
// the chosen rule; carved triangles are coded absent, so the data format does not change.
//----------------------------------------------------------------------------------------------------------------------

/// A semicolon-delimited export CSV. Fields may be double-quoted, with "" for a quote.
struct CsvTable
{
    fs::path path;
    std::vector<std::string> header;
    std::vector<std::vector<std::string>> rows;

    std::size_t Column(const std::string& name) const
    {
        for (std::size_t index = 0; index < header.size(); ++index)
        {
            if (header[index] == name)
            {
                return index;
            }
        }
        Fail("column " + name + " missing from " + path.string());
    }
};

CsvTable ReadCsv(const fs::path& path)
{
    std::ifstream input(path, std::ios::binary);
    if (!input)
    {
        Fail("unable to open " + path.string());
    }
    const std::string text((std::istreambuf_iterator<char>(input)), std::istreambuf_iterator<char>());
    CsvTable table;
    table.path = path;
    std::vector<std::string> row;
    std::string field;
    bool quoted = false;
    const auto endRow = [&]()
    {
        row.push_back(std::move(field));
        field.clear();
        if (row.size() > 1 || !row[0].empty())
        {
            if (table.header.empty())
            {
                table.header = std::move(row);
            }
            else
            {
                table.rows.push_back(std::move(row));
            }
        }
        row.clear();
    };
    std::size_t index = text.compare(0, 3, "\xEF\xBB\xBF") == 0 ? 3 : 0;
    for (; index < text.size(); ++index)
    {
        const char character = text[index];
        if (quoted)
        {
            if (character != '"')
            {
                field += character;
            }
            else if (index + 1 < text.size() && text[index + 1] == '"')
            {
                field += '"';
                ++index;
            }
            else
            {
                quoted = false;
            }
        }
        else if (character == '"')
        {
            quoted = true;
        }
        else if (character == ';')
        {
            row.push_back(std::move(field));
            field.clear();
        }
        else if (character == '\n')
        {
            endRow();
        }
        else if (character != '\r')
        {
            field += character;
        }
    }
    if (!field.empty() || !row.empty())
    {
        endRow();
    }
    if (table.header.empty())
    {
        Fail("CSV has no header: " + path.string());
    }
    for (const std::vector<std::string>& values : table.rows)
    {
        if (values.size() != table.header.size())
        {
            Fail("CSV row has " + std::to_string(values.size()) + " fields instead of " + std::to_string(table.header.size())
                + ": " + path.string());
        }
    }
    return table;
}

double ParseCsvNumber(const CsvTable& table, const std::vector<std::string>& row, std::size_t column)
{
    const std::string& text = row[column];
    std::size_t consumed = 0;
    double value = 0.0;
    try
    {
        value = std::stod(text, &consumed);
    }
    catch (const std::exception&)
    {
        consumed = 0;
    }
    if (text.empty() || consumed != text.size() || !IsFinite(value))
    {
        Fail("invalid number \"" + text + "\" in column " + table.header[column] + " of " + table.path.string());
    }
    return value;
}

/// Map each row's ID column to its row index.
std::unordered_map<long long, std::size_t> IndexRowsById(const CsvTable& table)
{
    const std::size_t column = table.Column("ID");
    std::unordered_map<long long, std::size_t> index;
    for (std::size_t row = 0; row < table.rows.size(); ++row)
    {
        index[static_cast<long long>(ParseCsvNumber(table, table.rows[row], column))] = row;
    }
    return index;
}

/// The player's collision cylinder, taken from the largest playable race and sex.
struct PlayerSize
{
    double radius = 0.0;
    double height = 0.0;
};

// Read the player's collision size from the version's DB2 CSVs: playable races are the ChrRaces rows whose Flags hold
// kPlayerRaceFlagMask (an inferred rule: in wowf/1.60.1.71346 it selects exactly the playable races), then
// ChrRaceXChrModel -> ChrModel.DisplayID -> CreatureDisplayInfo.ModelID -> CreatureModelData collision, with both scales.
PlayerSize ReadPlayerSize(const fs::path& versionRoot)
{
    const auto load = [&](const char* name)
    {
        return ReadCsv(versionRoot / (std::string(name) + "-enUS.csv"));
    };
    const CsvTable races = load("ChrRaces");
    const CsvTable links = load("ChrRaceXChrModel");
    const CsvTable models = load("ChrModel");
    const CsvTable displays = load("CreatureDisplayInfo");
    const CsvTable modelData = load("CreatureModelData");
    const std::unordered_map<long long, std::size_t> modelRows = IndexRowsById(models);
    const std::unordered_map<long long, std::size_t> displayRows = IndexRowsById(displays);
    const std::unordered_map<long long, std::size_t> modelDataRows = IndexRowsById(modelData);
    const auto find = [](const std::unordered_map<long long, std::size_t>& rows, const CsvTable& table, double id)
    {
        const auto found = rows.find(static_cast<long long>(id));
        if (found == rows.end())
        {
            Fail("ID " + std::to_string(static_cast<long long>(id)) + " missing from " + table.path.string());
        }
        return found->second;
    };

    const std::size_t raceID = races.Column("ID");
    const std::size_t raceName = races.Column("Name_lang");
    const std::size_t raceFlags = races.Column("Flags");
    const std::size_t linkRace = links.Column("ChrRacesID");
    const std::size_t linkModel = links.Column("ChrModelID");
    const std::size_t linkSex = links.Column("Sex");
    const std::size_t modelDisplay = models.Column("DisplayID");
    const std::size_t displayModel = displays.Column("ModelID");
    const std::size_t displayScale = displays.Column("CreatureModelScale");
    const std::size_t dataWidth = modelData.Column("CollisionWidth");
    const std::size_t dataHeight = modelData.Column("CollisionHeight");
    const std::size_t dataScale = modelData.Column("ModelScale");

    PlayerSize size;
    std::string radiusSource;
    std::string heightSource;
    std::string names;
    for (const std::vector<std::string>& race : races.rows)
    {
        const auto flags = static_cast<unsigned long>(static_cast<long long>(ParseCsvNumber(races, race, raceFlags)) & 0xFFFFFFFFll);
        if ((flags & kPlayerRaceFlagMask) != kPlayerRaceFlagMask)
        {
            continue;
        }
        const double id = ParseCsvNumber(races, race, raceID);
        names += (names.empty() ? "" : ", ") + race[raceName];
        bool linked = false;
        for (const std::vector<std::string>& link : links.rows)
        {
            if (ParseCsvNumber(links, link, linkRace) != id)
            {
                continue;
            }
            linked = true;
            const std::vector<std::string>& model = models.rows[find(modelRows, models, ParseCsvNumber(links, link, linkModel))];
            const std::vector<std::string>& display = displays.rows[find(displayRows, displays, ParseCsvNumber(models, model, modelDisplay))];
            const std::vector<std::string>& data = modelData.rows[find(modelDataRows, modelData, ParseCsvNumber(displays, display, displayModel))];
            const double scale = ParseCsvNumber(displays, display, displayScale) * ParseCsvNumber(modelData, data, dataScale);
            if (!(scale > 0.0))
            {
                Fail("non-positive model scale for race " + race[raceName]);
            }
            const double radius = ParseCsvNumber(modelData, data, dataWidth) * scale / 2.0;
            const double height = ParseCsvNumber(modelData, data, dataHeight) * scale;
            const std::string source = race[raceName] + (ParseCsvNumber(links, link, linkSex) == 0.0 ? " male" : " female");
            if (radius > size.radius)
            {
                size.radius = radius;
                radiusSource = source;
            }
            if (height > size.height)
            {
                size.height = height;
                heightSource = source;
            }
        }
        if (!linked)
        {
            Fail("playable race " + race[raceName] + " has no ChrRaceXChrModel row in " + links.path.string());
        }
    }
    if (names.empty())
    {
        Fail(std::string("no ChrRaces row has Flags ") + kPlayerRaceFlags + " in " + races.path.string()
            + "; revisit the playable race rule in ReadPlayerSize");
    }
    if (!(size.radius > 0.0) || !(size.height > kStepHeight))
    {
        Fail("player collision size read from " + versionRoot.string() + " is not usable");
    }
    std::cout << "Playable races (ChrRaces.Flags " << kPlayerRaceFlags << "): " << names << '\n'
        << "Player radius: " << size.radius << " yd (" << radiusSource << "), height: " << size.height << " yd ("
        << heightSource << ")\n";
    return size;
}

using Mat3 = std::array<double, 9>; // Row-major.

Mat3 MatMul(const Mat3& a, const Mat3& b)
{
    Mat3 result{};
    for (int row = 0; row < 3; ++row)
    {
        for (int column = 0; column < 3; ++column)
        {
            result[row * 3 + column] = a[row * 3] * b[column] + a[row * 3 + 1] * b[3 + column] + a[row * 3 + 2] * b[6 + column];
        }
    }
    return result;
}

Vec3 MatApply(const Mat3& m, const Vec3& v)
{
    return {m[0] * v.x + m[1] * v.y + m[2] * v.z, m[3] * v.x + m[4] * v.y + m[5] * v.z, m[6] * v.x + m[7] * v.y + m[8] * v.z};
}

Mat3 Rotation(int axis, double degrees)
{
    const double radians = degrees * (3.14159265358979323846 / 180.0);
    const double c = std::cos(radians);
    const double s = std::sin(radians);
    switch (axis)
    {
    case 0:
        return {1, 0, 0, 0, c, -s, 0, s, c};
    case 1:
        return {c, 0, s, 0, 1, 0, -s, 0, c};
    default:
        return {c, -s, 0, s, c, 0, 0, 0, 1};
    }
}

Mat3 Scaled(Mat3 m, double scale)
{
    for (double& value : m)
    {
        value *= scale;
    }
    return m;
}

// Model OBJ vertices are (x, z, -y) of the native Z-up model frame; the terrain frame is (x, z, -y) of the Z-up world frame.
const Mat3 kObjToNative = {1, 0, 0, 0, 0, -1, 0, 1, 0};
const Mat3 kWorldToTerrain = {1, 0, 0, 0, 0, 1, 0, -1, 0};

/// A collision mesh, loaded once and shared by every placement of it.
struct CollisionMesh
{
    std::vector<Vec3> vertices;
    std::vector<Face> faces;
};

/// One placed collision mesh: terrain = transform * OBJ vertex + offset.
struct PlacedInstance
{
    const CollisionMesh* mesh = nullptr;
    Mat3 transform{};
    Vec3 offset{};
    double minX = 0.0;
    double maxX = 0.0;
    double minY = 0.0;
    double minZ = 0.0;
    double maxZ = 0.0;
    bool m2 = false; // An ADT M2 row, used by the transform calibration statistic.
};

/// Every placed collision mesh of a map, bucketed by the tiles whose raster they can reach.
class ObstacleSet
{
public:
    PlayerSize player;
    std::string rule;
    fs::path debugDirectory;
    bool debugMeshes = false;
    std::vector<PlacedInstance> instances;
    std::unordered_map<int, std::vector<std::uint32_t>> tileInstances; // tileY * 64 + tileX to instance indices.

    void Load(const std::vector<fs::path>& placementFiles)
    {
        struct Pending
        {
            fs::path physics;
            Mat3 transform;
            Vec3 offset;
            bool m2;
        };
        std::vector<Pending> pending;
        std::unordered_set<std::string> seen;
        std::unordered_map<std::string, bool> exists;
        std::size_t rows = 0;
        std::size_t duplicates = 0;
        std::size_t noCollision = 0;
        std::size_t doodadRows = 0;
        std::size_t doodadNoCollision = 0;
        std::size_t expandedWMOs = 0;
        const auto fileExists = [&](const fs::path& path)
        {
            const auto found = exists.find(path.string());
            if (found != exists.end())
            {
                return found->second;
            }
            const bool result = fs::exists(path);
            exists.emplace(path.string(), result);
            return result;
        };
        const auto resolve = [](const fs::path& csv, const std::string& modelFile)
        {
            std::string relative = modelFile;
            std::replace(relative.begin(), relative.end(), '\\', '/');
            return (csv.parent_path() / relative).lexically_normal();
        };
        const auto withSuffix = [](const fs::path& model, const std::string& suffix)
        {
            std::string text = model.string();
            if (text.size() < 4 || text.compare(text.size() - 4, 4, ".obj") != 0)
            {
                Fail("placement model is not an .obj file: " + text);
            }
            return fs::path(text.substr(0, text.size() - 4) + suffix);
        };

        for (const fs::path& file : placementFiles)
        {
            const CsvTable table = ReadCsv(file);
            const std::size_t modelColumn = table.Column("ModelFile");
            const std::size_t xColumn = table.Column("PositionX");
            const std::size_t yColumn = table.Column("PositionY");
            const std::size_t zColumn = table.Column("PositionZ");
            const std::size_t rotationX = table.Column("RotationX");
            const std::size_t rotationY = table.Column("RotationY");
            const std::size_t rotationZ = table.Column("RotationZ");
            const std::size_t scaleColumn = table.Column("ScaleFactor");
            const std::size_t idColumn = table.Column("ModelId");
            const std::size_t typeColumn = table.Column("Type");
            for (const std::vector<std::string>& row : table.rows)
            {
                ++rows;
                if (!seen.insert(row[typeColumn] + ":" + row[idColumn]).second)
                {
                    ++duplicates;
                    continue;
                }
                // wow.export's Blender convention: scale, then Euler (RotationZ, RotationX, RotationY + 90) in XYZ order.
                const Mat3 rotation = MatMul(Rotation(2, ParseCsvNumber(table, row, rotationY) + 90.0),
                    MatMul(Rotation(1, ParseCsvNumber(table, row, rotationX)), Rotation(0, ParseCsvNumber(table, row, rotationZ))));
                const Mat3 world = Scaled(rotation, ParseCsvNumber(table, row, scaleColumn));
                const Vec3 location{kPlacementOffset - ParseCsvNumber(table, row, xColumn),
                    -(kPlacementOffset - ParseCsvNumber(table, row, zColumn)), ParseCsvNumber(table, row, yColumn)};
                const fs::path model = resolve(file, row[modelColumn]);
                const fs::path physics = withSuffix(model, ".phys.obj");
                if (fileExists(physics))
                {
                    pending.push_back({physics, MatMul(kWorldToTerrain, MatMul(world, kObjToNative)),
                        MatApply(kWorldToTerrain, location), row[typeColumn] == "m2"});
                }
                else
                {
                    ++noCollision;
                }
                if (row[typeColumn] != "wmo")
                {
                    continue;
                }

                // A WMO's collision mesh excludes its doodads; place them from the set's CSV when one was exported.
                const fs::path doodads = withSuffix(model, "_ModelPlacementInformation.csv");
                if (!fileExists(doodads))
                {
                    continue;
                }
                ++expandedWMOs;
                const CsvTable doodadTable = ReadCsv(doodads);
                const std::size_t doodadModel = doodadTable.Column("ModelFile");
                const std::array<std::size_t, 3> doodadPosition = {doodadTable.Column("PositionX"), doodadTable.Column("PositionY"),
                    doodadTable.Column("PositionZ")};
                const std::array<std::size_t, 4> doodadRotation = {doodadTable.Column("RotationW"), doodadTable.Column("RotationX"),
                    doodadTable.Column("RotationY"), doodadTable.Column("RotationZ")};
                const std::size_t doodadScale = doodadTable.Column("ScaleFactor");
                for (const std::vector<std::string>& doodad : doodadTable.rows)
                {
                    ++doodadRows;
                    const fs::path doodadPhysics = withSuffix(resolve(doodads, doodad[doodadModel]), ".phys.obj");
                    if (!fileExists(doodadPhysics))
                    {
                        ++doodadNoCollision;
                        continue;
                    }
                    const double w = ParseCsvNumber(doodadTable, doodad, doodadRotation[0]);
                    const double x = ParseCsvNumber(doodadTable, doodad, doodadRotation[1]);
                    const double y = ParseCsvNumber(doodadTable, doodad, doodadRotation[2]);
                    const double z = ParseCsvNumber(doodadTable, doodad, doodadRotation[3]);
                    const Mat3 quaternion = {
                        1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w),
                        2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w),
                        2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y),
                    };
                    const Vec3 position{ParseCsvNumber(doodadTable, doodad, doodadPosition[0]),
                        ParseCsvNumber(doodadTable, doodad, doodadPosition[1]), ParseCsvNumber(doodadTable, doodad, doodadPosition[2])};
                    const Vec3 placed = MatApply(world, position);
                    const Vec3 doodadLocation{placed.x + location.x, placed.y + location.y, placed.z + location.z};
                    const Mat3 local = Scaled(quaternion, ParseCsvNumber(doodadTable, doodad, doodadScale));
                    pending.push_back({doodadPhysics, MatMul(kWorldToTerrain, MatMul(world, MatMul(local, kObjToNative))),
                        MatApply(kWorldToTerrain, doodadLocation), false});
                }
            }
        }

        LoadMeshes(pending);
        std::size_t empty = 0;
        std::size_t triangles = 0;
        for (const Pending& entry : pending)
        {
            const CollisionMesh* mesh = meshes_.at(entry.physics.string()).get();
            if (mesh->faces.empty())
            {
                ++empty;
                continue;
            }
            PlacedInstance instance;
            instance.mesh = mesh;
            instance.transform = entry.transform;
            instance.offset = entry.offset;
            instance.m2 = entry.m2;
            instance.minX = instance.minY = instance.minZ = std::numeric_limits<double>::infinity();
            instance.maxX = instance.maxZ = -std::numeric_limits<double>::infinity();
            for (const Vec3& vertex : mesh->vertices)
            {
                const Vec3 point = Place(instance, vertex);
                instance.minX = std::min(instance.minX, point.x);
                instance.maxX = std::max(instance.maxX, point.x);
                instance.minY = std::min(instance.minY, point.y);
                instance.minZ = std::min(instance.minZ, point.z);
                instance.maxZ = std::max(instance.maxZ, point.z);
            }
            triangles += mesh->faces.size();
            const auto index = static_cast<std::uint32_t>(instances.size());
            instances.push_back(instance);

            // A tile's raster reaches up to the player radius past its edge.
            const double reach = player.radius + kRasterStep;
            const int firstTileY = std::max(0, 31 - static_cast<int>(std::floor((instance.maxX + reach) / kTileSize)));
            const int lastTileY = std::min(63, 31 - static_cast<int>(std::floor((instance.minX - reach) / kTileSize)));
            const int firstTileX = std::max(0, 31 - static_cast<int>(std::floor((instance.maxZ + reach) / kTileSize)));
            const int lastTileX = std::min(63, 31 - static_cast<int>(std::floor((instance.minZ - reach) / kTileSize)));
            for (int tileY = firstTileY; tileY <= lastTileY; ++tileY)
            {
                for (int tileX = firstTileX; tileX <= lastTileX; ++tileX)
                {
                    tileInstances[tileY * 64 + tileX].push_back(index);
                }
            }
        }
        std::cout << "Placements: " << rows << " rows, " << duplicates << " duplicates, " << noCollision
            << " without a collision mesh; " << expandedWMOs << " WMOs expanded into " << doodadRows << " doodads ("
            << doodadNoCollision << " without a collision mesh); " << instances.size() << " placed collision meshes ("
            << empty << " empty skipped), " << triangles << " triangles, " << meshes_.size() << " distinct meshes\n";
    }

    static Vec3 Place(const PlacedInstance& instance, const Vec3& vertex)
    {
        const Vec3 point = MatApply(instance.transform, vertex);
        return {point.x + instance.offset.x, point.y + instance.offset.y, point.z + instance.offset.z};
    }

private:
    std::unordered_map<std::string, std::unique_ptr<CollisionMesh>> meshes_;

    template <typename PendingList>
    void LoadMeshes(const PendingList& pending)
    {
        std::vector<std::string> paths;
        for (const auto& entry : pending)
        {
            if (meshes_.emplace(entry.physics.string(), nullptr).second)
            {
                paths.push_back(entry.physics.string());
            }
        }
        std::vector<std::unique_ptr<CollisionMesh>> loaded(paths.size());
        std::vector<std::string> errors(paths.size());
        std::atomic<std::size_t> next{0};
        Progress progress("Loading collision meshes", paths.size());
        const auto worker = [&]()
        {
            for (std::size_t index = next++; index < paths.size(); index = next++)
            {
                try
                {
                    auto mesh = std::make_unique<CollisionMesh>();
                    ReadOBJ(paths[index], mesh->vertices, mesh->faces, true);
                    loaded[index] = std::move(mesh);
                }
                catch (const std::exception& exception)
                {
                    errors[index] = exception.what();
                }
                progress.Advance();
            }
        };
        std::vector<std::thread> threads;
        for (unsigned int index = 0; index < std::max(1u, std::thread::hardware_concurrency()); ++index)
        {
            threads.emplace_back(worker);
        }
        for (std::thread& thread : threads)
        {
            thread.join();
        }
        progress.Finish();
        for (std::size_t index = 0; index < paths.size(); ++index)
        {
            if (!errors[index].empty())
            {
                Fail(errors[index]);
            }
            meshes_[paths[index]] = std::move(loaded[index]);
        }
    }
};

// Version root of an export map directory (<root>/maps/<map>).
fs::path VersionRootOfMap(const fs::path& mapDirectory)
{
    fs::path path = fs::absolute(mapDirectory).lexically_normal();
    if (path.filename().empty())
    {
        path = path.parent_path();
    }
    return path.parent_path().parent_path();
}

// Load the player size and the placements for an obstacle pass, or return nothing when the rule is none.
std::unique_ptr<ObstacleSet> LoadObstacles(const Options& options, const fs::path& mapDirectory, const std::vector<fs::path>& placementFiles)
{
    if (options.obstacleRule == "none")
    {
        std::cout << "Obstacles: none (terrain only)\n";
        return nullptr;
    }
    auto obstacles = std::make_unique<ObstacleSet>();
    obstacles->rule = options.obstacleRule;
    obstacles->debugDirectory = options.obstacleDebug;
    obstacles->player = ReadPlayerSize(VersionRootOfMap(mapDirectory));
    std::cout << "Obstacle rule: " << obstacles->rule << ", step height " << kStepHeight << " yd, raster step " << kRasterStep << " yd\n";
    obstacles->Load(placementFiles);
    if (!options.obstacleDebug.empty())
    {
        fs::create_directories(options.obstacleDebug);
    }
    return obstacles;
}

double PointSegmentDistanceSquared(double px, double pz, double ax, double az, double bx, double bz)
{
    const double dx = bx - ax;
    const double dz = bz - az;
    const double lengthSquared = dx * dx + dz * dz;
    double t = lengthSquared > 0.0 ? ((px - ax) * dx + (pz - az) * dz) / lengthSquared : 0.0;
    t = std::clamp(t, 0.0, 1.0);
    const double ox = ax + dx * t - px;
    const double oz = az + dz * t - pz;
    return ox * ox + oz * oz;
}

// Horizontal squared distance from a point to a triangle; vertical triangles are handled as their projected segments.
double PointTriangleDistanceSquared(double px, double pz, const Vec3& a, const Vec3& b, const Vec3& c)
{
    const double area = (b.x - a.x) * (c.z - a.z) - (c.x - a.x) * (b.z - a.z);
    if (std::abs(area) > 1e-9)
    {
        const double d1 = (b.x - a.x) * (pz - a.z) - (px - a.x) * (b.z - a.z);
        const double d2 = (c.x - b.x) * (pz - b.z) - (px - b.x) * (c.z - b.z);
        const double d3 = (a.x - c.x) * (pz - c.z) - (px - c.x) * (a.z - c.z);
        if ((d1 >= 0 && d2 >= 0 && d3 >= 0) || (d1 <= 0 && d2 <= 0 && d3 <= 0))
        {
            return 0.0;
        }
    }
    return std::min({PointSegmentDistanceSquared(px, pz, a.x, a.z, b.x, b.z), PointSegmentDistanceSquared(px, pz, b.x, b.z, c.x, c.z),
        PointSegmentDistanceSquared(px, pz, c.x, c.z, a.x, a.z)});
}

// Height range of the part of a triangle over an axis-aligned square; false when they do not overlap.
bool ClippedHeightRange(const Vec3& a, const Vec3& b, const Vec3& c, double minX, double maxX, double minZ, double maxZ,
    double& low, double& high)
{
    std::array<Vec3, 12> polygon{a, b, c};
    std::array<Vec3, 12> clipped{};
    std::size_t count = 3;
    const auto clip = [&](bool useX, double limit, bool keepAbove)
    {
        std::size_t kept = 0;
        for (std::size_t index = 0; index < count; ++index)
        {
            const Vec3& current = polygon[index];
            const Vec3& previous = polygon[(index + count - 1) % count];
            const double currentValue = useX ? current.x : current.z;
            const double previousValue = useX ? previous.x : previous.z;
            const bool currentInside = keepAbove ? currentValue >= limit : currentValue <= limit;
            const bool previousInside = keepAbove ? previousValue >= limit : previousValue <= limit;
            if (currentInside != previousInside)
            {
                const double t = (limit - previousValue) / (currentValue - previousValue);
                clipped[kept++] = {previous.x + (current.x - previous.x) * t, previous.y + (current.y - previous.y) * t,
                    previous.z + (current.z - previous.z) * t};
            }
            if (currentInside)
            {
                clipped[kept++] = current;
            }
        }
        polygon = clipped;
        count = kept;
    };
    clip(true, minX, true);
    clip(true, maxX, false);
    clip(false, minZ, true);
    clip(false, maxZ, false);
    if (count == 0)
    {
        return false;
    }
    low = std::numeric_limits<double>::infinity();
    high = -std::numeric_limits<double>::infinity();
    for (std::size_t index = 0; index < count; ++index)
    {
        low = std::min(low, polygon[index].y);
        high = std::max(high, polygon[index].y);
    }
    return true;
}

/// Which fine triangles of a cell each of its raster samples counts for, one bit per triangle type, under each rule.
struct RasterCellMasks
{
    std::array<std::uint8_t, kRasterPerCell * kRasterPerCell> triangle{}; // Inside the triangle (any).
    std::array<std::uint8_t, kRasterPerCell * kRasterPerCell> medial{}; // Inside the triangle joining its edge midpoints.
    std::array<std::uint8_t, kRasterPerCell * kRasterPerCell> centroid{}; // Within half a sample of its centroid.
};

const RasterCellMasks& GetRasterCellMasks()
{
    static const RasterCellMasks masks = []()
    {
        RasterCellMasks result;
        constexpr double kEpsilon = 1e-9;
        const auto inside = [](double px, double pz, const std::array<std::array<double, 2>, 3>& points)
        {
            double sign = 0.0;
            for (int edge = 0; edge < 3; ++edge)
            {
                const auto& a = points[edge];
                const auto& b = points[(edge + 1) % 3];
                const double cross = (b[0] - a[0]) * (pz - a[1]) - (px - a[0]) * (b[1] - a[1]);
                if (std::abs(cross) <= kEpsilon)
                {
                    continue;
                }
                if (sign != 0.0 && (cross > 0.0) != (sign > 0.0))
                {
                    return false;
                }
                sign = cross;
            }
            return true;
        };
        const double samplesPerHalfCell = kRasterPerCell / 2.0;
        for (int sampleZ = 0; sampleZ < kRasterPerCell; ++sampleZ)
        {
            for (int sampleX = 0; sampleX < kRasterPerCell; ++sampleX)
            {
                const double u = (sampleX + 0.5) / samplesPerHalfCell;
                const double v = (sampleZ + 0.5) / samplesPerHalfCell;
                const int sample = sampleZ * kRasterPerCell + sampleX;
                for (int type = 0; type < kTriangleTypeCount; ++type)
                {
                    std::array<std::array<double, 2>, 3> points{};
                    std::array<std::array<double, 2>, 3> midpoints{};
                    double centerU = 0.0;
                    double centerV = 0.0;
                    for (int vertex = 0; vertex < 3; ++vertex)
                    {
                        points[vertex] = {static_cast<double>(kRuntimePatterns[type][vertex][0]),
                            static_cast<double>(kRuntimePatterns[type][vertex][1])};
                        centerU += points[vertex][0] / 3.0;
                        centerV += points[vertex][1] / 3.0;
                    }
                    for (int vertex = 0; vertex < 3; ++vertex)
                    {
                        const auto& next = points[(vertex + 1) % 3];
                        midpoints[vertex] = {(points[vertex][0] + next[0]) / 2.0, (points[vertex][1] + next[1]) / 2.0};
                    }
                    const std::uint8_t bit = static_cast<std::uint8_t>(1u << type);
                    if (inside(u, v, points))
                    {
                        result.triangle[sample] |= bit;
                    }
                    if (inside(u, v, midpoints))
                    {
                        result.medial[sample] |= bit;
                    }
                    if (std::abs(u - centerU) * samplesPerHalfCell <= 0.5 + kEpsilon
                        && std::abs(v - centerV) * samplesPerHalfCell <= 0.5 + kEpsilon)
                    {
                        result.centroid[sample] |= bit;
                    }
                }
            }
        }
        return result;
    }();
    return masks;
}

// Height of a fine triangle's plane at (u, v), in half-cell units from the cell's corner; NaN when the triangle is absent.
double FineTerrainHeight(const std::vector<bool>& occupiedSlots, const std::vector<std::uint8_t>& heightBytes, double heightMinimum,
    double heightScale, int cellX, int cellZ, double u, double v)
{
    const double du = u - 1.0;
    const double dv = v - 1.0;
    int type = 3;
    if (du >= std::abs(dv))
    {
        type = 0;
    }
    else if (dv >= std::abs(du))
    {
        type = 1;
    }
    else if (-du >= std::abs(dv))
    {
        type = 2;
    }
    if (!occupiedSlots[type * kTrianglesPerType + cellZ * kCellsPerAxis + cellX])
    {
        return std::numeric_limits<double>::quiet_NaN();
    }
    std::array<double, 3> heights{};
    for (int vertex = 0; vertex < 3; ++vertex)
    {
        const std::size_t offset = HeightSampleIndex(cellX * 2 + kRuntimePatterns[type][vertex][0], cellZ * 2 + kRuntimePatterns[type][vertex][1]) * 2;
        const unsigned int encoded = heightBytes[offset] + static_cast<unsigned int>(heightBytes[offset + 1]) * 256;
        if (encoded == kMissingHeight)
        {
            return std::numeric_limits<double>::quiet_NaN();
        }
        heights[vertex] = heightMinimum + encoded * heightScale;
    }
    const int* a = kRuntimePatterns[type][0];
    const int* b = kRuntimePatterns[type][1];
    const int* c = kRuntimePatterns[type][2];
    const double determinant = (b[0] - a[0]) * (c[1] - a[1]) - (c[0] - a[0]) * (b[1] - a[1]);
    const double weightB = ((u - a[0]) * (c[1] - a[1]) - (c[0] - a[0]) * (v - a[1])) / determinant;
    const double weightC = ((b[0] - a[0]) * (v - a[1]) - (u - a[0]) * (b[1] - a[1])) / determinant;
    return heights[0] + (heights[1] - heights[0]) * weightB + (heights[2] - heights[0]) * weightC;
}

constexpr std::array<double, 5> kObstacleTopBuckets = {1.0, 1.5, 2.0, 3.0, 5.0}; // Upper bounds, yards above the ground.

/// Obstacle pass result for one tile.
struct TileObstacles
{
    std::vector<bool> blockedCells; // Cells holding a blocked sample; they never merge.
    std::vector<bool> carvedSlots; // Triangle slots the rule carves.
    std::size_t instanceCount = 0;
    std::size_t blockedSamples = 0;
    std::array<std::size_t, kObstacleTopBuckets.size() + 1> topHistogram{}; // Blocked samples by obstacle top above ground.
    std::vector<float> calibrationOffsets; // M2 lowest collision vertex minus the ground at its origin.
};

// Rasterize the placed collision reaching a tile and carve its fine triangles under the obstacle rule.
TileObstacles RasterizeObstacles(const ObstacleSet& obstacles, int tileY, int tileX, double originX, double originZ,
    const std::vector<bool>& occupiedSlots, const std::vector<std::uint8_t>& heightBytes, double heightMinimum, double heightScale)
{
    TileObstacles result;
    const auto found = obstacles.tileInstances.find(tileY * 64 + tileX);
    if (found == obstacles.tileInstances.end())
    {
        return result;
    }
    const std::vector<std::uint32_t>& instanceIndices = found->second;
    result.instanceCount = instanceIndices.size();

    // Ground under every sample, from the quantized heights the runtime sees.
    std::vector<float> ground(static_cast<std::size_t>(kRasterSide) * kRasterSide);
    for (int sampleZ = 0; sampleZ < kRasterSide; ++sampleZ)
    {
        for (int sampleX = 0; sampleX < kRasterSide; ++sampleX)
        {
            const int cellX = sampleX / kRasterPerCell;
            const int cellZ = sampleZ / kRasterPerCell;
            const double u = (sampleX % kRasterPerCell + 0.5) * 2.0 / kRasterPerCell;
            const double v = (sampleZ % kRasterPerCell + 0.5) * 2.0 / kRasterPerCell;
            ground[static_cast<std::size_t>(sampleZ) * kRasterSide + sampleX] = static_cast<float>(
                FineTerrainHeight(occupiedSlots, heightBytes, heightMinimum, heightScale, cellX, cellZ, u, v));
        }
    }

    const double radius = obstacles.player.radius;
    const double radiusSquared = radius * radius;
    const double headroom = obstacles.player.height;
    const double step = kStepHeight;
    std::vector<float> top(ground.size(), -1.0f); // Highest blocking collision above the ground; negative when free.
    std::vector<Vec3> placed;
    std::ofstream debugMesh;
    std::size_t debugVertices = 0;
    if (obstacles.debugMeshes && !obstacles.debugDirectory.empty())
    {
        debugMesh.open(obstacles.debugDirectory / ("obstacles_" + std::to_string(tileY) + "_" + std::to_string(tileX) + ".obj"));
        debugMesh << "o collision\n";
    }
    for (const std::uint32_t instanceIndex : instanceIndices)
    {
        const PlacedInstance& instance = obstacles.instances[instanceIndex];
        placed.clear();
        for (const Vec3& vertex : instance.mesh->vertices)
        {
            placed.push_back(ObstacleSet::Place(instance, vertex));
        }

        // Calibration statistic: the instance origin's ground against the mesh's lowest point.
        if (instance.m2)
        {
            const double gx = (instance.offset.x - originX) / kRasterStep - 0.5;
            const double gz = (instance.offset.z - originZ) / kRasterStep - 0.5;
            const long sampleX = std::lround(gx);
            const long sampleZ = std::lround(gz);
            if (sampleX >= 0 && sampleX < kRasterSide && sampleZ >= 0 && sampleZ < kRasterSide)
            {
                const float height = ground[static_cast<std::size_t>(sampleZ) * kRasterSide + sampleX];
                if (!std::isnan(height))
                {
                    result.calibrationOffsets.push_back(static_cast<float>(instance.minY - height));
                }
            }
        }

        for (const Face& face : instance.mesh->faces)
        {
            const Vec3& a = placed[face.indices[0]];
            const Vec3& b = placed[face.indices[1]];
            const Vec3& c = placed[face.indices[2]];
            const double minX = std::min({a.x, b.x, c.x});
            const double maxX = std::max({a.x, b.x, c.x});
            const double minZ = std::min({a.z, b.z, c.z});
            const double maxZ = std::max({a.z, b.z, c.z});
            const int firstX = std::max(0, static_cast<int>(std::ceil((minX - radius - originX) / kRasterStep - 0.5)));
            const int lastX = std::min(kRasterSide - 1, static_cast<int>(std::floor((maxX + radius - originX) / kRasterStep - 0.5)));
            const int firstZ = std::max(0, static_cast<int>(std::ceil((minZ - radius - originZ) / kRasterStep - 0.5)));
            const int lastZ = std::min(kRasterSide - 1, static_cast<int>(std::floor((maxZ + radius - originZ) / kRasterStep - 0.5)));
            if (firstX > lastX || firstZ > lastZ)
            {
                continue;
            }
            if (debugMesh.is_open())
            {
                debugMesh << "v " << a.x << ' ' << a.y << ' ' << a.z << "\nv " << b.x << ' ' << b.y << ' ' << b.z << "\nv " << c.x
                    << ' ' << c.y << ' ' << c.z << "\nf " << debugVertices + 1 << ' ' << debugVertices + 2 << ' ' << debugVertices + 3 << '\n';
                debugVertices += 3;
            }
            const double lowest = std::min({a.y, b.y, c.y});
            const double highest = std::max({a.y, b.y, c.y});
            for (int sampleZ = firstZ; sampleZ <= lastZ; ++sampleZ)
            {
                const double z = originZ + (sampleZ + 0.5) * kRasterStep;
                for (int sampleX = firstX; sampleX <= lastX; ++sampleX)
                {
                    const std::size_t sample = static_cast<std::size_t>(sampleZ) * kRasterSide + sampleX;
                    const double height = ground[sample];
                    if (std::isnan(height) || highest <= height + step || lowest > height + headroom)
                    {
                        continue;
                    }
                    const double x = originX + (sampleX + 0.5) * kRasterStep;
                    if (PointTriangleDistanceSquared(x, z, a, b, c) > radiusSquared)
                    {
                        continue;
                    }
                    double obstacleTop = highest;
                    if (lowest <= height + step || highest > height + headroom)
                    {
                        // The triangle crosses a band limit: use only its part near the sample.
                        double low = 0.0;
                        double high = 0.0;
                        if (!ClippedHeightRange(a, b, c, x - radius, x + radius, z - radius, z + radius, low, high)
                            || high <= height + step || low > height + headroom)
                        {
                            continue;
                        }
                        obstacleTop = high;
                    }
                    top[sample] = std::max(top[sample], static_cast<float>(obstacleTop - height));
                }
            }
        }
    }

    // Carve the fine triangles under the rule.
    const RasterCellMasks& masks = GetRasterCellMasks();
    const std::array<std::uint8_t, kRasterPerCell * kRasterPerCell>& ruleMask =
        obstacles.rule == "medial" ? masks.medial : obstacles.rule == "centroid" ? masks.centroid : masks.triangle;
    result.blockedCells.assign(kTrianglesPerType, false);
    result.carvedSlots.assign(kTriangleSlotCount, false);
    for (int cellZ = 0; cellZ < kCellsPerAxis; ++cellZ)
    {
        for (int cellX = 0; cellX < kCellsPerAxis; ++cellX)
        {
            std::uint8_t carved = 0;
            bool blocked = false;
            for (int sampleZ = 0; sampleZ < kRasterPerCell; ++sampleZ)
            {
                for (int sampleX = 0; sampleX < kRasterPerCell; ++sampleX)
                {
                    const float value = top[static_cast<std::size_t>(cellZ * kRasterPerCell + sampleZ) * kRasterSide
                        + cellX * kRasterPerCell + sampleX];
                    if (value < 0.0f)
                    {
                        continue;
                    }
                    blocked = true;
                    carved |= ruleMask[sampleZ * kRasterPerCell + sampleX];
                    ++result.blockedSamples;
                    std::size_t bucket = 0;
                    while (bucket < kObstacleTopBuckets.size() && value > kObstacleTopBuckets[bucket])
                    {
                        ++bucket;
                    }
                    ++result.topHistogram[bucket];
                }
            }
            result.blockedCells[cellZ * kCellsPerAxis + cellX] = blocked;
            for (int type = 0; type < kTriangleTypeCount; ++type)
            {
                const int triangle = type * kTrianglesPerType + cellZ * kCellsPerAxis + cellX;
                result.carvedSlots[triangle] = (carved & (1u << type)) != 0 && occupiedSlots[triangle];
            }
        }
    }

    if (debugMesh.is_open())
    {
        debugMesh << "o carved\n";
        for (int triangle = 0; triangle < kTriangleSlotCount; ++triangle)
        {
            if (!result.carvedSlots[triangle])
            {
                continue;
            }
            const int type = triangle / kTrianglesPerType;
            const int cellZ = triangle % kTrianglesPerType / kCellsPerAxis;
            const int cellX = triangle % kCellsPerAxis;
            for (int vertex = 0; vertex < 3; ++vertex)
            {
                const int gridX = cellX * 2 + kRuntimePatterns[type][vertex][0];
                const int gridZ = cellZ * 2 + kRuntimePatterns[type][vertex][1];
                const std::size_t offset = HeightSampleIndex(gridX, gridZ) * 2;
                const unsigned int encoded = heightBytes[offset] + static_cast<unsigned int>(heightBytes[offset + 1]) * 256;
                debugMesh << "v " << originX + gridX * kGridStep << ' ' << heightMinimum + encoded * heightScale + 0.05 << ' '
                    << originZ + gridZ * kGridStep << '\n';
            }
            debugMesh << "f " << debugVertices + 1 << ' ' << debugVertices + 2 << ' ' << debugVertices + 3 << '\n';
            debugVertices += 3;
        }
    }

    // The blocked-sample bitmap the route benchmark checks routes against: a text header line, then one bit per sample,
    // row-major by Z then X, least significant bit first.
    if (!obstacles.debugDirectory.empty() && result.blockedSamples > 0)
    {
        std::vector<std::uint8_t> bits(top.size() / 8, 0);
        for (std::size_t sample = 0; sample < top.size(); ++sample)
        {
            if (top[sample] >= 0.0f)
            {
                bits[sample / 8] |= static_cast<std::uint8_t>(1u << (sample % 8));
            }
        }
        std::ofstream bitmap(obstacles.debugDirectory / ("blocked_" + std::to_string(tileY) + "_" + std::to_string(tileX) + ".bin"),
            std::ios::binary);
        bitmap << "LNMBLOCKED 1 " << FormatNumber(originX) << ' ' << FormatNumber(originZ) << ' ' << FormatNumber(kRasterStep) << ' '
            << kRasterSide << '\n';
        bitmap.write(reinterpret_cast<const char*>(bits.data()), static_cast<std::streamsize>(bits.size()));
        if (!bitmap)
        {
            Fail("error writing obstacle bitmap for tile " + std::to_string(tileY) + "_" + std::to_string(tileX));
        }
    }
    return result;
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
    std::size_t carvedCount = 0; // Present fine triangles coded absent because placed collision blocks them.
    std::vector<int> carvedTriangles; // Slots of the carved triangles.
    TileObstacles obstacles; // Obstacle pass statistics; its slot and cell vectors are released after use.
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
void BuildFineData(CompiledTile& tile, const std::vector<bool>& occupiedSlots, const std::vector<bool>& carvedSlots,
    const std::vector<std::uint8_t>& heightBytes, double heightMinimum, double heightScale)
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
                        else if (!carvedSlots.empty() && carvedSlots[triangle])
                        {
                            ++tile.carvedCount;
                            tile.carvedTriangles.push_back(triangle);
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
        << "    schemaVersion = " << kSchemaVersion << ",\n"
        << "    sourceProduct = " << LuaQuote(options.sourceProduct) << ",\n"
        << "    sourceBuild = " << LuaQuote(options.sourceBuild) << ",\n"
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

CompiledTile CompileTile(const fs::path& inputPath, const ObstacleSet* obstacles)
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

    if (obstacles != nullptr)
    {
        tile.obstacles = RasterizeObstacles(*obstacles, tile.tileY, tile.tileX, minimumX, minimumZ, occupiedSlots, heightBytes,
            minimumHeight, heightScale);
    }
    tile.levels = BuildAdaptiveLevelMap(occupiedSlots, tile.obstacles.blockedCells, heightBytes, minimumHeight, heightScale);
    for (std::size_t cell = 0; cell < tile.obstacles.blockedCells.size(); ++cell)
    {
        if (tile.obstacles.blockedCells[cell] && tile.levels[cell] != 0)
        {
            Fail("a merged leaf covers a cell holding a blocked obstacle sample");
        }
    }
    BuildFineData(tile, occupiedSlots, tile.obstacles.carvedSlots, heightBytes, minimumHeight, heightScale);
    tile.obstacles.blockedCells = {};
    tile.obstacles.carvedSlots = {};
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
            << tile.incompleteCount << " absent for a missing height, " << tile.carvedCount << " carved\n"
        << "Obstacles: " << tile.obstacles.instanceCount << " placed collision meshes, " << tile.obstacles.blockedSamples
            << " blocked samples\n"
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

double Percentile(std::vector<double> values, double fraction)
{
    if (values.empty())
    {
        return 0.0;
    }
    const std::size_t index = std::min(values.size() - 1, static_cast<std::size_t>(fraction * static_cast<double>(values.size())));
    std::nth_element(values.begin(), values.begin() + static_cast<std::ptrdiff_t>(index), values.end());
    return values[index];
}

// Print the obstacle pass totals: carved triangles, blocked samples by obstacle top, and the transform calibration statistic.
void PrintObstacleSummary(const std::vector<CompiledTile>& tiles)
{
    std::size_t carved = 0;
    std::size_t blocked = 0;
    std::array<std::size_t, kObstacleTopBuckets.size() + 1> histogram{};
    std::vector<double> offsets;
    for (const CompiledTile& tile : tiles)
    {
        carved += tile.carvedCount;
        blocked += tile.obstacles.blockedSamples;
        for (std::size_t bucket = 0; bucket < histogram.size(); ++bucket)
        {
            histogram[bucket] += tile.obstacles.topHistogram[bucket];
        }
        offsets.insert(offsets.end(), tile.obstacles.calibrationOffsets.begin(), tile.obstacles.calibrationOffsets.end());
    }
    std::cout << "Carved triangles: " << carved << "\nBlocked samples: " << blocked << " (obstacle top above ground:";
    for (std::size_t bucket = 0; bucket < histogram.size(); ++bucket)
    {
        std::cout << (bucket == 0 ? " " : ", ");
        if (bucket < kObstacleTopBuckets.size())
        {
            std::cout << "<= " << kObstacleTopBuckets[bucket];
        }
        else
        {
            std::cout << "> " << kObstacleTopBuckets.back();
        }
        std::cout << " yd " << histogram[bucket];
    }
    std::cout << ")\n";
    std::cout << std::fixed << std::setprecision(2) << "Transform calibration: " << offsets.size()
        << " M2 placements, lowest collision vertex minus ground at the origin: median " << Percentile(offsets, 0.5) << ", 10th percentile "
        << Percentile(offsets, 0.1) << ", 90th percentile " << Percentile(offsets, 0.9) << " yd\n" << std::defaultfloat << std::setprecision(6);
}

// Report how far each carved triangle's centroid lies from the nearest present triangle, which sets the runtime's endpoint
// snap radius. Distances are horizontal, to the closest point of the present triangle.
void PrintSnapReport(const Options& options, const std::vector<CompiledTile>& tiles)
{
    std::unordered_map<int, const CompiledTile*> byTile;
    std::vector<std::pair<const CompiledTile*, int>> carved;
    for (const CompiledTile& tile : tiles)
    {
        byTile[tile.tileY * 64 + tile.tileX] = &tile;
        for (const int triangle : tile.carvedTriangles)
        {
            carved.emplace_back(&tile, triangle);
        }
    }
    if (carved.empty())
    {
        return;
    }

    // Global cell coordinates grow with terrain X and Z: (31 - tileY) * kCellsPerAxis + cellX.
    const auto present = [&](int globalX, int globalZ, int type, double& originX, double& originZ, int& cellX, int& cellZ)
    {
        const int tileY = 31 - (globalX >= 0 ? globalX / kCellsPerAxis : -((-globalX - 1) / kCellsPerAxis) - 1);
        const int tileX = 31 - (globalZ >= 0 ? globalZ / kCellsPerAxis : -((-globalZ - 1) / kCellsPerAxis) - 1);
        const auto found = byTile.find(tileY * 64 + tileX);
        if (tileY < 0 || tileY >= 64 || tileX < 0 || tileX >= 64 || found == byTile.end())
        {
            return false;
        }
        const CompiledTile& tile = *found->second;
        cellX = globalX - (31 - tileY) * kCellsPerAxis;
        cellZ = globalZ - (31 - tileX) * kCellsPerAxis;
        originX = tile.originX;
        originZ = tile.originZ;
        const int triangle = type * kTrianglesPerType + cellZ * kCellsPerAxis + cellX;
        return tile.levels[cellZ * kCellsPerAxis + cellX] > 0 || tile.fineCodes[triangle] != kTriangleAbsent;
    };
    const double cellSize = kGridStep * 2.0;
    const int maximumRing = static_cast<int>(std::ceil(kSnapSearchLimit / cellSize));
    std::vector<double> distances(carved.size());
    std::atomic<std::size_t> next{0};
    const auto worker = [&]()
    {
        for (std::size_t index = next++; index < carved.size(); index = next++)
        {
            const CompiledTile& tile = *carved[index].first;
            const int triangle = carved[index].second;
            const int type = triangle / kTrianglesPerType;
            const int cellZ = triangle % kTrianglesPerType / kCellsPerAxis;
            const int cellX = triangle % kCellsPerAxis;
            double centerX = 0.0;
            double centerZ = 0.0;
            for (int vertex = 0; vertex < 3; ++vertex)
            {
                centerX += (cellX * 2 + kRuntimePatterns[type][vertex][0]) * kGridStep / 3.0;
                centerZ += (cellZ * 2 + kRuntimePatterns[type][vertex][1]) * kGridStep / 3.0;
            }
            centerX += tile.originX;
            centerZ += tile.originZ;
            const int globalX = (31 - tile.tileY) * kCellsPerAxis + cellX;
            const int globalZ = (31 - tile.tileX) * kCellsPerAxis + cellZ;
            double best = std::numeric_limits<double>::infinity();
            for (int ring = 0; ring <= maximumRing && !(best <= (ring - 1) * cellSize); ++ring)
            {
                for (int dz = -ring; dz <= ring; ++dz)
                {
                    for (int dx = -ring; dx <= ring; ++dx)
                    {
                        if (std::max(std::abs(dx), std::abs(dz)) != ring)
                        {
                            continue;
                        }
                        for (int neighborType = 0; neighborType < kTriangleTypeCount; ++neighborType)
                        {
                            double originX = 0.0;
                            double originZ = 0.0;
                            int neighborX = 0;
                            int neighborZ = 0;
                            if (!present(globalX + dx, globalZ + dz, neighborType, originX, originZ, neighborX, neighborZ))
                            {
                                continue;
                            }
                            std::array<Vec3, 3> points{};
                            for (int vertex = 0; vertex < 3; ++vertex)
                            {
                                points[vertex] = {originX + (neighborX * 2 + kRuntimePatterns[neighborType][vertex][0]) * kGridStep, 0.0,
                                    originZ + (neighborZ * 2 + kRuntimePatterns[neighborType][vertex][1]) * kGridStep};
                            }
                            best = std::min(best, std::sqrt(PointTriangleDistanceSquared(centerX, centerZ, points[0], points[1], points[2])));
                        }
                    }
                }
            }
            distances[index] = best;
        }
    };
    std::vector<std::thread> threads;
    for (unsigned int index = 0; index < std::max(1u, std::thread::hardware_concurrency()); ++index)
    {
        threads.emplace_back(worker);
    }
    for (std::thread& thread : threads)
    {
        thread.join();
    }

    std::vector<std::size_t> order(carved.size());
    for (std::size_t index = 0; index < order.size(); ++index)
    {
        order[index] = index;
    }
    std::sort(order.begin(), order.end(), [&](std::size_t a, std::size_t b) { return distances[a] > distances[b]; });
    std::vector<double> finite;
    std::size_t unresolved = 0;
    for (const double distance : distances)
    {
        if (std::isinf(distance))
        {
            ++unresolved;
        }
        else
        {
            finite.push_back(distance);
        }
    }
    std::cout << std::fixed << std::setprecision(1) << "Endpoint snap: carved centroid to the nearest present triangle: median "
        << Percentile(finite, 0.5) << ", 99th percentile " << Percentile(finite, 0.99) << ", 99.9th percentile " << Percentile(finite, 0.999)
        << ", largest " << (finite.empty() ? 0.0 : *std::max_element(finite.begin(), finite.end())) << " yd; " << unresolved
        << " beyond " << kSnapSearchLimit << " yd\n";
    std::cout << "Farthest carved triangles (map " << options.mapID << ", worldX, worldY, yards):\n";
    for (std::size_t rank = 0; rank < std::min<std::size_t>(kSnapWorstSites, order.size()); ++rank)
    {
        const CompiledTile& tile = *carved[order[rank]].first;
        const int triangle = carved[order[rank]].second;
        const int cellZ = triangle % kTrianglesPerType / kCellsPerAxis;
        const int cellX = triangle % kCellsPerAxis;
        // Terrain X is worldY and terrain Z is worldX.
        std::cout << "  " << tile.originZ + (cellZ * 2 + 1) * kGridStep << ", " << tile.originX + (cellX * 2 + 1) * kGridStep << ": "
            << distances[order[rank]] << '\n';
    }
    std::cout << std::defaultfloat << std::setprecision(6);
}

void CompileSingleTile(const Options& options)
{
    // Placements of the tile and its eight neighbors, so objects across a seam carve it too.
    const int tileY = ParseTileCoordinate(options.input, true);
    const int tileX = ParseTileCoordinate(options.input, false);
    std::vector<fs::path> placementFiles;
    for (int y = tileY - 1; y <= tileY + 1; ++y)
    {
        for (int x = tileX - 1; x <= tileX + 1; ++x)
        {
            const fs::path file = options.input.parent_path()
                / ("adt_" + std::to_string(y) + "_" + std::to_string(x) + "_ModelPlacementInformation.csv");
            if (fs::exists(file))
            {
                placementFiles.push_back(file);
            }
        }
    }
    std::unique_ptr<ObstacleSet> obstacles = LoadObstacles(options, options.input.parent_path(), placementFiles);
    if (obstacles)
    {
        obstacles->debugMeshes = true;
    }
    std::vector<CompiledTile> tiles;
    tiles.push_back(CompileTile(options.input, obstacles.get()));
    WriteLuaFile(options.output, options, tiles[0]);
    PrintTileReport(options, tiles[0], options.output);
    if (obstacles)
    {
        PrintObstacleSummary(tiles);
        PrintSnapReport(options, tiles);
    }
}

void CompileMap(const Options& options)
{
    static const std::regex filenamePattern(R"(^adt_([0-9]+)_([0-9]+)\.obj$)");
    static const std::regex placementPattern(R"(^adt_([0-9]+)_([0-9]+)_ModelPlacementInformation\.csv$)");
    std::vector<fs::path> inputs;
    std::vector<fs::path> placementFiles;
    for (const fs::directory_entry& entry : fs::directory_iterator(options.mapInput))
    {
        if (entry.is_regular_file() && std::regex_match(entry.path().filename().string(), filenamePattern))
        {
            inputs.push_back(entry.path());
        }
        else if (entry.is_regular_file() && std::regex_match(entry.path().filename().string(), placementPattern))
        {
            placementFiles.push_back(entry.path());
        }
    }
    std::sort(inputs.begin(), inputs.end());
    std::sort(placementFiles.begin(), placementFiles.end());
    if (inputs.empty())
    {
        Fail("no adt_<tileY>_<tileX>.obj files found in " + options.mapInput.string());
    }
    const std::unique_ptr<ObstacleSet> obstacles = LoadObstacles(options, options.mapInput, placementFiles);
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
                tiles[index] = CompileTile(inputs[index], obstacles.get());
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

    if (obstacles)
    {
        PrintObstacleSummary(compiled);
        PrintSnapReport(options, compiled);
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
        if (options.mapInput.empty())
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
