#include <algorithm>
#include <array>
#include <atomic>
#include <charconv>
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
#include <numbers>
#include <queue>
#include <regex>
#include <unordered_map>
#include <sstream>
#include <stdexcept>
#include <string>
#include <string_view>
#include <system_error>
#include <thread>
#include <tuple>
#include <unordered_set>
#include <vector>

namespace {

namespace fs = std::filesystem;

constexpr int kGridSide = 257;
constexpr int kCellsPerAxis = 128;
constexpr int kTriangleTypeCount = 4;
constexpr int kEdgeDirections = 4; // Directions of a triangle edge on the lattice.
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

// Cell map: one uint16 per aligned 2-by-2 group of cells, row-major. Values below kCellMapFineBase name the merged leaf covering
// the group: its level, 1 to 7, plus kCellMapClassStep times its triangle code minus one, so water merges too; kCellMapEmpty marks a fine group whose sixteen triangles are all absent; a value from kCellMapFineBase up is
// kCellMapFineBase plus the index of the group's record in the fine triangle data.
constexpr int kGroupsPerAxis = kCellsPerAxis / 2;
constexpr int kGroupCount = kGroupsPerAxis * kGroupsPerAxis;
constexpr unsigned int kCellMapEmpty = 0;
constexpr unsigned int kCellMapClassStep = 8;
constexpr unsigned int kCellMapFineBase = 24;
constexpr int kFineRecordTriangles = 16; // Four cells of four triangles; triangle (cellZ % 2 * 2 + cellX % 2) * 4 + type.

// Fine triangle codes, uint16 each. Codes 4 to 63 are reserved for later terrain classes.
constexpr std::uint16_t kTriangleAbsent = 0; // No source triangle, or a missing height.
constexpr std::uint16_t kTriangleWalkable = 1; // Present and not steep; water is this plus its movement class, with liquids.
constexpr int kMoveClassCount = 3; // Movement classes: 0 walking, 1 swimming and 2 swimming in deep water, where fatigue sets in.
constexpr std::uint8_t kMixedCellClass = 255; // The class of a cell whose triangles differ in theirs.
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
constexpr double kCoveringFloorTolerance = 0.01; // Yards a floor must lie above the terrain to cover it, beyond height rounding.
constexpr double kWalkableSlopeDegrees = 50.0; // Steepest slope a player walks up; steeper terrain is coded steep.

// Walkable surfaces prototype (docs/world-features.md#step-1-walkable-surfaces): a column heightfield on the obstacle raster.
constexpr int kSurfaceFloorBuckets = 5; // Columns are counted by walkable floors: none, one, two, three, and more.
constexpr std::array<double, 5> kObstacleTopBuckets = {1.0, 1.5, 2.0, 3.0, 5.0}; // Upper bounds, yards above the ground.
constexpr std::uint8_t kSpanWalkableTop = 1; // The top surface is terrain or slopes under kWalkableSlopeDegrees.
constexpr std::uint8_t kSpanBlockedTop = 2; // Collision within the player's radius reaches the band above the top.

// Surface records of the generated data: sample masks, layer cells, pieces and links.
constexpr int kCellSamples = kRasterPerCell * kRasterPerCell;
constexpr int kSampleMaskBytes = kCellSamples / 8; // Bit sampleX % 8 of byte sampleZ * 2 + sampleX / 8.
constexpr int kLayerNodeBase = kTriangleTypeCount; // A cell's nodes: ground triangles 0 to 3, then layer piece k as 4 + k.
constexpr int kMaxCellNode = (1 << 13) - 1; // A link's target node has 13 bits.
constexpr double kLayerHeightScale = 8.0; // Layer piece heights are stored in eighths of a yard.
constexpr int kGroundMaskBytes = kSampleMaskBytes + 1; // The mask, then the open sides of the cell's triangles.
constexpr int kGroupExtraBytes = 16;
constexpr int kLayerCellBytes = 10;
constexpr int kLayerPieceBytes = 6;
constexpr int kLayerLinkBytes = 4;
constexpr std::uint32_t kNoSurfaceNode = 0xFFFFFFFFu;
constexpr std::uint32_t kLinkPortalTileSlots = 1u << 18; // Links per tile: a link's portal key holds its index in 18 bits.
constexpr int kSideX[4] = {1, 0, -1, 0}; // Cell sides: 0 is +X, 1 is +Z, 2 is -X and 3 is -Z; triangle type t faces side t.
constexpr int kSideZ[4] = {0, 1, 0, -1};

// Liquids in the terrain export.
constexpr int kLiquidChunksPerAxis = 16; // Terrain chunks per tile side.
constexpr int kLiquidCellsPerChunk = 8; // Liquid cells per chunk side.
constexpr int kLiquidVerticesPerChunk = kLiquidCellsPerChunk + 1; // Liquid surface vertices per chunk side.
static_assert(kLiquidChunksPerAxis * kLiquidCellsPerChunk == kCellsPerAxis);
constexpr double kLiquidPositionTolerance = 0.1; // Yards a chunk's exported corner may differ from its place in the tile.
constexpr std::uint8_t kLiquidNone = 255; // The class of a sample without liquid.
constexpr float kSwimFloorTolerance = 0.01f; // Yards; a floor this close to the swim level is the water itself.

// Cluster graph tuning: these trade route quality against data size and search time.
constexpr double kEntranceMaxSpan = 60.0; // Yards of border represented by one entrance.
constexpr double kEntranceDetourFactor = 1.5; // Allowed walking cost between a border portal and its entrance, per yard apart.
constexpr double kEntranceDetourAllowance = 4.0; // Extra yards of walking allowed between a border portal and its entrance.
constexpr double kOtherClassWeight = 3.0; // Weight of crossing water to a land entrance, or land to a water one: about a fast mount's run-to-swim ratio.
constexpr double kEdgePruneAllowance = 1.0; // Yards by which a route through another entrance may exceed a dropped edge.
constexpr double kEdgePruneFactor = 0.01; // Fraction of a dropped edge's cost that such a route may also exceed it by.
constexpr double kWalkProbe = 0.003; // Yards past a leaf boundary at which a segment walk looks up the next leaf.
constexpr double kDiagonalTolerance = 0.000001; // Leaf half-sides within which a segment on a leaf's diagonal touches both triangles; as in the runtime.
constexpr double kBoundaryTolerance = 0.003; // Yards within which a segment lies on a cell line, as in the runtime.
constexpr double kBoundaryOffset = 0.005; // Yards to each side at which a segment on a cell line is also checked, as in the runtime.
constexpr int kReachabilityHubs = 16; // Largest strongly connected entrance groups whose reachability each entrance records.

// With liquids, an edge stores its length in each movement class, and the runtime takes the cheapest at the query's speeds. The
// compiler searches at these run-to-swim speed ratios, from aquatic form to a fast mount, and at these deep water penalties, and
// keeps an edge per length split that is needed to stay within the pruning tolerance at every one of them.
constexpr double kRunSwimRatios[] = {0.75, 1.4823530, 3.0};
constexpr double kDeepPenalties[] = {1.5, 4.0, 10.0};

// Cluster graph layout; the runtime must match.
constexpr int kClusterCells = 32;
constexpr int kClustersPerAxis = kCellsPerAxis / kClusterCells;
constexpr int kClustersPerTile = kClustersPerAxis * kClustersPerAxis;
constexpr double kGraphCostScale = 8.0; // Stored intra-cluster costs are in eighths of a yard.
// An edge packs its target entrance index in the low 9 bits and its cost in the high 15 bits of a 3-byte value.
constexpr int kGraphTargetBits = 9;

// How a cluster stores its edges, in the bits of its entrance count from kGraphModeShift up: edges all of one class keep the
// 3-byte form; others store the target and the walked length in 3 bytes, then the swum and, if any, the deep length in 2 each.
enum GraphMode
{
    kGraphWalk,
    kGraphSwim,
    kGraphDeep,
    kGraphWalkSwim,
    kGraphMixedDeep,
    kGraphModeCount,
};
constexpr int kGraphModeShift = 12;
constexpr unsigned int kGraphMaxEntrances = 1u << kGraphTargetBits; // Entrances per cluster: target indices 0 to 511.
constexpr unsigned int kGraphMaxCost = (1u << (24 - kGraphTargetBits)) - 1; // 32,767 eighths: 4,095.875 yd.

// Layer pieces are leaves too, keyed above every triangle leaf by tile, cell and node; links are portals, keyed above every
// triangle portal by the tile and index of the record held by their owner: the piece, or the lower-keyed of two pieces.
constexpr std::int64_t kPieceLeafBase = std::int64_t{1} << 28;
constexpr std::uint32_t kLinkPortalBase = 1u << 30;
constexpr int kLinkPortalSide = 3; // Side under which a leaf lists its link portals; no triangle side has it.

// Neighbor type, cell X/Z offset, and doubled edge midpoint per triangle type and side (runtime FIND_PATH_NEIGHBORS).
constexpr int kNeighbors[kTriangleTypeCount][3][5] = {
    {{1, 0, 0, 3, 3}, {3, 0, 0, 3, 1}, {2, 1, 0, 4, 2}},
    {{0, 0, 0, 3, 3}, {2, 0, 0, 1, 3}, {3, 0, 1, 2, 4}},
    {{0, -1, 0, 0, 2}, {1, 0, 0, 1, 3}, {3, 0, 0, 1, 1}},
    {{1, 0, -1, 2, 0}, {0, 0, 0, 3, 1}, {2, 0, 0, 1, 1}},
};

// Portal slots of steep exceptions.
constexpr int kSteepLinkSlotBase = 4;
constexpr int kSteepSlotLimit = 128; // Slots fit in 7 bits of a stored pair.
constexpr int kLinkReverse[5] = {0, 3, 4, 1, 2}; // The opposite link direction.

// Progress output.
constexpr std::chrono::seconds kProgressInterval{10}; // Least time between two progress lines of one phase.

using Point2 = std::pair<int, int>;
using FaceShape = std::array<Point2, 3>;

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
    fs::path graphInput; // Map folder compiled with noGraph, to read for the graph form.
    bool noGraph = false; // Leave the cluster graph to the graph form.
    int mapID = -1;
    std::string sourceProduct;
    std::string sourceBuild;
    std::string obstacleRule = "medial"; // none, any, medial or centroid; see docs/navmesh-compiler.md#obstacles.
    fs::path obstacleDebug;
    fs::path surfaceDebug; // Build the walkable-surfaces heightfield and write its debug output here.
    double swimDepth = 0.0; // Least depth of water, in yards, that a player swims in; over 0 runs the liquid prototype.
    fs::path steepExceptions; // Portal pairs of steep triangles whose walkability differs from the steep rule (steep_exceptions.lua).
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
        "  navmesh_compile --graph-input <compiled-map-dir> --map-output <data-map-dir>\n"
        "                  --steep-exceptions <file> --map-id <id>\n"
        "                  --source-product <product> --source-build <build>\n"
        "Options for the tile and map forms:\n"
        "  --obstacle-rule none|any|medial|centroid|surfaces   how placed-object collision\n"
        "                  carves fine triangles (default medial; none compiles terrain\n"
        "                  only; surfaces writes walkable-surface masks and layers)\n"
        "  --obstacle-debug <dir>   write each tile's blocked-sample bitmap, and in the\n"
        "                  tile form an OBJ of its placed collision and carved triangles\n"
        "  --surfaces <dir>   also build the walkable-surfaces heightfield (prototype) and\n"
        "                  write each tile's terrain-level blocked bitmap, and in the tile\n"
        "                  form an OBJ of its walkable floors and a floor dump; the\n"
        "                  compiled data is unchanged\n"
        "  --swim-depth <yards>   also classify terrain liquids (prototype): water at least\n"
        "                  this deep is swum, shallower water is ground; prints every\n"
        "                  liquid type used with its class; under --obstacle-rule surfaces\n"
        "                  the tiles hold the water; under the other rules the compiled\n"
        "                  data is unchanged\n"
        "Options for the map form:\n"
        "  --no-graph      leave out the search graph, for the graph form to add\n"
        "\n"
        "The map form compiles every adt_<Y>_<X>.obj in the directory and adds the\n"
        "hierarchical search graph, which needs all tiles of the map at once.\n"
        "The graph form reads the tiles a map form wrote with --no-graph, and writes them\n"
        "with the search graph and the steep exceptions: portal pairs of steep triangles\n"
        "whose walkability differs from the steep rule, which the graph follows, as\n"
        "tools\\compiler\\steep_exceptions.lua finds them in the tiles it reads.\n"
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
        if (argument == "--no-graph")
        {
            options.noGraph = true;
            continue;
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
            else if (argument == "--graph-input")
            {
                options.graphInput = value;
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
                if (value != "none" && value != "any" && value != "medial" && value != "centroid" && value != "surfaces")
                {
                    Fail("--obstacle-rule must be none, any, medial, centroid or surfaces");
                }
                options.obstacleRule = value;
            }
            else if (argument == "--obstacle-debug")
            {
                options.obstacleDebug = value;
            }
            else if (argument == "--surfaces")
            {
                options.surfaceDebug = value;
            }
            else if (argument == "--swim-depth")
            {
                std::size_t consumed = 0;
                options.swimDepth = std::stod(value, &consumed);
                if (consumed != value.size() || !IsFinite(options.swimDepth) || !(options.swimDepth > 0.0))
                {
                    Fail("--swim-depth must be a positive number of yards: " + value);
                }
            }
            else if (argument == "--steep-exceptions")
            {
                options.steepExceptions = value;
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
    const bool graphMode = !options.graphInput.empty();
    const bool mapMode = !graphMode && (!options.mapInput.empty() || !options.mapOutput.empty());
    if (static_cast<int>(tileMode) + static_cast<int>(mapMode) + static_cast<int>(graphMode) != 1
        || (tileMode && (options.input.empty() || options.output.empty()))
        || (mapMode && (options.mapInput.empty() || options.mapOutput.empty()))
        || (graphMode && (!options.mapInput.empty() || options.mapOutput.empty() || options.steepExceptions.empty()))
        || options.mapID < 0 || options.sourceProduct.empty() || options.sourceBuild.empty())
    {
        Fail("use exactly one of the tile, map or graph forms, with all of its arguments\n" + Usage());
    }
    if (!options.steepExceptions.empty() && !graphMode)
    {
        Fail("--steep-exceptions needs the graph form");
    }
    if (options.noGraph && !mapMode)
    {
        Fail("--no-graph needs the map form");
    }
    if (graphMode && SameFilePath(options.graphInput, options.mapOutput))
    {
        Fail("--graph-input and --map-output must be different");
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

// Read a whole file into memory, in one read.
std::string ReadFileBytes(const fs::path& path, const char* description)
{
    std::ifstream input(path, std::ios::binary | std::ios::ate);
    if (!input)
    {
        Fail("unable to open " + std::string(description) + ": " + path.string());
    }
    std::string text(static_cast<std::size_t>(input.tellg()), '\0');
    input.seekg(0);
    if (!text.empty() && !input.read(text.data(), static_cast<std::streamsize>(text.size())))
    {
        Fail("error reading " + std::string(description) + ": " + path.string());
    }
    return text;
}

// Take the next whitespace-delimited token off the front of a line; empty at its end.
std::string_view TakeToken(std::string_view& line)
{
    const auto isSpace = [](char character)
    {
        return character == ' ' || (character >= '\t' && character <= '\r');
    };
    std::size_t begin = 0;
    while (begin < line.size() && isSpace(line[begin]))
    {
        ++begin;
    }
    std::size_t end = begin;
    while (end < line.size() && !isSpace(line[end]))
    {
        ++end;
    }
    const std::string_view token = line.substr(begin, end - begin);
    line.remove_prefix(end);
    return token;
}

// Parse a whole token as a number.
template <typename Number>
bool ParseToken(std::string_view token, Number& value)
{
    const char* end = token.data() + token.size();
    const std::from_chars_result result = std::from_chars(token.data(), end, value);
    return result.ec == std::errc{} && result.ptr == end;
}

std::size_t ParseFaceIndex(std::string_view token, std::size_t vertexCount)
{
    long long index = 0;
    if (!ParseToken(token.substr(0, token.find('/')), index))
    {
        Fail("invalid face vertex index: " + std::string(token));
    }
    if (index <= 0 || static_cast<unsigned long long>(index) > vertexCount)
    {
        Fail("face indices must be positive, one-based references to earlier vertices");
    }
    return static_cast<std::size_t>(index - 1);
}

// Read an OBJ's vertices and triangles. Streams are avoided: constructing one takes a lock shared by the whole process, and
// one per line left the compiler's threads waiting on each other for most of a map's compile.
void ReadOBJ(
    const fs::path& inputPath,
    std::vector<Vec3>& vertices,
    std::vector<Face>& faces,
    bool allowEmpty = false)
{
    const std::string text = ReadFileBytes(inputPath, "input OBJ");
    std::string_view rest = text;
    std::size_t lineNumber = 0;
    while (!rest.empty())
    {
        ++lineNumber;
        const std::size_t newline = rest.find('\n');
        std::string_view line = rest.substr(0, newline);
        rest.remove_prefix(newline == std::string_view::npos ? rest.size() : newline + 1);
        const std::string_view kind = TakeToken(line);
        if (kind == "v")
        {
            Vec3 vertex{};
            if (!ParseToken(TakeToken(line), vertex.x) || !ParseToken(TakeToken(line), vertex.y) || !ParseToken(TakeToken(line), vertex.z)
                || !IsFinite(vertex.x) || !IsFinite(vertex.y) || !IsFinite(vertex.z))
            {
                Fail("invalid vertex at line " + std::to_string(lineNumber) + " of " + inputPath.string());
            }
            vertices.push_back(vertex);
        }
        else if (kind == "f")
        {
            std::array<std::string_view, 3> tokens;
            std::size_t tokenCount = 0;
            for (std::string_view token = TakeToken(line); !token.empty() && token[0] != '#'; token = TakeToken(line))
            {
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

// Index of a triangle edge by its first vertex in order and its direction: (0, 2), (1, -1), (1, 1) or (2, 0).
std::size_t EdgeIndex(Point2 a, Point2 b)
{
    if (b < a)
    {
        std::swap(a, b);
    }
    const int deltaX = b.first - a.first;
    const int direction = deltaX == 1 ? (b.second > a.second ? 2 : 1) : deltaX == 2 ? 3 : 0;
    return static_cast<std::size_t>(a.second * kGridSide + a.first) * kEdgeDirections + direction;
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
void WriteByteString(std::string& output, const char* fieldName, const std::vector<std::uint8_t>& bytes)
{
    constexpr std::size_t kBytesPerLiteral = 128;
    output.append("    ").append(fieldName).append(" = table.concat({\n");
    for (std::size_t offset = 0; offset < bytes.size(); offset += kBytesPerLiteral)
    {
        const std::size_t end = std::min(bytes.size(), offset + kBytesPerLiteral);
        output += "        \"";
        for (std::size_t i = offset; i < end; ++i)
        {
            const unsigned int value = bytes[i];
            if (value >= 32 && value <= 126 && value != '\\' && value != '"')
            {
                output += static_cast<char>(value);
                continue;
            }
            const bool padded = i + 1 < end && bytes[i + 1] >= '0' && bytes[i + 1] <= '9';
            output += '\\';
            if (padded || value >= 100)
            {
                output += static_cast<char>('0' + value / 100);
            }
            if (padded || value >= 10)
            {
                output += static_cast<char>('0' + value / 10 % 10);
            }
            output += static_cast<char>('0' + value % 10);
        }
        output += "\",\n";
    }
    output += "    }),\n";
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
    double heightScale,
    const std::vector<std::uint8_t>& cellClasses = {})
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
        // Water is flat whatever its bed: a block of it merges when its terrain is all there.
        const std::uint8_t kind = cellClasses.empty() ? std::uint8_t{0} : cellClasses[cellZ * kCellsPerAxis + cellX];
        if (kind == kMixedCellClass)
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
            if (kind != 0)
            {
                continue;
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
                const auto kindOf = [&](int blockX, int blockZ)
                {
                    return cellClasses[blockZ * (size / 2) * kCellsPerAxis + blockX * (size / 2)];
                };
                const bool sameClass = cellClasses.empty() || (kindOf(x * 2, z * 2) == kindOf(x * 2 + 1, z * 2)
                    && kindOf(x * 2, z * 2) == kindOf(x * 2, z * 2 + 1) && kindOf(x * 2, z * 2) == kindOf(x * 2 + 1, z * 2 + 1));
                flat[level][z * count + x] = sameClass
                    && flat[level - 1][index] && flat[level - 1][index + 1]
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

// Format a duration in seconds as "4.5s", "3m 05s" or "1h 02m".
std::string FormatDuration(double seconds)
{
    const long long total = static_cast<long long>(std::llround(std::max(0.0, seconds)));
    std::ostringstream text;
    if (seconds < 59.95)
    {
        text << std::fixed << std::setprecision(1) << std::max(0.0, seconds) << 's';
        return text.str();
    }
    if (total >= 3600)
    {
        text << total / 3600 << "h " << std::setw(2) << std::setfill('0') << total % 3600 / 60 << 'm';
    }
    else
    {
        text << total / 60 << "m " << std::setw(2) << std::setfill('0') << total % 60 << 's';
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

// Run a job for every index below count on all cores, and fail with the first index's error once all have finished.
template <typename Job>
void ParallelFor(std::size_t count, Job job)
{
    std::atomic<std::size_t> next{0};
    std::vector<std::string> errors(count);
    std::vector<std::thread> threads;
    for (std::size_t thread = std::min<std::size_t>(count, std::max(1u, std::thread::hardware_concurrency())); thread > 0; --thread)
    {
        threads.emplace_back([&]()
        {
            for (std::size_t index = next++; index < count; index = next++)
            {
                try
                {
                    job(index);
                }
                catch (const std::exception& exception)
                {
                    errors[index] = exception.what();
                }
            }
        });
    }
    for (std::thread& thread : threads)
    {
        thread.join();
    }
    for (const std::string& error : errors)
    {
        if (!error.empty())
        {
            Fail(error);
        }
    }
}

/// Parts of a tile's compile whose time is totalled over all threads, to see where it goes.
enum TileStage
{
    kStageRead,
    kStageTopology,
    kStageLiquids,
    kStageSpans,
    kStageBlocking,
    kStageConnecting,
    kStageCulling,
    kStageEncoding,
    kStageCount,
};
constexpr std::array<const char*, kStageCount> kStageNames = {
    "read", "topology", "liquids", "spans", "blocked floors", "connected floors", "culling", "encoding"};
std::array<std::atomic<long long>, kStageCount> stageNanoseconds{};

/// Charges the time since its last mark to a stage.
class StageTimer
{
public:
    void Mark(TileStage stage)
    {
        const auto now = std::chrono::steady_clock::now();
        stageNanoseconds[stage] += std::chrono::duration_cast<std::chrono::nanoseconds>(now - last_).count();
        last_ = now;
    }

private:
    std::chrono::steady_clock::time_point last_ = std::chrono::steady_clock::now();
};

// Print the thread time each stage took since the last call, and start over.
void PrintStageTimes()
{
    std::cout << "  Thread time:";
    for (int stage = 0; stage < kStageCount; ++stage)
    {
        std::cout << (stage == 0 ? " " : ", ") << kStageNames[stage] << ' '
            << FormatDuration(static_cast<double>(stageNanoseconds[stage].exchange(0)) * 1e-9);
    }
    std::cout << '\n';
}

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
    const double radians = degrees * (std::numbers::pi / 180.0);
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
    fs::path surfaceDirectory; // Set when the walkable-surfaces prototype runs.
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

// Load the player size and the placements for an obstacle pass or the walkable-surfaces prototype, or return nothing when
// the rule is none and the prototype is off.
std::unique_ptr<ObstacleSet> LoadObstacles(const Options& options, const fs::path& mapDirectory, const std::vector<fs::path>& placementFiles)
{
    if (options.obstacleRule == "none")
    {
        std::cout << "Obstacles: none (terrain only)\n";
        if (options.surfaceDebug.empty())
        {
            return nullptr;
        }
    }
    auto obstacles = std::make_unique<ObstacleSet>();
    obstacles->rule = options.obstacleRule;
    obstacles->debugDirectory = options.obstacleDebug;
    obstacles->surfaceDirectory = options.surfaceDebug;
    obstacles->player = ReadPlayerSize(VersionRootOfMap(mapDirectory));
    std::cout << "Obstacle rule: " << obstacles->rule << ", step height " << kStepHeight << " yd, raster step " << kRasterStep << " yd\n";
    obstacles->Load(placementFiles);
    if (!options.obstacleDebug.empty())
    {
        fs::create_directories(options.obstacleDebug);
    }
    if (!options.surfaceDebug.empty())
    {
        fs::create_directories(options.surfaceDebug);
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

/// A triangle being clipped to an axis-aligned square.
struct ClippedPolygon
{
    std::array<Vec3, 12> points;
    std::size_t count = 0;
};

// Keep the part of a polygon on one side of a limit along X or Z.
template <bool UseX, bool KeepAbove>
void ClipPolygon(ClippedPolygon& polygon, double limit)
{
    const auto valueOf = [](const Vec3& point)
    {
        return UseX ? point.x : point.z;
    };
    const auto isInside = [&](double value)
    {
        return KeepAbove ? value >= limit : value <= limit;
    };
    bool whole = true;
    for (std::size_t index = 0; index < polygon.count; ++index)
    {
        whole = whole && isInside(valueOf(polygon.points[index]));
    }
    if (whole)
    {
        return;
    }
    ClippedPolygon clipped;
    for (std::size_t index = 0; index < polygon.count; ++index)
    {
        const Vec3& current = polygon.points[index];
        const Vec3& previous = polygon.points[index == 0 ? polygon.count - 1 : index - 1];
        const double currentValue = valueOf(current);
        const double previousValue = valueOf(previous);
        const bool currentInside = isInside(currentValue);
        if (currentInside != isInside(previousValue))
        {
            const double t = (limit - previousValue) / (currentValue - previousValue);
            clipped.points[clipped.count++] = {previous.x + (current.x - previous.x) * t, previous.y + (current.y - previous.y) * t,
                previous.z + (current.z - previous.z) * t};
        }
        if (currentInside)
        {
            clipped.points[clipped.count++] = current;
        }
    }
    polygon.count = clipped.count;
    std::copy_n(clipped.points.begin(), clipped.count, polygon.points.begin());
}

// Height range of a polygon clipped along X already, after clipping it along Z; false when nothing is left.
bool ClippedHeightRange(ClippedPolygon polygon, double minZ, double maxZ, double& low, double& high)
{
    ClipPolygon<false, true>(polygon, minZ);
    ClipPolygon<false, false>(polygon, maxZ);
    if (polygon.count == 0)
    {
        return false;
    }
    low = std::numeric_limits<double>::infinity();
    high = -std::numeric_limits<double>::infinity();
    for (std::size_t index = 0; index < polygon.count; ++index)
    {
        low = std::min(low, polygon.points[index].y);
        high = std::max(high, polygon.points[index].y);
    }
    return true;
}

// The part of a triangle between two limits along X.
ClippedPolygon ClipTriangleAlongX(const Vec3& a, const Vec3& b, const Vec3& c, double minX, double maxX)
{
    ClippedPolygon polygon;
    polygon.points[0] = a;
    polygon.points[1] = b;
    polygon.points[2] = c;
    polygon.count = 3;
    ClipPolygon<true, true>(polygon, minX);
    ClipPolygon<true, false>(polygon, maxX);
    return polygon;
}

// Height range of the part of a triangle over an axis-aligned square; false when they do not overlap.
bool ClippedHeightRange(const Vec3& a, const Vec3& b, const Vec3& c, double minX, double maxX, double minZ, double maxZ,
    double& low, double& high)
{
    return ClippedHeightRange(ClipTriangleAlongX(a, b, c, minX, maxX), minZ, maxZ, low, high);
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

/// Where a raster sample lies in its cell: the fine triangle holding it, and the weights of that triangle's second and third vertex.
struct SampleWeights
{
    int type;
    double weightB;
    double weightC;
};

const std::array<SampleWeights, kRasterPerCell * kRasterPerCell>& GetSampleWeights()
{
    static const std::array<SampleWeights, kRasterPerCell * kRasterPerCell> weights = []()
    {
        std::array<SampleWeights, kRasterPerCell * kRasterPerCell> result{};
        for (int sample = 0; sample < kRasterPerCell * kRasterPerCell; ++sample)
        {
            const double u = (sample % kRasterPerCell + 0.5) * 2.0 / kRasterPerCell; // In half-cell units from the cell's corner.
            const double v = (sample / kRasterPerCell + 0.5) * 2.0 / kRasterPerCell;
            const double du = u - 1.0;
            const double dv = v - 1.0;
            const int type = du >= std::abs(dv) ? 0 : dv >= std::abs(du) ? 1 : -du >= std::abs(dv) ? 2 : 3;
            const int* a = kRuntimePatterns[type][0];
            const int* b = kRuntimePatterns[type][1];
            const int* c = kRuntimePatterns[type][2];
            const double determinant = (b[0] - a[0]) * (c[1] - a[1]) - (c[0] - a[0]) * (b[1] - a[1]);
            result[sample] = {type, ((u - a[0]) * (c[1] - a[1]) - (c[0] - a[0]) * (v - a[1])) / determinant,
                ((b[0] - a[0]) * (v - a[1]) - (u - a[0]) * (b[1] - a[1])) / determinant};
        }
        return result;
    }();
    return weights;
}

// Terrain height under each raster sample of a cell; NaN where the sample's fine triangle is absent or lacks a height.
void CellTerrainHeights(const std::vector<bool>& occupiedSlots, const std::vector<std::uint8_t>& heightBytes, double heightMinimum,
    double heightScale, int cellX, int cellZ, std::array<double, kRasterPerCell * kRasterPerCell>& result)
{
    std::array<std::array<double, 3>, kTriangleTypeCount> heights{};
    for (int type = 0; type < kTriangleTypeCount; ++type)
    {
        bool present = occupiedSlots[type * kTrianglesPerType + cellZ * kCellsPerAxis + cellX];
        for (int vertex = 0; vertex < 3 && present; ++vertex)
        {
            const std::size_t offset = HeightSampleIndex(cellX * 2 + kRuntimePatterns[type][vertex][0], cellZ * 2 + kRuntimePatterns[type][vertex][1]) * 2;
            const unsigned int encoded = heightBytes[offset] + static_cast<unsigned int>(heightBytes[offset + 1]) * 256;
            present = encoded != kMissingHeight;
            heights[type][vertex] = heightMinimum + encoded * heightScale;
        }
        if (!present)
        {
            heights[type].fill(std::numeric_limits<double>::quiet_NaN());
        }
    }
    const auto& weights = GetSampleWeights();
    for (std::size_t sample = 0; sample < result.size(); ++sample)
    {
        const std::array<double, 3>& height = heights[weights[sample].type];
        result[sample] = height[0] + (height[1] - height[0]) * weights[sample].weightB + (height[2] - height[0]) * weights[sample].weightC;
    }
}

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

// Ground under every raster sample, from the quantized heights the runtime sees; NaN where the terrain is absent.
std::vector<float> RasterGround(const std::vector<bool>& occupiedSlots, const std::vector<std::uint8_t>& heightBytes, double heightMinimum,
    double heightScale)
{
    std::vector<float> ground(static_cast<std::size_t>(kRasterSide) * kRasterSide);
    std::array<double, kRasterPerCell * kRasterPerCell> heights{};
    for (int cell = 0; cell < kTrianglesPerType; ++cell)
    {
        const int cellX = cell % kCellsPerAxis;
        const int cellZ = cell / kCellsPerAxis;
        CellTerrainHeights(occupiedSlots, heightBytes, heightMinimum, heightScale, cellX, cellZ, heights);
        for (int sample = 0; sample < kRasterPerCell * kRasterPerCell; ++sample)
        {
            ground[static_cast<std::size_t>(cellZ * kRasterPerCell + sample / kRasterPerCell) * kRasterSide + cellX * kRasterPerCell
                + sample % kRasterPerCell] = static_cast<float>(heights[sample]);
        }
    }
    return ground;
}

// Write a raster bitmap in the format tools/benchmarks/route.lua --obstacles reads: a text header line, then one bit per
// sample, row-major by Z then X, least significant bit first.
void WriteRasterBitmap(const fs::path& path, double originX, double originZ, const std::vector<std::uint8_t>& bits)
{
    std::ofstream bitmap(path, std::ios::binary);
    bitmap << "LNMBLOCKED 1 " << FormatNumber(originX) << ' ' << FormatNumber(originZ) << ' ' << FormatNumber(kRasterStep) << ' '
        << kRasterSide << '\n';
    bitmap.write(reinterpret_cast<const char*>(bits.data()), static_cast<std::streamsize>(bits.size()));
    if (!bitmap)
    {
        Fail("error writing raster bitmap " + path.string());
    }
}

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
    const std::vector<float> ground = RasterGround(occupiedSlots, heightBytes, heightMinimum, heightScale);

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

    // The blocked-sample bitmap the route benchmark checks routes against.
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
        WriteRasterBitmap(obstacles.debugDirectory / ("blocked_" + std::to_string(tileY) + "_" + std::to_string(tileX) + ".bin"), originX,
            originZ, bits);
    }
    return result;
}

//----------------------------------------------------------------------------------------------------------------------
// Walkable surfaces prototype (docs/world-features.md#step-1-walkable-surfaces).
//
// Terrain and every placed collision mesh are rasterized together into the columns of the obstacle raster. Each column holds
// the solid spans its meshes occupy, merged where they overlap; the terrain adds a span of zero thickness at the sample's
// ground. A span's top is a walkable floor when its surface is terrain or slopes under kWalkableSlopeDegrees, no collision
// within the player's radius reaches the band from step height to player height above it, and the next span up the column
// leaves the player's height of headroom. Floors of neighboring columns within step height of each other are connected.
// The compiled data is unchanged: the result is statistics and debug output for choosing the format.

/// A solid span of one raster column.
struct SurfaceSpan
{
    float bottom = 0.0f;
    float top = 0.0f;
    std::int32_t next = -1; // The next span up the column, or -1.
    std::uint8_t flags = 0;
};

/// A walkable floor of a column: its height and its identity in the tile's union-find.
struct SurfaceFloor
{
    float height = 0.0f;
    std::int32_t id = 0;
};

using SampleMask = std::array<std::uint8_t, kSampleMaskBytes>;

bool MaskBit(const SampleMask& mask, int sample)
{
    return ((mask[sample >> 3] >> (sample & 7)) & 1) != 0;
}

void SetMaskBit(SampleMask& mask, int sample)
{
    mask[sample >> 3] = static_cast<std::uint8_t>(mask[sample >> 3] | (1u << (sample & 7)));
}

// The sample at position k along a side of a cell, numbered sampleZ * kRasterPerCell + sampleX.
int EdgeSample(int side, int k)
{
    switch (side)
    {
    case 0:
        return k * kRasterPerCell + kRasterPerCell - 1;
    case 1:
        return (kRasterPerCell - 1) * kRasterPerCell + k;
    case 2:
        return k * kRasterPerCell;
    default:
        return k;
    }
}

/// A connected piece of a cell's walkable floors away from terrain level.
struct LayerPiece
{
    int cell = 0;
    SampleMask mask{};
    float low = 0.0f;
    float high = 0.0f;
    std::int32_t component = 0; // Tile-local component number.
    int samples = 0;
};

/// A connection from a node of a cell to a node of the same or an adjacent cell. Before encoding, a layer node is
/// kLayerNodeBase plus the piece's index in its tile.
struct LayerLink
{
    int cell = 0;
    std::uint32_t source = 0;
    std::uint8_t direction = 0; // 0 for the same cell, else the side plus one.
    bool crossTile = false; // The target lies in the neighboring tile across that side.
    std::uint32_t target = 0;
    std::uint8_t sample = 0; // The source-side sample where the connection crosses.
};

/// A walkable floor of a tile's border column, for joining tiles.
struct SeamFloor
{
    float height = 0.0f;
    std::int32_t component = 0;
    std::uint32_t node = kNoSurfaceNode; // As in LayerLink; kNoSurfaceNode for ground outside its triangle's main piece.
    bool level = false; // At terrain level.
    bool swum = false; // At terrain level in swum water.
};

/// The floors of one side of a tile, column by column along it.
struct SurfaceSeam
{
    std::vector<std::uint32_t> first; // kRasterSide + 1 offsets into floors.
    std::vector<SeamFloor> floors;
};

/// The walkable-surfaces encoding of one tile, before tiles are joined and unreachable pieces dropped.
struct SurfaceEncoding
{
    std::vector<std::int32_t> groundMaskOf; // Per cell, its index in groundMasks, or -1.
    std::vector<SampleMask> groundMasks; // Walkable terrain-level samples of each masked cell.
    std::vector<SampleMask> majorMasks; // The samples of each triangle's largest walkable piece.
    std::vector<std::uint8_t> openSides; // Bit t: triangle t's outer side is open; bit 4 + t: its side to triangle t + 1.
    std::vector<bool> carvedSlots; // Present triangles without a walkable sample.
    std::vector<bool> coveredSlots; // Steep triangles walked only on the gentle floor of placed collision that covers them.
    std::vector<std::uint8_t> moveClasses; // With liquids, the movement class of every triangle slot.
    std::vector<LayerPiece> pieces;
    std::vector<LayerLink> links;
    std::vector<std::uint8_t> seeded; // Per component: it holds the ground of a column without collision.
    std::vector<std::uint8_t> kept; // Per component: a path from such open ground reaches it.
    std::vector<std::uint8_t> borderGround; // Per component: it holds kept ground, reaches the border and is not seeded here.
    std::vector<std::int32_t> pieceNode; // Per piece once kept pieces are numbered: its node in its cell, or -1.
    std::array<SurfaceSeam, 4> seams;
};

/// Culled ground that a player could drop into from kept floor beside it, with a clear fall.
struct DropPocket
{
    double worldX = 0.0; // A sample of the pocket.
    double worldY = 0.0;
    std::size_t samples = 0; // Culled samples of the pocket's component in the tile.
    std::size_t entries = 0; // Those with a drop into them.
};

/// Walkable-surfaces prototype result for one tile.
struct TileSurfaces
{
    bool built = false;
    std::size_t touchedColumns = 0; // Columns holding placed collision, or within its reach.
    std::size_t floors = 0; // Walkable floors.
    std::size_t elevatedFloors = 0; // Walkable floors over a terrain hole or more than step height from the ground.
    std::array<std::size_t, kSurfaceFloorBuckets> columnsByFloors{}; // Columns by their number of walkable floors.
    std::size_t maximumFloors = 0;
    double maximumWorldX = 0.0; // Where a column holds the most floors.
    double maximumWorldY = 0.0;
    std::size_t layerLinks = 0; // Connections between floors of different ranks in their columns.
    std::size_t components = 0; // Connected groups of walkable floors within the tile.
    std::size_t elevatedComponents = 0; // Components without a floor at terrain level.
    std::size_t smallComponents = 0; // Components of fewer floors than a cell has samples.
    std::size_t blockedSamples = 0; // Samples with ground but no walkable floor within step height of it.
    std::size_t culledSamples = 0; // Of those, samples whose ground floor no step-height path joins to open ground.
    std::vector<DropPocket> dropPockets; // Culled components a player could drop into.
    std::size_t swimFloors = 0; // Swim floors outside deep water.
    std::size_t deepFloors = 0; // Swim floors in deep water.
    std::size_t blockedSwimSamples = 0; // Samples of swum water without a swim floor, under or inside collision.
    std::size_t diveSamples = 0; // Of those, samples where a player fits under the collision, ignoring its radius.
    std::size_t shorePairs = 0; // Neighboring samples without collision where swimming starts.
    std::size_t brokenShorePairs = 0; // Of those, pairs over continuous ground whose floors do not connect.
    double brokenWorldX = 0.0; // One such pair.
    double brokenWorldY = 0.0;
    std::size_t cutSwimSamples = 0; // Samples of swum water dropped because the water ends there beside lower ground or water.
    std::size_t swimTriangles = 0; // Triangles coded as water outside deep water.
    std::size_t deepTriangles = 0;
    std::size_t mixedTriangles = 0; // Triangles holding both swum water and dry ground.
    std::size_t steepShoreTriangles = 0; // Of those, steep ones, which keep their steep code.
    std::size_t cutSeamPairs = 0; // Sample pairs across tile seams where water ends more than step height above its neighbor.
    std::size_t objectLandings = 0; // Connections between swim floors and walkable ones where placed collision is involved.
    std::size_t maskedCells = 0; // Cells whose present triangles are partly blocked.
    std::size_t carvedTriangles = 0; // Present triangles without a walkable sample.
    std::size_t coveredTriangles = 0; // Steep triangles under a gentle floor, coded walkable.
    std::size_t coveredSteepTriangles = 0; // Steep triangles under a floor that is steep, uneven or too small to judge.
    std::size_t partlyCoveredTriangles = 0; // Steep triangles with both covered and bare walkable samples.
    std::size_t splitTriangles = 0; // Triangles whose walkable samples form more than one piece.
    std::size_t minorSamples = 0; // Walkable samples outside their triangle's largest piece.
    std::size_t pieces = 0; // Layer pieces before unreachable ones are dropped.
    std::size_t keptPieces = 0;
    std::size_t keptLinks = 0;
    std::size_t unreachableLinks = 0; // Links within the tile dropped because their ground triangle cannot reach the crossing.
    std::size_t extendedGroups = 0;
    std::size_t layerCells = 0;
    std::size_t groundMaskRecords = 0; // Distinct ground masks.
    std::size_t layerMaskRecords = 0; // Distinct partial layer piece masks.
};

// The triangle each sample of a cell belongs to: the lowest type containing its center, so samples on a diagonal belong
// to the lower of its two triangles.
const std::array<std::uint8_t, kCellSamples>& SampleTriangles()
{
    static const std::array<std::uint8_t, kCellSamples> triangles = []()
    {
        std::array<std::uint8_t, kCellSamples> result{};
        const RasterCellMasks& masks = GetRasterCellMasks();
        for (int sample = 0; sample < kCellSamples; ++sample)
        {
            int type = 0;
            while (type + 1 < kTriangleTypeCount && (masks.triangle[sample] & (1u << type)) == 0)
            {
                ++type;
            }
            result[sample] = static_cast<std::uint8_t>(type);
        }
        return result;
    }();
    return triangles;
}

// Whether a route on a ground triangle can reach a link's crossing: the point half a sample from the sample's center toward
// its neighbor, by side 0 +X, 1 +Z, 2 -X, 3 -Z, or -1 for no offset, must lie in the triangle's closed region. A cell's corner
// samples belong to one of the two triangles meeting there, and the other one's side is out of their triangle's reach.
bool IsLinkCrossingReachable(std::uint32_t node, int sample, double offsetX, double offsetZ)
{
    if (node >= static_cast<std::uint32_t>(kLayerNodeBase))
    {
        return true;
    }
    const double x = sample % kRasterPerCell + 0.5 + offsetX - kRasterPerCell / 2.0;
    const double z = sample / kRasterPerCell + 0.5 + offsetZ - kRasterPerCell / 2.0;
    switch (node)
    {
    case 0:
        return x >= std::abs(z);
    case 1:
        return z >= std::abs(x);
    case 2:
        return -x >= std::abs(z);
    default:
        return -z >= std::abs(x);
    }
}

/// What a raster sample under a liquid surface is.
enum LiquidClass
{
    kLiquidShallow, // Water shallower than the swim depth: ordinary ground, which does not slow the player.
    kLiquidSwim,
    kLiquidDeep, // Swimming where the chunk's deep attribute is set.
    kLiquidHazard, // A hazard of any depth.
    kLiquidClassCount,
};

/// The liquid over every raster sample of a tile.
struct LiquidColumns
{
    std::vector<std::uint8_t> classes; // LiquidClass, or kLiquidNone.
    std::vector<float> surfaces; // Surface height where there is liquid.
    double swimDepth = 0.0;
};

bool TriangleGradient(const std::vector<std::uint8_t>& heightBytes, double heightMinimum, double heightScale,
    int cellX, int cellZ, int size, int type, double& gradientX, double& gradientZ);

// Build a tile's column heightfield, keep its walkable floors, connect them and write the debug output. With an encoding,
// also derive the tile's ground masks, layer pieces, links and seams (see docs/world-features.md#phase-2-format). Ground
// that no step-height path joins to open ground is culled, unless it reaches the tile's border; cull names the border
// components, by number, that the joined map found unreached, for a second compile of the tile. With liquids, water deep
// enough to swim replaces the terrain as its column's base floor, at the height of a swimmer's feet: the surface minus the
// swim depth. It thus meets the bed where the player starts to swim, and the step, headroom and radius rules apply to the
// swimmer unchanged. Floors under such water, and under a hazard's surface, stop being floors.
TileSurfaces BuildSurfaces(const ObstacleSet& obstacles, int tileY, int tileX, double originX, double originZ,
    const std::vector<bool>& occupiedSlots, const std::vector<std::uint8_t>& heightBytes, double heightMinimum, double heightScale,
    SurfaceEncoding* encoding, const std::vector<std::int32_t>* cull, const LiquidColumns* liquids)
{
    TileSurfaces result;
    result.built = true;
    StageTimer timer;
    const std::vector<float> ground = RasterGround(occupiedSlots, heightBytes, heightMinimum, heightScale);
    const std::size_t columnCount = ground.size();
    const double radius = obstacles.player.radius;
    const double radiusSquared = radius * radius;
    const double headroom = obstacles.player.height;
    const double step = kStepHeight;
    const auto liquidClass = [&](std::size_t column)
    {
        return liquids == nullptr ? kLiquidNone : liquids->classes[column];
    };
    const auto isSwum = [&](std::size_t column)
    {
        const std::uint8_t kind = liquidClass(column);
        return kind == kLiquidSwim || kind == kLiquidDeep;
    };
    std::vector<float> base = ground; // Each column's base floor: its ground or the feet of a swimmer, NaN where there is none.
    for (std::size_t column = 0; liquids != nullptr && column < columnCount; ++column)
    {
        if (isSwum(column))
        {
            base[column] = static_cast<float>(liquids->surfaces[column] - liquids->swimDepth);
        }
        else if (liquidClass(column) == kLiquidHazard)
        {
            base[column] = std::numeric_limits<float>::quiet_NaN();
        }
    }
    // Where the client's liquid layer ends over ground it should cover, or steps at a waterfall, the water stops more than step
    // height above what lies beside it. The encoding drops those edge samples of the water, so that no triangle crosses the gap.
    // A dry cliff above water stays joined: its steep code lets a player down.
    std::vector<std::size_t> cuts;
    for (std::size_t column = 0; encoding != nullptr && liquids != nullptr && column < columnCount; ++column)
    {
        if (!isSwum(column))
        {
            continue;
        }
        const std::size_t sampleX = column % kRasterSide;
        const auto drops = [&](std::size_t neighbor)
        {
            return base[column] - base[neighbor] > step;
        };
        if ((sampleX + 1 < kRasterSide && drops(column + 1)) || (sampleX > 0 && drops(column - 1))
            || (column + kRasterSide < columnCount && drops(column + kRasterSide)) || (column >= kRasterSide && drops(column - kRasterSide)))
        {
            cuts.push_back(column);
        }
    }
    for (const std::size_t column : cuts)
    {
        base[column] = std::numeric_limits<float>::quiet_NaN();
    }
    result.cutSwimSamples = cuts.size();
    if (radius >= kGridStep * 2.0)
    {
        Fail("the player's radius exceeds a cell");
    }
    const double walkableNormal = std::cos(kWalkableSlopeDegrees * (std::numbers::pi / 180.0));
    std::vector<std::int32_t> head(columnCount, -1);
    std::vector<std::uint8_t> touched(columnCount, 0);
    std::vector<std::uint8_t> touchedCells(static_cast<std::size_t>(kTrianglesPerType), 0); // Cells holding a touched column.
    const auto cellOf = [](std::size_t column)
    {
        return column / kRasterSide / kRasterPerCell * kCellsPerAxis + column % kRasterSide / kRasterPerCell;
    };
    std::vector<SurfaceSpan> spans;
    std::vector<std::int32_t> freeSpans;

    // A column without collision holds only its base floor, implicitly; touching it stores that floor as a span.
    const auto touch = [&](std::size_t column)
    {
        if (touched[column])
        {
            return;
        }
        touched[column] = 1;
        touchedCells[cellOf(column)] = 1;
        if (!std::isnan(base[column]))
        {
            spans.push_back({base[column], base[column], -1, kSpanWalkableTop});
            head[column] = static_cast<std::int32_t>(spans.size() - 1);
        }
    };

    // Insert a span into a column, merging the spans it overlaps. The merged top keeps the flags of the highest surface,
    // or of every surface within step height of it, so that a steep edge does not hide a floor it borders.
    const auto addSpan = [&](std::size_t column, float bottom, float top, std::uint8_t flags)
    {
        touch(column);
        std::int32_t previous = -1;
        std::int32_t current = head[column];
        while (current != -1 && spans[current].bottom <= top)
        {
            const SurfaceSpan other = spans[current];
            if (other.top < bottom)
            {
                previous = current;
                current = other.next;
                continue;
            }
            if (other.top > top + step)
            {
                flags = other.flags;
            }
            else if (other.top >= top - step)
            {
                flags |= other.flags;
            }
            bottom = std::min(bottom, other.bottom);
            top = std::max(top, other.top);
            freeSpans.push_back(current);
            if (previous == -1)
            {
                head[column] = other.next;
            }
            else
            {
                spans[previous].next = other.next;
            }
            current = other.next;
        }
        std::int32_t index = 0;
        if (freeSpans.empty())
        {
            index = static_cast<std::int32_t>(spans.size());
            spans.emplace_back();
        }
        else
        {
            index = freeSpans.back();
            freeSpans.pop_back();
        }
        spans[index] = {bottom, top, current, flags};
        if (previous == -1)
        {
            head[column] = index;
        }
        else
        {
            spans[previous].next = index;
        }
    };

    // Mark the floors a triangle blocks: those with part of the triangle within the player's radius in the band above them.
    // Terrain triangles are tested only against touched columns and floors away from the ground, which carving ignored.
    const auto blockFloors = [&](const Vec3& a, const Vec3& b, const Vec3& c, bool terrain)
    {
        const double minX = std::min({a.x, b.x, c.x});
        const double maxX = std::max({a.x, b.x, c.x});
        const double minZ = std::min({a.z, b.z, c.z});
        const double maxZ = std::max({a.z, b.z, c.z});
        const int firstX = std::max(0, static_cast<int>(std::ceil((minX - radius - originX) / kRasterStep - 0.5)));
        const int lastX = std::min(kRasterSide - 1, static_cast<int>(std::floor((maxX + radius - originX) / kRasterStep - 0.5)));
        const int firstZ = std::max(0, static_cast<int>(std::ceil((minZ - radius - originZ) / kRasterStep - 0.5)));
        const int lastZ = std::min(kRasterSide - 1, static_cast<int>(std::floor((maxZ + radius - originZ) / kRasterStep - 0.5)));
        const double lowest = std::min({a.y, b.y, c.y});
        const double highest = std::max({a.y, b.y, c.y});
        const auto canBlock = [&](const SurfaceSpan& span, double height)
        {
            const double floor = span.top;
            return (span.flags & kSpanWalkableTop) != 0 && (span.flags & kSpanBlockedTop) == 0
                && !(terrain && !std::isnan(height) && std::abs(floor - height) <= step)
                && highest > floor + step && lowest <= floor + headroom;
        };
        for (int sampleZ = firstZ; sampleZ <= lastZ; ++sampleZ)
        {
            const double z = originZ + (sampleZ + 0.5) * kRasterStep;
            for (int sampleX = firstX; sampleX <= lastX; ++sampleX)
            {
                const std::size_t column = static_cast<std::size_t>(sampleZ) * kRasterSide + sampleX;
                const double height = base[column];
                if (!touched[column])
                {
                    if (terrain || std::isnan(height) || highest <= height + step || lowest > height + headroom)
                    {
                        continue;
                    }
                }
                else
                {
                    // Most columns have no floor this triangle could block; tell so from the heights alone.
                    bool reaches = false;
                    for (std::int32_t index = head[column]; index != -1 && !reaches; index = spans[index].next)
                    {
                        reaches = canBlock(spans[index], height);
                    }
                    if (!reaches)
                    {
                        continue;
                    }
                }
                const double x = originX + (sampleX + 0.5) * kRasterStep;
                if (PointTriangleDistanceSquared(x, z, a, b, c) > radiusSquared)
                {
                    continue;
                }
                touch(column);
                bool clipped = false;
                double low = 0.0;
                double high = 0.0;
                bool overlaps = true;
                for (std::int32_t index = head[column]; index != -1; index = spans[index].next)
                {
                    SurfaceSpan& span = spans[index];
                    const double floor = span.top;
                    if (!canBlock(span, height))
                    {
                        continue;
                    }
                    if (lowest <= floor + step || highest > floor + headroom)
                    {
                        // The triangle crosses a band limit: use only its part near the sample.
                        if (!clipped)
                        {
                            clipped = true;
                            overlaps = ClippedHeightRange(a, b, c, x - radius, x + radius, z - radius, z + radius, low, high);
                        }
                        if (!overlaps || high <= floor + step || low > floor + headroom)
                        {
                            continue;
                        }
                    }
                    span.flags |= kSpanBlockedTop;
                }
            }
        }
    };

    std::vector<std::uint32_t> noInstances;
    const auto found = obstacles.tileInstances.find(tileY * 64 + tileX);
    const std::vector<std::uint32_t>& instanceIndices = found == obstacles.tileInstances.end() ? noInstances : found->second;
    // The placed collision triangles within the player's radius of the tile.
    std::vector<std::array<Vec3, 3>> collision;
    std::vector<Vec3> placed;
    for (const std::uint32_t instanceIndex : instanceIndices)
    {
        const PlacedInstance& instance = obstacles.instances[instanceIndex];
        placed.clear();
        for (const Vec3& vertex : instance.mesh->vertices)
        {
            placed.push_back(ObstacleSet::Place(instance, vertex));
        }
        const double reach = radius + kRasterStep;
        for (const Face& face : instance.mesh->faces)
        {
            const Vec3& a = placed[face.indices[0]];
            const Vec3& b = placed[face.indices[1]];
            const Vec3& c = placed[face.indices[2]];
            if (std::max({a.x, b.x, c.x}) >= originX - reach && std::min({a.x, b.x, c.x}) <= originX + kTileSize + reach
                && std::max({a.z, b.z, c.z}) >= originZ - reach && std::min({a.z, b.z, c.z}) <= originZ + kTileSize + reach)
            {
                collision.push_back({a, b, c});
            }
        }
    }

    // Rasterize every placed collision triangle into the columns it overlaps.
    std::vector<ClippedPolygon> slices; // The triangle clipped to each raster column along X.
    for (const auto& [a, b, c] : collision)
    {
        const int firstX = std::max(0, static_cast<int>(std::floor((std::min({a.x, b.x, c.x}) - originX) / kRasterStep)));
        const int lastX = std::min(kRasterSide - 1, static_cast<int>(std::floor((std::max({a.x, b.x, c.x}) - originX) / kRasterStep)));
        const int firstZ = std::max(0, static_cast<int>(std::floor((std::min({a.z, b.z, c.z}) - originZ) / kRasterStep)));
        const int lastZ = std::min(kRasterSide - 1, static_cast<int>(std::floor((std::max({a.z, b.z, c.z}) - originZ) / kRasterStep)));
        if (firstX > lastX || firstZ > lastZ)
        {
            continue;
        }
        const double normalX = (b.y - a.y) * (c.z - a.z) - (b.z - a.z) * (c.y - a.y);
        const double normalY = (b.z - a.z) * (c.x - a.x) - (b.x - a.x) * (c.z - a.z);
        const double normalZ = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x);
        const double normalLength = std::sqrt(normalX * normalX + normalY * normalY + normalZ * normalZ);
        const std::uint8_t flags = normalLength > 0.0 && std::abs(normalY) >= walkableNormal * normalLength ? kSpanWalkableTop : 0;
        slices.clear();
        for (int sampleX = firstX; sampleX <= lastX; ++sampleX)
        {
            const double x = originX + sampleX * kRasterStep;
            slices.push_back(ClipTriangleAlongX(a, b, c, x, x + kRasterStep));
        }
        for (int sampleZ = firstZ; sampleZ <= lastZ; ++sampleZ)
        {
            const double z = originZ + sampleZ * kRasterStep;
            for (int sampleX = firstX; sampleX <= lastX; ++sampleX)
            {
                double low = 0.0;
                double high = 0.0;
                if (ClippedHeightRange(slices[sampleX - firstX], z, z + kRasterStep, low, high))
                {
                    addSpan(static_cast<std::size_t>(sampleZ) * kRasterSide + sampleX, static_cast<float>(low), static_cast<float>(high),
                        flags);
                }
            }
        }
    }

    timer.Mark(kStageSpans);

    // Block floors under collision in their headroom band: placed collision first, then the terrain.
    for (const auto& [a, b, c] : collision)
    {
        blockFloors(a, b, c, false);
    }
    for (int triangle = 0; triangle < kTriangleSlotCount; ++triangle)
    {
        if (!occupiedSlots[triangle])
        {
            continue;
        }
        const int type = triangle / kTrianglesPerType;
        const int cellZ = triangle % kTrianglesPerType / kCellsPerAxis;
        const int cellX = triangle % kCellsPerAxis;
        // Terrain blocks floors in touched columns only, and the player's radius reaches no farther than the next cell.
        bool near = false;
        for (int z = std::max(0, cellZ - 1); z <= std::min(kCellsPerAxis - 1, cellZ + 1) && !near; ++z)
        {
            for (int x = std::max(0, cellX - 1); x <= std::min(kCellsPerAxis - 1, cellX + 1); ++x)
            {
                near = near || touchedCells[z * kCellsPerAxis + x] != 0;
            }
        }
        if (!near)
        {
            continue;
        }
        std::array<Vec3, 3> points{};
        bool missing = false;
        for (int vertex = 0; vertex < 3; ++vertex)
        {
            const int gridX = cellX * 2 + kRuntimePatterns[type][vertex][0];
            const int gridZ = cellZ * 2 + kRuntimePatterns[type][vertex][1];
            const std::size_t offset = HeightSampleIndex(gridX, gridZ) * 2;
            const unsigned int encoded = heightBytes[offset] + static_cast<unsigned int>(heightBytes[offset + 1]) * 256;
            missing = missing || encoded == kMissingHeight;
            points[vertex] = {originX + gridX * kGridStep, heightMinimum + encoded * heightScale, originZ + gridZ * kGridStep};
        }
        if (!missing)
        {
            blockFloors(points[0], points[1], points[2], true);
        }
    }

    timer.Mark(kStageBlocking);

    // Whether a height lies under the swimmer's level or under a hazard's surface, over the bed. Floors below the bed, such
    // as those of a cave under a lake, are dry.
    const auto isSubmerged = [&](std::size_t column, float height)
    {
        if (std::isnan(ground[column]) || height < ground[column] - step)
        {
            return false;
        }
        return isSwum(column) ? height < liquids->surfaces[column] - liquids->swimDepth - kSwimFloorTolerance
            : liquidClass(column) == kLiquidHazard && height < liquids->surfaces[column];
    };
    // The walkable floors of a column, bottom up.
    const auto floorsOf = [&](std::size_t column, std::vector<SurfaceFloor>& floors)
    {
        floors.clear();
        if (!touched[column])
        {
            if (!std::isnan(base[column]))
            {
                floors.push_back({base[column], static_cast<std::int32_t>(column)});
            }
            return;
        }
        for (std::int32_t index = head[column]; index != -1; index = spans[index].next)
        {
            const SurfaceSpan& span = spans[index];
            if ((span.flags & kSpanWalkableTop) != 0 && (span.flags & kSpanBlockedTop) == 0
                && (span.next == -1 || spans[span.next].bottom - span.top >= headroom) && !isSubmerged(column, span.top))
            {
                floors.push_back({span.top, static_cast<std::int32_t>(columnCount + index)});
            }
        }
    };
    const auto atTerrainLevel = [&](std::size_t column, float height)
    {
        return !std::isnan(base[column]) && std::abs(height - base[column]) <= step;
    };
    // The floor of a neighboring column a floor connects to, or -1: the one within step height. At most one can be, given the
    // headroom. Terrain-level floors farther apart are not joined: across a near-vertical face of the raster, a player can at
    // most drop, and joining them would connect pockets sealed inside models to the open ground (see
    // docs/world-features.md#phase-3-results).
    const auto matchFloor = [&](const std::vector<SurfaceFloor>& floors, float height)
    {
        for (std::size_t index = 0; index < floors.size(); ++index)
        {
            if (std::abs(floors[index].height - height) <= step)
            {
                return static_cast<int>(index);
            }
        }
        return -1;
    };

    // Connect floors of neighboring columns within step height of each other.
    std::vector<std::int32_t> parent(columnCount + spans.size());
    for (std::size_t index = 0; index < parent.size(); ++index)
    {
        parent[index] = static_cast<std::int32_t>(index);
    }
    const auto findRoot = [&](std::int32_t id)
    {
        while (parent[id] != id)
        {
            parent[id] = parent[parent[id]];
            id = parent[id];
        }
        return id;
    };
    // Roots are the lowest IDs of their sets, which lie behind the scan, so that finding one takes few steps.
    const auto join = [&](std::int32_t first, std::int32_t second)
    {
        first = findRoot(first);
        second = findRoot(second);
        parent[std::max(first, second)] = std::min(first, second);
    };
    std::vector<SurfaceFloor> here;
    std::vector<SurfaceFloor> there;
    std::vector<std::uint8_t> bits(columnCount / 8, 0);
    std::vector<std::uint8_t> layered(columnCount, 0); // The column has a walkable floor away from terrain level.
    std::vector<std::uint8_t> layeredCells(static_cast<std::size_t>(kTrianglesPerType), 0); // The cell holds such a column.
    std::vector<std::uint8_t> groundWalk(columnCount, 0); // The column has a walkable floor at terrain level.
    for (int sampleZ = 0; sampleZ < kRasterSide; ++sampleZ)
    {
        for (int sampleX = 0; sampleX < kRasterSide; ++sampleX)
        {
            const std::size_t column = static_cast<std::size_t>(sampleZ) * kRasterSide + sampleX;
            const bool hasRight = sampleX + 1 < kRasterSide;
            const bool hasBelow = sampleZ + 1 < kRasterSide;
            if (!touched[column] && !(hasRight && touched[column + 1]) && !(hasBelow && touched[column + kRasterSide])
                && !std::isnan(base[column]) && !(hasRight && isSwum(column + 1) != isSwum(column))
                && !(hasBelow && isSwum(column + kRasterSide) != isSwum(column)) && result.maximumFloors > 0)
            {
                // Open ground or open water beside the same, as most columns are: its only floor joins those within step height.
                if (isSwum(column))
                {
                    ++(liquidClass(column) == kLiquidDeep ? result.deepFloors : result.swimFloors);
                }
                ++result.floors;
                ++result.columnsByFloors[1];
                groundWalk[column] = 1;
                if (hasRight && std::abs(base[column + 1] - base[column]) <= step)
                {
                    join(static_cast<std::int32_t>(column), static_cast<std::int32_t>(column + 1));
                }
                if (hasBelow && std::abs(base[column + kRasterSide] - base[column]) <= step)
                {
                    join(static_cast<std::int32_t>(column), static_cast<std::int32_t>(column + kRasterSide));
                }
                continue;
            }
            result.touchedColumns += touched[column];
            floorsOf(column, here);
            result.floors += here.size();
            ++result.columnsByFloors[std::min<std::size_t>(here.size(), kSurfaceFloorBuckets - 1)];
            if (here.size() > result.maximumFloors)
            {
                result.maximumFloors = here.size();
                result.maximumWorldX = originZ + (sampleZ + 0.5) * kRasterStep;
                result.maximumWorldY = originX + (sampleX + 0.5) * kRasterStep;
            }
            bool groundWalkable = false;
            for (const SurfaceFloor& floor : here)
            {
                const bool level = atTerrainLevel(column, floor.height);
                groundWalkable = groundWalkable || level;
                result.elevatedFloors += level ? 0 : 1;
                layered[column] |= level ? 0 : 1;
            }
            layeredCells[cellOf(column)] |= layered[column];
            if (!std::isnan(ground[column]) && !groundWalkable)
            {
                ++result.blockedSamples;
                bits[column / 8] |= static_cast<std::uint8_t>(1u << (column % 8));
            }
            groundWalk[column] = groundWalkable ? 1 : 0;
            const auto swims = [&](std::size_t where, float height)
            {
                return isSwum(where) && std::abs(height - base[where]) <= kSwimFloorTolerance;
            };
            if (isSwum(column))
            {
                const bool swum = std::any_of(here.begin(), here.end(), [&](const SurfaceFloor& floor) { return swims(column, floor.height); });
                ++(!swum ? result.blockedSwimSamples : liquidClass(column) == kLiquidDeep ? result.deepFloors : result.swimFloors);
                // Under a low dock or through a wreck the surface is blocked, but a diver may fit below.
                bool dives = false;
                float below = ground[column];
                for (std::int32_t index = head[column]; !swum && !dives && index != -1; index = spans[index].next)
                {
                    if (spans[index].top < ground[column] - step || spans[index].top == base[column])
                    {
                        continue;
                    }
                    dives = below < base[column] && spans[index].bottom - below >= headroom;
                    below = std::max(below, spans[index].top);
                }
                result.diveSamples += dives ? 1 : 0;
            }
            for (int direction = 0; direction < 2; ++direction)
            {
                if ((direction == 0 && sampleX + 1 >= kRasterSide) || (direction == 1 && sampleZ + 1 >= kRasterSide))
                {
                    continue;
                }
                const std::size_t neighbor = direction == 0 ? column + 1 : column + kRasterSide;
                floorsOf(neighbor, there);
                // Where a liquid layer ends over ground it should cover, the bed goes on but the base floor jumps.
                if (isSwum(column) != isSwum(neighbor) && !touched[column] && !touched[neighbor] && !here.empty() && !there.empty())
                {
                    ++result.shorePairs;
                    if (std::abs(base[column] - base[neighbor]) > step && std::abs(ground[column] - ground[neighbor]) <= step)
                    {
                        ++result.brokenShorePairs;
                        result.brokenWorldX = originZ + (sampleZ + 0.5) * kRasterStep;
                        result.brokenWorldY = originX + (sampleX + 0.5) * kRasterStep;
                    }
                }
                for (std::size_t rank = 0; rank < here.size(); ++rank)
                {
                    const int match = matchFloor(there, here[rank].height);
                    if (match < 0)
                    {
                        continue;
                    }
                    result.objectLandings += swims(column, here[rank].height) != swims(neighbor, there[match].height)
                        && (touched[column] || touched[neighbor]) ? 1 : 0;
                    join(here[rank].id, there[match].id);
                    result.layerLinks += static_cast<std::size_t>(match) != rank ? 1 : 0;
                }
            }
        }
    }

    timer.Mark(kStageConnecting);

    // Flag each component: it has a floor, one at terrain level, the ground of a column without collision, which is open to
    // the sky and seeds reachability, and a floor on the tile's border, where it may join a neighboring tile's.
    constexpr std::uint8_t kComponentAny = 1;
    constexpr std::uint8_t kComponentLevel = 2;
    constexpr std::uint8_t kComponentOpen = 4;
    constexpr std::uint8_t kComponentBorder = 8;
    std::vector<std::uint8_t> rootFlags(parent.size(), 0);
    std::vector<std::uint32_t> rootSizes(parent.size(), 0);
    for (std::size_t column = 0; column < columnCount; ++column)
    {
        const std::size_t sampleX = column % kRasterSide;
        const std::size_t sampleZ = column / kRasterSide;
        const bool border = sampleX == 0 || sampleZ == 0 || sampleX + 1 == kRasterSide || sampleZ + 1 == kRasterSide;
        if (!touched[column])
        {
            if (!std::isnan(base[column]))
            {
                const std::int32_t root = findRoot(static_cast<std::int32_t>(column));
                rootFlags[root] |= static_cast<std::uint8_t>(kComponentAny | kComponentLevel | kComponentOpen | (border ? kComponentBorder : 0));
                ++rootSizes[root];
            }
            continue;
        }
        floorsOf(column, here);
        for (const SurfaceFloor& floor : here)
        {
            const std::int32_t root = findRoot(floor.id);
            rootFlags[root] |= static_cast<std::uint8_t>(kComponentAny | (atTerrainLevel(column, floor.height) ? kComponentLevel : 0)
                | (!touched[column] ? kComponentOpen : 0) | (border ? kComponentBorder : 0));
            ++rootSizes[root];
        }
    }

    // Number the components in the order of their roots, which is the same for every compile of the tile.
    std::vector<std::int32_t> componentNumber(parent.size(), -1);
    std::int32_t componentCount = 0;
    for (std::size_t root = 0; root < rootFlags.size(); ++root)
    {
        if (rootFlags[root] != 0)
        {
            componentNumber[root] = componentCount++;
        }
    }

    // Cull ground that no step-height path joins to open ground, such as the terrain sealed inside a model under a ramp.
    // Ground on the tile's border is kept unless cull names its component, since the masks are encoded before tiles join.
    const auto culled = [&](std::int32_t root)
    {
        const std::uint8_t flags = rootFlags[root];
        if ((flags & kComponentOpen) != 0)
        {
            return false;
        }
        return (flags & kComponentBorder) == 0
            || (cull != nullptr && std::binary_search(cull->begin(), cull->end(), componentNumber[root]));
    };
    std::vector<std::int32_t> culledRoot(columnCount, -1);
    for (std::size_t column = 0; column < columnCount; ++column)
    {
        if (!groundWalk[column] || !touched[column]) // Ground without collision is open, and never culled.
        {
            continue;
        }
        floorsOf(column, here);
        for (const SurfaceFloor& floor : here)
        {
            const std::int32_t root = findRoot(floor.id);
            if (atTerrainLevel(column, floor.height) && culled(root))
            {
                spans[floor.id - static_cast<std::int32_t>(columnCount)].flags |= kSpanBlockedTop;
                groundWalk[column] = 0;
                culledRoot[column] = root;
                bits[column / 8] |= static_cast<std::uint8_t>(1u << (column % 8));
                ++result.blockedSamples;
                ++result.culledSamples;
            }
        }
    }

    // Find the culled pockets a player could drop into: a kept floor beside a culled sample, more than step height above its
    // ground, with nothing in the culled column from step height over its ground to the player's height over that floor.
    // The runtime's rules do not model such falls, so these pockets are culled; they are counted to know how many there are.
    std::unordered_map<std::int32_t, std::size_t> pocketOf;
    std::vector<DropPocket> pockets;
    for (std::size_t column = 0; column < columnCount; ++column)
    {
        const std::int32_t root = culledRoot[column];
        if (root < 0)
        {
            continue;
        }
        const int sampleX = static_cast<int>(column % kRasterSide);
        const int sampleZ = static_cast<int>(column / kRasterSide);
        const auto inserted = pocketOf.emplace(root, pockets.size());
        if (inserted.second)
        {
            DropPocket pocket;
            pocket.worldX = originZ + (sampleZ + 0.5) * kRasterStep;
            pocket.worldY = originX + (sampleX + 0.5) * kRasterStep;
            pockets.push_back(pocket);
        }
        DropPocket& pocket = pockets[inserted.first->second];
        ++pocket.samples;
        bool entry = false;
        for (int side = 0; side < 4 && !entry; ++side)
        {
            const int x = sampleX + kSideX[side];
            const int z = sampleZ + kSideZ[side];
            if (x < 0 || x >= kRasterSide || z < 0 || z >= kRasterSide)
            {
                continue;
            }
            floorsOf(static_cast<std::size_t>(z) * kRasterSide + x, there);
            for (const SurfaceFloor& floor : there)
            {
                if (floor.height <= base[column] + step || culled(findRoot(floor.id)))
                {
                    continue;
                }
                bool clear = true;
                for (std::int32_t index = head[column]; index != -1 && clear; index = spans[index].next)
                {
                    clear = !(spans[index].top > base[column] + step && spans[index].bottom < floor.height + headroom);
                }
                if (clear)
                {
                    entry = true;
                    break;
                }
            }
        }
        pocket.entries += entry ? 1 : 0;
    }
    for (const DropPocket& pocket : pockets)
    {
        if (pocket.entries > 0)
        {
            result.dropPockets.push_back(pocket);
        }
    }
    for (std::size_t root = 0; root < rootFlags.size(); ++root)
    {
        result.components += rootFlags[root] != 0 ? 1 : 0;
        result.elevatedComponents += (rootFlags[root] & (kComponentAny | kComponentLevel)) == kComponentAny ? 1 : 0;
        result.smallComponents += rootFlags[root] != 0 && rootSizes[root] < kRasterPerCell * kRasterPerCell ? 1 : 0;
    }

    for (std::size_t column = 0; liquids != nullptr && column < columnCount; ++column)
    {
        // A hazard's samples and the cut edges of water are not floors, so their cells need masks even without collision.
        if (std::isnan(base[column]) && !std::isnan(ground[column]))
        {
            touchedCells[cellOf(column)] = 1;
        }
    }
    timer.Mark(kStageCulling);
    if (encoding != nullptr)
    {
        SurfaceEncoding& out = *encoding;
        const std::array<std::uint8_t, kCellSamples>& sampleTriangle = SampleTriangles();
        const auto columnOf = [](int cell, int sample)
        {
            return static_cast<std::size_t>(cell / kCellsPerAxis * kRasterPerCell + sample / kRasterPerCell) * kRasterSide
                + static_cast<std::size_t>(cell % kCellsPerAxis * kRasterPerCell + sample % kRasterPerCell);
        };
        out.seeded.assign(static_cast<std::size_t>(componentCount), 0);
        out.borderGround.assign(static_cast<std::size_t>(componentCount), 0);
        for (std::size_t root = 0; root < rootFlags.size(); ++root)
        {
            const std::uint8_t flags = rootFlags[root];
            if (flags != 0)
            {
                out.seeded[componentNumber[root]] = (flags & kComponentOpen) != 0 ? 1 : 0;
                out.borderGround[componentNumber[root]] = (flags & (kComponentOpen | kComponentBorder | kComponentLevel))
                    == (kComponentBorder | kComponentLevel) && !culled(static_cast<std::int32_t>(root)) ? 1 : 0;
            }
        }

        // Ground masks: a cell needs one when a triangle it keeps is partly blocked. A triangle without a walkable sample
        // is carved. The search reaches a triangle only through its largest walkable piece; the others stay walkable.
        out.groundMaskOf.assign(kTrianglesPerType, -1);
        out.carvedSlots.assign(kTriangleSlotCount, false);
        for (int cell = 0; cell < kTrianglesPerType; ++cell)
        {
            if (!touchedCells[cell])
            {
                continue;
            }
            std::array<int, kTriangleTypeCount> walkable{};
            std::array<int, kTriangleTypeCount> total{};
            for (int sample = 0; sample < kCellSamples; ++sample)
            {
                const int type = sampleTriangle[sample];
                if (occupiedSlots[type * kTrianglesPerType + cell])
                {
                    ++total[type];
                    walkable[type] += groundWalk[columnOf(cell, sample)];
                }
            }
            bool partial = false;
            for (int type = 0; type < kTriangleTypeCount; ++type)
            {
                if (total[type] > 0 && walkable[type] == 0)
                {
                    out.carvedSlots[type * kTrianglesPerType + cell] = true;
                    ++result.carvedTriangles;
                }
                partial = partial || (walkable[type] > 0 && walkable[type] < total[type]);
            }
            if (!partial)
            {
                continue;
            }
            SampleMask mask{};
            SampleMask major{};
            for (int sample = 0; sample < kCellSamples; ++sample)
            {
                if (groundWalk[columnOf(cell, sample)] && occupiedSlots[sampleTriangle[sample] * kTrianglesPerType + cell])
                {
                    SetMaskBit(mask, sample);
                }
            }
            for (int type = 0; type < kTriangleTypeCount; ++type)
            {
                std::array<int, kCellSamples> piece{};
                piece.fill(-1);
                std::vector<int> sizes;
                for (int start = 0; start < kCellSamples; ++start)
                {
                    if (sampleTriangle[start] != type || !MaskBit(mask, start) || piece[start] >= 0)
                    {
                        continue;
                    }
                    const int number = static_cast<int>(sizes.size());
                    sizes.push_back(0);
                    std::vector<int> stack{start};
                    piece[start] = number;
                    while (!stack.empty())
                    {
                        const int sample = stack.back();
                        stack.pop_back();
                        ++sizes[number];
                        for (int side = 0; side < 4; ++side)
                        {
                            const int x = sample % kRasterPerCell + kSideX[side];
                            const int z = sample / kRasterPerCell + kSideZ[side];
                            const int next = z * kRasterPerCell + x;
                            if (x >= 0 && x < kRasterPerCell && z >= 0 && z < kRasterPerCell && sampleTriangle[next] == type
                                && MaskBit(mask, next) && piece[next] < 0)
                            {
                                piece[next] = number;
                                stack.push_back(next);
                            }
                        }
                    }
                }
                if (sizes.empty())
                {
                    continue;
                }
                const int largest = static_cast<int>(std::max_element(sizes.begin(), sizes.end()) - sizes.begin());
                if (sizes.size() > 1)
                {
                    ++result.splitTriangles;
                    result.minorSamples += static_cast<std::size_t>(walkable[type] - sizes[largest]);
                }
                for (int sample = 0; sample < kCellSamples; ++sample)
                {
                    if (piece[sample] == largest)
                    {
                        SetMaskBit(major, sample);
                    }
                }
            }
            std::uint8_t open = 0;
            for (int sample = 0; sample < kCellSamples; ++sample)
            {
                const int x = sample % kRasterPerCell;
                const int z = sample / kRasterPerCell;
                for (int side = 0; side < 2; ++side)
                {
                    const int next = sample + (side == 0 ? 1 : kRasterPerCell);
                    if ((side == 0 ? x + 1 : z + 1) >= kRasterPerCell || !MaskBit(major, sample) || !MaskBit(major, next))
                    {
                        continue;
                    }
                    const int a = sampleTriangle[sample];
                    const int b = sampleTriangle[next];
                    if ((a + 1) % kTriangleTypeCount == b)
                    {
                        open |= static_cast<std::uint8_t>(1u << (4 + a));
                    }
                    else if ((b + 1) % kTriangleTypeCount == a)
                    {
                        open |= static_cast<std::uint8_t>(1u << (4 + b));
                    }
                }
            }
            out.groundMaskOf[cell] = static_cast<std::int32_t>(out.groundMasks.size());
            out.groundMasks.push_back(mask);
            out.majorMasks.push_back(major);
            out.openSides.push_back(open);
            ++result.maskedCells;
        }

        // Terrain buried under stairs or a ramp can be a cliff that comes within step height of them, so that their floor counts
        // as ground there. A steep triangle walked only on such a floor takes the floor's slope instead of its own: that of the
        // plane fitted to the floor. It stays steep where the floor is more than step height from a walkable neighboring sample.
        const double steepestGradientSquared = std::pow(std::tan(kWalkableSlopeDegrees * (std::numbers::pi / 180.0)), 2.0);
        out.coveredSlots.assign(kTriangleSlotCount, false);
        std::vector<float> levelFloor(columnCount, std::numeric_limits<float>::quiet_NaN()); // Terrain-level floors read so far.
        const auto levelFloorOf = [&](std::size_t column)
        {
            if (std::isnan(levelFloor[column]))
            {
                floorsOf(column, here);
                for (const SurfaceFloor& floor : here)
                {
                    if (atTerrainLevel(column, floor.height))
                    {
                        levelFloor[column] = floor.height;
                    }
                }
            }
            return levelFloor[column];
        };
        for (int slot = 0; slot < kTriangleSlotCount; ++slot)
        {
            const int cell = slot % kTrianglesPerType;
            const int type = slot / kTrianglesPerType;
            double gradientX = 0.0;
            double gradientZ = 0.0;
            if (!touchedCells[cell] || !occupiedSlots[slot] || out.carvedSlots[slot]
                || !TriangleGradient(heightBytes, heightMinimum, heightScale, cell % kCellsPerAxis, cell / kCellsPerAxis, 1, type, gradientX, gradientZ)
                || gradientX * gradientX + gradientZ * gradientZ <= steepestGradientSquared)
            {
                continue;
            }
            int covered = 0;
            int bare = 0;
            bool even = true;
            double sumX = 0.0, sumZ = 0.0, sumY = 0.0, sumXX = 0.0, sumZZ = 0.0, sumXZ = 0.0, sumXY = 0.0, sumZY = 0.0;
            for (int sample = 0; sample < kCellSamples; ++sample)
            {
                const std::size_t column = columnOf(cell, sample);
                if (sampleTriangle[sample] != type || !groundWalk[column])
                {
                    continue;
                }
                const double height = levelFloorOf(column);
                if (isSwum(column) || height - base[column] <= kCoveringFloorTolerance)
                {
                    ++bare;
                    continue;
                }
                ++covered;
                const double x = sample % kRasterPerCell * kRasterStep;
                const double z = sample / kRasterPerCell * kRasterStep;
                const double y = height - heightMinimum;
                sumX += x;
                sumZ += z;
                sumY += y;
                sumXX += x * x;
                sumZZ += z * z;
                sumXZ += x * z;
                sumXY += x * y;
                sumZY += z * y;
                for (int side = 0; side < 4; ++side)
                {
                    const int sampleX = static_cast<int>(column % kRasterSide) + kSideX[side];
                    const int sampleZ = static_cast<int>(column / kRasterSide) + kSideZ[side];
                    if (sampleX < 0 || sampleX >= kRasterSide || sampleZ < 0 || sampleZ >= kRasterSide)
                    {
                        continue;
                    }
                    const std::size_t neighbor = static_cast<std::size_t>(sampleZ) * kRasterSide + sampleX;
                    even = even && (!groundWalk[neighbor] || std::abs(levelFloorOf(neighbor) - height) <= step);
                }
            }
            if (covered == 0 || bare > 0)
            {
                result.partlyCoveredTriangles += covered > 0 ? 1 : 0;
                continue;
            }
            const double varianceX = sumXX - sumX * sumX / covered;
            const double varianceZ = sumZZ - sumZ * sumZ / covered;
            const double covariance = sumXZ - sumX * sumZ / covered;
            const double slopeX = sumXY - sumX * sumY / covered;
            const double slopeZ = sumZY - sumZ * sumY / covered;
            const double determinant = varianceX * varianceZ - covariance * covariance;
            bool gentle = false;
            if (even && determinant > kRasterStep * kRasterStep * kRasterStep * kRasterStep * 0.1) // Samples in one line span no plane.
            {
                const double floorX = (slopeX * varianceZ - slopeZ * covariance) / determinant;
                const double floorZ = (slopeZ * varianceX - slopeX * covariance) / determinant;
                gentle = floorX * floorX + floorZ * floorZ <= steepestGradientSquared;
            }
            out.coveredSlots[slot] = gentle;
            ++(gentle ? result.coveredTriangles : result.coveredSteepTriangles);
        }

        // Movement classes: a triangle takes the class most of its walkable samples have, water on a tie. A steep triangle that
        // is partly dry stays ground, since leaving the water there means climbing it.
        if (liquids != nullptr)
        {
            const double steepGradientSquared = std::pow(std::tan(kWalkableSlopeDegrees * (std::numbers::pi / 180.0)), 2.0);
            out.moveClasses.assign(kTriangleSlotCount, 0);
            for (int cell = 0; cell < kTrianglesPerType; ++cell)
            {
                std::array<std::array<int, kMoveClassCount>, kTriangleTypeCount> counts{};
                for (int sample = 0; sample < kCellSamples; ++sample)
                {
                    const std::size_t column = columnOf(cell, sample);
                    if (groundWalk[column])
                    {
                        ++counts[sampleTriangle[sample]][!isSwum(column) ? 0 : liquidClass(column) == kLiquidDeep ? 2 : 1];
                    }
                }
                for (int type = 0; type < kTriangleTypeCount; ++type)
                {
                    const int slot = type * kTrianglesPerType + cell;
                    const int dry = counts[type][0];
                    const int wet = counts[type][1] + counts[type][2];
                    if (!occupiedSlots[slot] || wet == 0)
                    {
                        continue;
                    }
                    bool steep = false;
                    if (dry > 0)
                    {
                        double gradientX = 0.0;
                        double gradientZ = 0.0;
                        steep = TriangleGradient(heightBytes, heightMinimum, heightScale, cell % kCellsPerAxis, cell / kCellsPerAxis, 1, type,
                            gradientX, gradientZ) && gradientX * gradientX + gradientZ * gradientZ > steepGradientSquared;
                        ++result.mixedTriangles;
                        result.steepShoreTriangles += steep ? 1 : 0;
                    }
                    if (!steep && wet >= dry)
                    {
                        const bool deep = counts[type][2] > counts[type][1];
                        out.moveClasses[slot] = deep ? 2 : 1;
                        ++(deep ? result.deepTriangles : result.swimTriangles);
                    }
                }
            }
        }

        // Whether a terrain-level floor of a column is a ground node: it is, unless its cell is masked and the sample lies
        // outside its triangle's largest piece.
        const auto groundNode = [&](int cell, int sample)
        {
            const std::int32_t masked = out.groundMaskOf[cell];
            return masked < 0 || MaskBit(out.majorMasks[masked], sample);
        };

        // Open outer sides of masked cells toward cells of the same tile: some sample pair across the side, short of the
        // corners, lies in the two facing triangles' largest pieces. Sides on the tile border are opened when tiles join.
        for (int cell = 0; cell < kTrianglesPerType; ++cell)
        {
            const std::int32_t masked = out.groundMaskOf[cell];
            if (masked < 0)
            {
                continue;
            }
            for (int side = 0; side < 4; ++side)
            {
                const int x = cell % kCellsPerAxis + kSideX[side];
                const int z = cell / kCellsPerAxis + kSideZ[side];
                if (x < 0 || x >= kCellsPerAxis || z < 0 || z >= kCellsPerAxis)
                {
                    continue;
                }
                const int neighbor = z * kCellsPerAxis + x;
                for (int k = 1; k + 1 < kRasterPerCell; ++k)
                {
                    const int inner = EdgeSample(side, k);
                    const int outer = EdgeSample((side + 2) % 4, k);
                    if (MaskBit(out.majorMasks[masked], inner) && groundWalk[columnOf(neighbor, outer)] && groundNode(neighbor, outer))
                    {
                        out.openSides[masked] |= static_cast<std::uint8_t>(1u << side);
                        break;
                    }
                }
            }
        }

        // Layer pieces: the floors of a cell away from terrain level, joined where neighboring samples of the cell connect.
        std::vector<std::int32_t> pieceOfSpan(spans.size(), -1);
        std::array<std::vector<SurfaceFloor>, kCellSamples> cellFloors;
        std::vector<std::pair<int, int>> entries; // Sample and floor index of each floor away from terrain level.
        std::vector<int> entryParent;
        std::array<std::vector<int>, kCellSamples> entryOf;
        for (int cell = 0; cell < kTrianglesPerType; ++cell)
        {
            if (!layeredCells[cell])
            {
                continue;
            }
            entries.clear();
            for (int sample = 0; sample < kCellSamples; ++sample)
            {
                const std::size_t column = columnOf(cell, sample);
                floorsOf(column, cellFloors[sample]);
                entryOf[sample].assign(cellFloors[sample].size(), -1);
                for (std::size_t index = 0; index < cellFloors[sample].size(); ++index)
                {
                    if (!atTerrainLevel(column, cellFloors[sample][index].height))
                    {
                        entryOf[sample][index] = static_cast<int>(entries.size());
                        entries.emplace_back(sample, static_cast<int>(index));
                    }
                }
            }
            if (entries.empty())
            {
                continue;
            }
            entryParent.resize(entries.size());
            for (std::size_t index = 0; index < entries.size(); ++index)
            {
                entryParent[index] = static_cast<int>(index);
            }
            const auto entryRoot = [&](int index)
            {
                while (entryParent[index] != index)
                {
                    entryParent[index] = entryParent[entryParent[index]];
                    index = entryParent[index];
                }
                return index;
            };
            for (std::size_t index = 0; index < entries.size(); ++index)
            {
                const int sample = entries[index].first;
                const float height = cellFloors[sample][entries[index].second].height;
                for (int side = 0; side < 2; ++side)
                {
                    const int x = sample % kRasterPerCell + kSideX[side];
                    const int z = sample / kRasterPerCell + kSideZ[side];
                    if (x >= kRasterPerCell || z >= kRasterPerCell)
                    {
                        continue;
                    }
                    const int next = z * kRasterPerCell + x;
                    const int match = matchFloor(cellFloors[next], height);
                    if (match >= 0 && entryOf[next][match] >= 0)
                    {
                        entryParent[entryRoot(static_cast<int>(index))] = entryRoot(entryOf[next][match]);
                    }
                }
            }
            std::unordered_map<int, std::size_t> pieceOfRoot;
            for (std::size_t index = 0; index < entries.size(); ++index)
            {
                const int sample = entries[index].first;
                const SurfaceFloor& floor = cellFloors[sample][entries[index].second];
                const auto inserted = pieceOfRoot.emplace(entryRoot(static_cast<int>(index)), out.pieces.size());
                if (inserted.second)
                {
                    LayerPiece piece;
                    piece.cell = cell;
                    piece.low = floor.height;
                    piece.high = floor.height;
                    piece.component = componentNumber[findRoot(floor.id)];
                    out.pieces.push_back(piece);
                }
                LayerPiece& piece = out.pieces[inserted.first->second];
                SetMaskBit(piece.mask, sample);
                piece.low = std::min(piece.low, floor.height);
                piece.high = std::max(piece.high, floor.height);
                ++piece.samples;
                pieceOfSpan[floor.id - static_cast<std::int32_t>(columnCount)] = static_cast<std::int32_t>(inserted.first->second);
            }
        }
        result.pieces = out.pieces.size();

        // The node of a floor: its ground triangle at terrain level, else its layer piece; kNoSurfaceNode for ground outside
        // its triangle's largest piece.
        const auto nodeOf = [&](std::size_t column, const SurfaceFloor& floor)
        {
            const int sampleX = static_cast<int>(column % kRasterSide);
            const int sampleZ = static_cast<int>(column / kRasterSide);
            const int cell = sampleZ / kRasterPerCell * kCellsPerAxis + sampleX / kRasterPerCell;
            const int sample = sampleZ % kRasterPerCell * kRasterPerCell + sampleX % kRasterPerCell;
            if (atTerrainLevel(column, floor.height))
            {
                return groundNode(cell, sample) ? static_cast<std::uint32_t>(sampleTriangle[sample]) : kNoSurfaceNode;
            }
            return static_cast<std::uint32_t>(kLayerNodeBase + pieceOfSpan[floor.id - static_cast<std::int32_t>(columnCount)]);
        };

        // Links: neighboring samples whose floors connect, unless both are at terrain level, between different nodes.
        for (int sampleZ = 0; sampleZ < kRasterSide; ++sampleZ)
        {
            for (int sampleX = 0; sampleX < kRasterSide; ++sampleX)
            {
                const std::size_t column = static_cast<std::size_t>(sampleZ) * kRasterSide + sampleX;
                const int cell = sampleZ / kRasterPerCell * kCellsPerAxis + sampleX / kRasterPerCell;
                for (int side = 0; side < 2; ++side)
                {
                    if ((side == 0 && sampleX + 1 >= kRasterSide) || (side == 1 && sampleZ + 1 >= kRasterSide))
                    {
                        continue;
                    }
                    const std::size_t neighbor = side == 0 ? column + 1 : column + kRasterSide;
                    if (!layered[column] && !layered[neighbor]) // Links between two terrain-level floors are implicit.
                    {
                        continue;
                    }
                    const int neighborX = sampleX + kSideX[side];
                    const int neighborZ = sampleZ + kSideZ[side];
                    const int neighborCell = neighborZ / kRasterPerCell * kCellsPerAxis + neighborX / kRasterPerCell;
                    floorsOf(column, here);
                    floorsOf(neighbor, there);
                    for (const SurfaceFloor& floor : here)
                    {
                        const int match = matchFloor(there, floor.height);
                        if (match < 0 || (atTerrainLevel(column, floor.height) && atTerrainLevel(neighbor, there[match].height)))
                        {
                            continue;
                        }
                        const std::uint32_t source = nodeOf(column, floor);
                        const std::uint32_t target = nodeOf(neighbor, there[match]);
                        if (source == kNoSurfaceNode || target == kNoSurfaceNode || (cell == neighborCell && source == target))
                        {
                            continue;
                        }
                        const auto direction = static_cast<std::uint8_t>(cell == neighborCell ? 0 : side + 1);
                        const auto reverse = static_cast<std::uint8_t>(cell == neighborCell ? 0 : side + 3);
                        const auto sample = static_cast<std::uint8_t>(sampleZ % kRasterPerCell * kRasterPerCell + sampleX % kRasterPerCell);
                        const auto neighborSample = static_cast<std::uint8_t>(neighborZ % kRasterPerCell * kRasterPerCell + neighborX % kRasterPerCell);
                        if (!IsLinkCrossingReachable(source, sample, kSideX[side] * 0.5, kSideZ[side] * 0.5)
                            || !IsLinkCrossingReachable(target, neighborSample, -kSideX[side] * 0.5, -kSideZ[side] * 0.5))
                        {
                            ++result.unreachableLinks;
                            continue;
                        }
                        out.links.push_back({cell, source, direction, false, target, sample});
                        out.links.push_back({neighborCell, target, reverse, false, source, neighborSample});
                    }
                }
            }
        }
        const auto linkKey = [](const LayerLink& link)
        {
            return std::make_tuple(link.cell, link.source, link.direction, link.target);
        };
        std::stable_sort(out.links.begin(), out.links.end(), [&](const LayerLink& a, const LayerLink& b) { return linkKey(a) < linkKey(b); });
        out.links.erase(std::unique(out.links.begin(), out.links.end(),
            [&](const LayerLink& a, const LayerLink& b) { return linkKey(a) == linkKey(b); }), out.links.end());
        out.links.shrink_to_fit();

        // Seams: the floors of each border column, for joining tiles.
        for (int side = 0; side < 4; ++side)
        {
            SurfaceSeam& seam = out.seams[side];
            seam.first.assign(kRasterSide + 1, 0);
            for (int k = 0; k < kRasterSide; ++k)
            {
                const int sampleX = side == 0 ? kRasterSide - 1 : side == 2 ? 0 : k;
                const int sampleZ = side == 1 ? kRasterSide - 1 : side == 3 ? 0 : k;
                const std::size_t column = static_cast<std::size_t>(sampleZ) * kRasterSide + sampleX;
                seam.first[k] = static_cast<std::uint32_t>(seam.floors.size());
                floorsOf(column, here);
                for (const SurfaceFloor& floor : here)
                {
                    seam.floors.push_back({floor.height, componentNumber[findRoot(floor.id)], nodeOf(column, floor),
                        atTerrainLevel(column, floor.height), isSwum(column) && atTerrainLevel(column, floor.height)});
                }
            }
            seam.first[kRasterSide] = static_cast<std::uint32_t>(seam.floors.size());
        }
    }

    timer.Mark(kStageEncoding);
    const std::string suffix = std::to_string(tileY) + "_" + std::to_string(tileX);
    if (result.blockedSamples > 0 && !obstacles.surfaceDirectory.empty())
    {
        WriteRasterBitmap(obstacles.surfaceDirectory / ("blocked_" + suffix + ".bin"), originX, originZ, bits);
    }
    if (!obstacles.debugMeshes || obstacles.surfaceDirectory.empty())
    {
        return result;
    }

    // Floor dump for probing: a text header line, then per column, row-major by Z then X, a float32 ground height (NaN over a
    // terrain hole), a uint8 floor count, with liquids a uint8 LiquidClass, and per floor, bottom up, a float32 height and a uint32 component number.
    std::unordered_map<std::int32_t, std::uint32_t> componentNumbers;
    std::ofstream dump(obstacles.surfaceDirectory / ("surfaces_" + suffix + ".bin"), std::ios::binary);
    dump << "LNMSURFACES " << (liquids == nullptr ? 1 : 2) << ' '  << FormatNumber(originX) << ' ' << FormatNumber(originZ) << ' ' << FormatNumber(kRasterStep) << ' '
        << kRasterSide << '\n';
    for (std::size_t column = 0; column < columnCount; ++column)
    {
        floorsOf(column, here);
        const auto count = static_cast<std::uint8_t>(std::min<std::size_t>(here.size(), 255));
        dump.write(reinterpret_cast<const char*>(&ground[column]), sizeof(float));
        dump.write(reinterpret_cast<const char*>(&count), 1);
        if (liquids != nullptr)
        {
            const std::uint8_t kind = liquidClass(column);
            dump.write(reinterpret_cast<const char*>(&kind), 1);
        }
        for (std::size_t rank = 0; rank < count; ++rank)
        {
            const std::uint32_t number = componentNumbers.emplace(findRoot(here[rank].id), static_cast<std::uint32_t>(componentNumbers.size()))
                .first->second;
            dump.write(reinterpret_cast<const char*>(&here[rank].height), sizeof(float));
            dump.write(reinterpret_cast<const char*>(&number), sizeof(number));
        }
    }
    if (!dump)
    {
        Fail("error writing surface dump for tile " + suffix);
    }

    // OBJ of the walkable floors in cells holding collision, in the terrain OBJ's frame: one vertex per floor, and triangles
    // between connected floors of four neighboring columns, as object layer<rank> for the lowest floor's rank in its column.
    const auto inTouchedCell = [&](int sampleX, int sampleZ)
    {
        return touchedCells[static_cast<std::size_t>(sampleZ / kRasterPerCell) * kCellsPerAxis + sampleX / kRasterPerCell] != 0;
    };
    std::ofstream mesh(obstacles.surfaceDirectory / ("surfaces_" + suffix + ".obj"));
    std::unordered_map<std::int32_t, std::size_t> vertexOf;
    for (int sampleZ = 0; sampleZ < kRasterSide; ++sampleZ)
    {
        for (int sampleX = 0; sampleX < kRasterSide; ++sampleX)
        {
            if (!inTouchedCell(sampleX, sampleZ))
            {
                continue;
            }
            floorsOf(static_cast<std::size_t>(sampleZ) * kRasterSide + sampleX, here);
            for (const SurfaceFloor& floor : here)
            {
                const std::size_t number = vertexOf.size() + 1;
                vertexOf[floor.id] = number;
                mesh << "v " << originX + (sampleX + 0.5) * kRasterStep << ' ' << floor.height << ' ' << originZ + (sampleZ + 0.5) * kRasterStep
                    << '\n';
            }
        }
    }
    std::vector<std::vector<std::array<std::size_t, 3>>> layers;
    std::array<std::vector<SurfaceFloor>, 3> corners;
    for (int sampleZ = 0; sampleZ + 1 < kRasterSide; ++sampleZ)
    {
        for (int sampleX = 0; sampleX + 1 < kRasterSide; ++sampleX)
        {
            if (!inTouchedCell(sampleX, sampleZ) || !inTouchedCell(sampleX + 1, sampleZ) || !inTouchedCell(sampleX, sampleZ + 1)
                || !inTouchedCell(sampleX + 1, sampleZ + 1))
            {
                continue;
            }
            const std::size_t column = static_cast<std::size_t>(sampleZ) * kRasterSide + sampleX;
            floorsOf(column, here);
            floorsOf(column + 1, corners[0]);
            floorsOf(column + kRasterSide, corners[1]);
            floorsOf(column + kRasterSide + 1, corners[2]);
            for (std::size_t rank = 0; rank < here.size(); ++rank)
            {
                const int right = matchFloor(corners[0], here[rank].height);
                const int down = matchFloor(corners[1], here[rank].height);
                int diagonal = right >= 0 ? matchFloor(corners[2], corners[0][right].height) : -1;
                if (diagonal < 0 && down >= 0)
                {
                    diagonal = matchFloor(corners[2], corners[1][down].height);
                }
                if (layers.size() <= rank)
                {
                    layers.resize(rank + 1);
                }
                const std::size_t a = vertexOf[here[rank].id];
                if (right >= 0 && diagonal >= 0)
                {
                    layers[rank].push_back({a, vertexOf[corners[0][right].id], vertexOf[corners[2][diagonal].id]});
                }
                if (down >= 0 && diagonal >= 0)
                {
                    layers[rank].push_back({a, vertexOf[corners[2][diagonal].id], vertexOf[corners[1][down].id]});
                }
                if (diagonal < 0 && right >= 0 && down >= 0)
                {
                    layers[rank].push_back({a, vertexOf[corners[0][right].id], vertexOf[corners[1][down].id]});
                }
            }
        }
    }
    for (std::size_t rank = 0; rank < layers.size(); ++rank)
    {
        mesh << "o layer" << rank << '\n';
        for (const std::array<std::size_t, 3>& face : layers[rank])
        {
            mesh << "f " << face[0] << ' ' << face[1] << ' ' << face[2] << '\n';
        }
    }
    if (!mesh)
    {
        Fail("error writing surface mesh for tile " + suffix);
    }
    return result;
}

/// Terrain data of one compiled tile, before it is written as Lua.
//----------------------------------------------------------------------------------------------------------------------
// Terrain liquids (prototype, --swim-depth).
//
// Each tile's liquid_<Y>_<X>.json holds the client's liquid layers: per terrain chunk, instances with a LiquidType ID, the
// 8x8 cells they cover and a surface height. A liquid cell is exactly a fine cell. Every raster sample under a surface is
// classed by its liquid type and depth. Under the surfaces rule the compiled data holds the water; otherwise it is only reported.
//----------------------------------------------------------------------------------------------------------------------

/// A parsed JSON value. Object members keep their order in names and items.
struct JsonValue
{
    enum class Kind { Null, Boolean, Number, String, Array, Object };

    Kind kind = Kind::Null;
    double number = 0.0; // Also 1 for true.
    std::string text;
    std::vector<std::string> names;
    std::vector<JsonValue> items;

    const JsonValue* Find(const std::string& name) const
    {
        for (std::size_t index = 0; index < names.size(); ++index)
        {
            if (names[index] == name)
            {
                return &items[index];
            }
        }
        return nullptr;
    }

    const JsonValue& Member(const std::string& name, Kind expected) const
    {
        const JsonValue* value = Find(name);
        if (value == nullptr || value->kind != expected)
        {
            Fail("JSON member " + name + " is missing or has an unexpected type");
        }
        return *value;
    }
};

/// Parser for the exporter's JSON files; string escapes other than the single-character ones are rejected.
class JsonParser
{
public:
    explicit JsonParser(const std::string& text) : text_(text)
    {
    }

    JsonValue Parse()
    {
        JsonValue value = ParseValue(0);
        SkipSpace();
        if (position_ != text_.size())
        {
            FailHere("text after the JSON value");
        }
        return value;
    }

private:
    [[noreturn]] void FailHere(const std::string& message) const
    {
        Fail(message + " at byte " + std::to_string(position_));
    }

    void SkipSpace()
    {
        while (position_ < text_.size() && (text_[position_] == ' ' || text_[position_] == '\t' || text_[position_] == '\n' || text_[position_] == '\r'))
        {
            ++position_;
        }
    }

    bool Take(char character)
    {
        SkipSpace();
        if (position_ < text_.size() && text_[position_] == character)
        {
            ++position_;
            return true;
        }
        return false;
    }

    void Expect(char character)
    {
        if (!Take(character))
        {
            FailHere(std::string("expected '") + character + "'");
        }
    }

    bool TakeWord(const char* word)
    {
        const std::string expected(word);
        if (text_.compare(position_, expected.size(), expected) != 0)
        {
            return false;
        }
        position_ += expected.size();
        return true;
    }

    std::string ParseString()
    {
        Expect('"');
        std::string result;
        while (position_ < text_.size() && text_[position_] != '"')
        {
            char character = text_[position_++];
            if (character == '\\')
            {
                static const std::string escapes = "\"\\/bfnrt";
                static const std::string escaped = "\"\\/\b\f\n\r\t";
                const std::size_t found = position_ < text_.size() ? escapes.find(text_[position_]) : std::string::npos;
                if (found == std::string::npos)
                {
                    FailHere("unsupported JSON escape");
                }
                character = escaped[found];
                ++position_;
            }
            result += character;
        }
        if (position_ >= text_.size())
        {
            FailHere("unterminated JSON string");
        }
        ++position_;
        return result;
    }

    JsonValue ParseValue(int depth)
    {
        if (depth > 32)
        {
            FailHere("JSON nested too deeply");
        }
        SkipSpace();
        if (position_ >= text_.size())
        {
            FailHere("unexpected end of JSON");
        }
        JsonValue value;
        const char first = text_[position_];
        if (first == '{')
        {
            value.kind = JsonValue::Kind::Object;
            ++position_;
            if (!Take('}'))
            {
                do
                {
                    SkipSpace();
                    value.names.push_back(ParseString());
                    Expect(':');
                    value.items.push_back(ParseValue(depth + 1));
                }
                while (Take(','));
                Expect('}');
            }
        }
        else if (first == '[')
        {
            value.kind = JsonValue::Kind::Array;
            ++position_;
            if (!Take(']'))
            {
                do
                {
                    value.items.push_back(ParseValue(depth + 1));
                }
                while (Take(','));
                Expect(']');
            }
        }
        else if (first == '"')
        {
            value.kind = JsonValue::Kind::String;
            value.text = ParseString();
        }
        else if (TakeWord("true"))
        {
            value.kind = JsonValue::Kind::Boolean;
            value.number = 1.0;
        }
        else if (TakeWord("false"))
        {
            value.kind = JsonValue::Kind::Boolean;
        }
        else if (!TakeWord("null"))
        {
            value.kind = JsonValue::Kind::Number;
            const char* begin = text_.c_str() + position_;
            char* end = nullptr;
            value.number = std::strtod(begin, &end);
            if (end == begin || !IsFinite(value.number))
            {
                FailHere("invalid JSON value");
            }
            position_ += static_cast<std::size_t>(end - begin);
        }
        return value;
    }

    const std::string& text_;
    std::size_t position_ = 0;
};

/// One LiquidType row.
struct LiquidType
{
    std::string name;
    bool hazard = false; // Hurts, so it blocks; every other type is water.
};

/// Liquid types of the version and the depth from which a player swims.
struct LiquidRules
{
    std::unordered_map<long long, LiquidType> types;
    double swimDepth = 0.0;
};

/// Liquid use of one tile.
struct TileLiquids
{
    std::map<long long, std::size_t> typeCells; // Covered liquid cells by LiquidType ID.
    std::array<std::size_t, kLiquidClassCount> samples{}; // Raster samples under a surface, by class.
    std::size_t noGroundSamples = 0; // Samples covered by liquid where the terrain is absent.
};

// Read the liquid types. A type is a hazard when its name contains Magma or Lava or it applies a spell; no other column
// separates lava from the harmless fel and tar liquids (see docs/world-features.md#inputs-found).
LiquidRules LoadLiquidRules(const fs::path& versionRoot, double swimDepth)
{
    const CsvTable table = ReadCsv(versionRoot / "LiquidType-enUS.csv");
    const std::size_t id = table.Column("ID");
    const std::size_t name = table.Column("Name");
    const std::size_t spell = table.Column("SpellID");
    LiquidRules rules;
    rules.swimDepth = swimDepth;
    for (const std::vector<std::string>& row : table.rows)
    {
        LiquidType type;
        type.name = row[name];
        type.hazard = type.name.find("Magma") != std::string::npos || type.name.find("Lava") != std::string::npos
            || ParseCsvNumber(table, row, spell) != 0.0;
        rules.types[static_cast<long long>(ParseCsvNumber(table, row, id))] = type;
    }
    return rules;
}

/// Liquid over one fine cell.
struct LiquidCell
{
    bool present = false;
    bool hazard = false;
    bool deep = false;
    std::array<double, 4> heights{}; // Surface at the cell's corners, indexed cornerZ * 2 + cornerX.
};

// Read a tile's liquid file into one liquid per fine cell, the highest where instances overlap. A tile without a file has
// no liquid. Chunks and their cells run from the tile's high Z and X corner, rows along Z.
std::vector<LiquidCell> ReadLiquidCells(const fs::path& path, int tileY, int tileX, const LiquidRules& rules, TileLiquids& result)
{
    std::vector<LiquidCell> cells;
    if (!fs::exists(path))
    {
        return cells;
    }
    std::ifstream input(path, std::ios::binary);
    if (!input)
    {
        Fail("unable to open " + path.string());
    }
    const std::string text((std::istreambuf_iterator<char>(input)), std::istreambuf_iterator<char>());
    using Kind = JsonValue::Kind;
    const JsonValue root = JsonParser(text).Parse();
    const std::vector<JsonValue>& chunks = root.Member("liquidChunks", Kind::Array).items;
    if (chunks.size() != static_cast<std::size_t>(kLiquidChunksPerAxis * kLiquidChunksPerAxis))
    {
        Fail("liquid file does not hold 256 chunks");
    }
    cells.resize(static_cast<std::size_t>(kCellsPerAxis) * kCellsPerAxis);
    for (int chunk = 0; chunk < static_cast<int>(chunks.size()); ++chunk)
    {
        const std::vector<JsonValue>& instances = chunks[chunk].Member("instances", Kind::Array).items;
        if (instances.empty())
        {
            continue;
        }
        // The exporter writes the 64-bit mask as a string, and the number 0 when the chunk has no attribute block. Without
        // one the whole chunk is deep: such chunks always continue the deep side of a partial mask.
        const JsonValue* deepValue = chunks[chunk].Member("attributes", Kind::Object).Find("deep");
        std::uint64_t deep = ~std::uint64_t{0};
        if (deepValue != nullptr && deepValue->kind == Kind::String)
        {
            std::size_t consumed = 0;
            deep = std::stoull(deepValue->text, &consumed);
            if (consumed != deepValue->text.size())
            {
                Fail("invalid deep mask " + deepValue->text);
            }
        }
        const int chunkRow = chunk / kLiquidChunksPerAxis;
        const int chunkColumn = chunk % kLiquidChunksPerAxis;
        for (const JsonValue& instance : instances)
        {
            const auto number = [&](const char* name)
            {
                return instance.Member(name, Kind::Number).number;
            };
            const std::vector<JsonValue>& corner = instance.Member("terrainChunkPosition", Kind::Array).items;
            const double chunkSize = kTileSize / kLiquidChunksPerAxis;
            if (corner.size() != 3 || std::abs(corner[0].number - ((32 - tileX) * kTileSize - chunkRow * chunkSize)) > kLiquidPositionTolerance
                || std::abs(corner[1].number - ((32 - tileY) * kTileSize - chunkColumn * chunkSize)) > kLiquidPositionTolerance)
            {
                Fail("liquid chunk " + std::to_string(chunk) + " is not at its place in the tile");
            }
            if (number("xOffset") != 0.0 || number("yOffset") != 0.0 || number("width") != kLiquidCellsPerChunk || number("height") != kLiquidCellsPerChunk)
            {
                Fail("liquid instance does not span its whole chunk");
            }
            const long long typeID = static_cast<long long>(number("liquidType"));
            const auto type = rules.types.find(typeID);
            if (type == rules.types.end())
            {
                Fail("liquid type " + std::to_string(typeID) + " missing from LiquidType-enUS.csv");
            }
            const std::vector<JsonValue>& bitmap = instance.Member("bitmap", Kind::Array).items; // Empty when every cell is covered.
            if (!bitmap.empty() && bitmap.size() < static_cast<std::size_t>(kLiquidCellsPerChunk))
            {
                Fail("liquid bitmap is too short");
            }
            // A flat instance has no heights or only zeros; its surface is the height level.
            const JsonValue* heights = instance.Member("vertexData", Kind::Object).Find("height");
            const bool flat = heights == nullptr || std::all_of(heights->items.begin(), heights->items.end(), [](const JsonValue& height)
            {
                return height.number == 0.0;
            });
            if (!flat && heights->items.size() != static_cast<std::size_t>(kLiquidVerticesPerChunk * kLiquidVerticesPerChunk))
            {
                Fail("liquid instance does not hold 81 heights");
            }
            const double level = number("minHeightLevel");
            for (int row = 0; row < kLiquidCellsPerChunk; ++row)
            {
                for (int column = 0; column < kLiquidCellsPerChunk; ++column)
                {
                    if (!bitmap.empty() && (static_cast<unsigned int>(bitmap[row].number) >> column & 1u) == 0)
                    {
                        continue;
                    }
                    ++result.typeCells[typeID];
                    LiquidCell liquid;
                    liquid.present = true;
                    liquid.hazard = type->second.hazard;
                    liquid.deep = (deep >> (row * kLiquidCellsPerChunk + column) & 1u) != 0;
                    for (int side = 0; side < 4; ++side)
                    {
                        const int vertex = (row + 1 - side / 2) * kLiquidVerticesPerChunk + column + 1 - side % 2;
                        liquid.heights[side] = flat ? level : heights->items[vertex].number;
                    }
                    const int cellX = kCellsPerAxis - 1 - (chunkColumn * kLiquidCellsPerChunk + column);
                    const int cellZ = kCellsPerAxis - 1 - (chunkRow * kLiquidCellsPerChunk + row);
                    LiquidCell& cell = cells[static_cast<std::size_t>(cellZ) * kCellsPerAxis + cellX];
                    const auto total = [](const LiquidCell& value)
                    {
                        return value.heights[0] + value.heights[1] + value.heights[2] + value.heights[3];
                    };
                    if (!cell.present || total(liquid) > total(cell))
                    {
                        cell = liquid;
                    }
                }
            }
        }
    }
    return cells;
}

// Class every raster sample of a tile that lies under a liquid surface, also into columns when given.
TileLiquids ClassifyLiquids(const fs::path& terrainPath, int tileY, int tileX, const LiquidRules& rules, const std::vector<bool>& occupiedSlots,
    const std::vector<std::uint8_t>& heightBytes, double heightMinimum, double heightScale, LiquidColumns* columns)
{
    TileLiquids result;
    const fs::path path = terrainPath.parent_path() / ("liquid_" + std::to_string(tileY) + "_" + std::to_string(tileX) + ".json");
    std::vector<LiquidCell> cells;
    try
    {
        cells = ReadLiquidCells(path, tileY, tileX, rules, result);
    }
    catch (const std::exception& exception)
    {
        Fail(path.string() + ": " + exception.what());
    }
    if (columns != nullptr)
    {
        columns->classes.assign(static_cast<std::size_t>(kRasterSide) * kRasterSide, kLiquidNone);
        columns->surfaces.assign(columns->classes.size(), 0.0f);
        columns->swimDepth = rules.swimDepth;
    }
    std::array<double, kCellSamples> terrain{};
    for (std::size_t index = 0; index < cells.size(); ++index)
    {
        const LiquidCell& cell = cells[index];
        if (!cell.present)
        {
            continue;
        }
        const int cellX = static_cast<int>(index) % kCellsPerAxis;
        const int cellZ = static_cast<int>(index) / kCellsPerAxis;
        CellTerrainHeights(occupiedSlots, heightBytes, heightMinimum, heightScale, cellX, cellZ, terrain);
        for (int sample = 0; sample < kCellSamples; ++sample)
        {
            const double x = (sample % kRasterPerCell + 0.5) / kRasterPerCell;
            const double z = (sample / kRasterPerCell + 0.5) / kRasterPerCell;
            const double ground = terrain[sample];
            if (std::isnan(ground))
            {
                ++result.noGroundSamples;
                continue;
            }
            const double surface = (cell.heights[0] * (1.0 - x) + cell.heights[1] * x) * (1.0 - z)
                + (cell.heights[2] * (1.0 - x) + cell.heights[3] * x) * z;
            const double depth = surface - ground;
            if (depth > 0.0)
            {
                const LiquidClass kind = cell.hazard ? kLiquidHazard : depth < rules.swimDepth ? kLiquidShallow : cell.deep ? kLiquidDeep : kLiquidSwim;
                ++result.samples[kind];
                if (columns != nullptr)
                {
                    const std::size_t column = static_cast<std::size_t>(cellZ * kRasterPerCell + sample / kRasterPerCell) * kRasterSide
                        + cellX * kRasterPerCell + sample % kRasterPerCell;
                    columns->classes[column] = static_cast<std::uint8_t>(kind);
                    columns->surfaces[column] = static_cast<float>(surface);
                }
            }
        }
    }
    return result;
}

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
    TileLiquids liquids; // Liquid prototype statistics.
    TileSurfaces surfaces; // Walkable-surfaces prototype statistics.
    std::vector<std::uint8_t> levels; // Adaptive level of every cell, row-major.
    std::vector<std::uint16_t> fineCodes; // Code of every canonical triangle slot of a fine cell; unused under merged leaves.
    std::vector<std::uint8_t> moveClasses; // With liquids compiled in, the movement class of every triangle slot; else empty.
    std::vector<std::uint8_t> cellMap;
    std::vector<std::uint8_t> fineTriangles;
    std::vector<std::uint8_t> clusterGraph;

    // Under the surfaces rule: the encoding, the terrain inputs kept until tiles are joined, and the packed fields.
    SurfaceEncoding surfaceData;
    std::vector<bool> occupiedSlots;
    std::vector<std::uint8_t> heightBytes;
    double heightMinimum = 0.0;
    double heightScale = 0.0;
    std::vector<std::uint8_t> groupExtras;
    std::vector<std::uint8_t> groundMasks;
    std::vector<std::uint8_t> layerCells;
    std::vector<std::uint8_t> layerPieces;
    std::vector<std::uint8_t> layerMasks;
    std::vector<std::uint8_t> layerLinks;
    std::vector<std::uint8_t> steepExceptions;

    int MoveClass(int triangle) const
    {
        return moveClasses.empty() ? 0 : moveClasses[triangle];
    }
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

// Code every fine triangle and pack the cell map and the fine triangle records. Groups holding an extended cell come
// first, in cell-map order, and always have a record; the other records follow in cell-map order.
void BuildFineData(CompiledTile& tile, const std::vector<bool>& occupiedSlots, const std::vector<bool>& carvedSlots,
    const std::vector<std::uint8_t>& heightBytes, double heightMinimum, double heightScale,
    const std::vector<bool>& extendedCells = {}, std::vector<int>* extendedGroups = nullptr, const std::vector<bool>& coveredSlots = {})
{
    // Same expression and evaluation order as the runtime's former tan(rad(50)) ^ 2.
    const double maxGradientSquared = std::pow(std::tan(kWalkableSlopeDegrees * (std::numbers::pi / 180.0)), 2.0);
    tile.fineCodes.assign(kTriangleSlotCount, kTriangleAbsent);
    tile.cellMap.assign(kGroupCount * 2, 0);
    tile.fineTriangles.clear();
    const auto extendedGroup = [&](int group)
    {
        if (extendedCells.empty())
        {
            return false;
        }
        const int cell = group / kGroupsPerAxis * 2 * kCellsPerAxis + group % kGroupsPerAxis * 2;
        return extendedCells[cell] || extendedCells[cell + 1] || extendedCells[cell + kCellsPerAxis]
            || extendedCells[cell + kCellsPerAxis + 1];
    };
    std::vector<int> order;
    for (int pass = 0; pass < 2; ++pass)
    {
        for (int group = 0; group < kGroupCount; ++group)
        {
            if (extendedGroup(group) == (pass == 0))
            {
                order.push_back(group);
            }
        }
    }
    for (const int group : order)
    {
        const int groupX = group % kGroupsPerAxis;
        const int groupZ = group / kGroupsPerAxis;
        const bool extended = extendedGroup(group);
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
            unsigned int value = static_cast<unsigned int>(level)
                + kCellMapClassStep * static_cast<unsigned int>(tile.MoveClass(cellZ * kCellsPerAxis + cellX));
            if (extended && level != 0)
            {
                Fail("a merged leaf covers a cell with surface data");
            }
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
                        else if (tile.MoveClass(triangle) > 0)
                        {
                            code = static_cast<std::uint16_t>(kTriangleWalkable + tile.MoveClass(triangle));
                            ++tile.walkableCount;
                        }
                        else if (gradientX * gradientX + gradientZ * gradientZ > maxGradientSquared && (coveredSlots.empty() || !coveredSlots[triangle]))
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
                if (extended && extendedGroups != nullptr)
                {
                    extendedGroups->push_back(group);
                }
                if (anyPresent || extended)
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

    std::string output;
    output.append("-- Generated by navmesh_compile. Do not edit by hand.\n"
        "local LibNavMesh = LibStub(\"LibNavMesh\")\n"
        "local success, errorCode, errorMessage = LibNavMesh.RegisterTile({\n"
        "    schemaVersion = ").append(std::to_string(kSchemaVersion)).append(",\n"
        "    sourceProduct = ").append(LuaQuote(options.sourceProduct)).append(",\n"
        "    sourceBuild = ").append(LuaQuote(options.sourceBuild)).append(",\n"
        "    mapID = ").append(std::to_string(options.mapID)).append(",\n"
        "    tileY = ").append(std::to_string(tile.tileY)).append(",\n"
        "    tileX = ").append(std::to_string(tile.tileX)).append(",\n"
        "    originX = ").append(FormatNumber(tile.originX)).append(",\n"
        "    originZ = ").append(FormatNumber(tile.originZ)).append(",\n");
    WriteByteString(output, "cellMap", tile.cellMap);
    WriteByteString(output, "fineTriangles", tile.fineTriangles);
    if (!tile.clusterGraph.empty())
    {
        WriteByteString(output, "clusterGraph", tile.clusterGraph);
    }
    const std::array<std::pair<const char*, const std::vector<std::uint8_t>*>, 7> surfaceFields = {{
        {"groupExtras", &tile.groupExtras},
        {"groundMasks", &tile.groundMasks},
        {"layerCells", &tile.layerCells},
        {"layerPieces", &tile.layerPieces},
        {"layerMasks", &tile.layerMasks},
        {"layerLinks", &tile.layerLinks},
        {"steepExceptions", &tile.steepExceptions},
    }};
    for (const auto& field : surfaceFields)
    {
        if (!field.second->empty())
        {
            WriteByteString(output, field.first, *field.second);
        }
    }
    output += "})\n"
        "if not success then\n"
        "    error(\"LibNavMesh tile registration failed: \" .. tostring(errorCode) .. \": \" .. tostring(errorMessage))\n"
        "end\n";

    std::ofstream file(outputPath, std::ios::binary);
    if (!file)
    {
        Fail("unable to open output Lua file: " + outputPath.string());
    }
    file.write(output.data(), static_cast<std::streamsize>(output.size()));
    file.flush();
    if (!file)
    {
        Fail("error writing output Lua file: " + outputPath.string());
    }
}

// Write a map's tiles, then name them in order.
void WriteMapTiles(const Options& options, const std::vector<CompiledTile>& tiles)
{
    std::vector<fs::path> outputs(tiles.size());
    Progress progress("Writing tiles", tiles.size());
    ParallelFor(tiles.size(), [&](std::size_t index)
    {
        const CompiledTile& tile = tiles[index];
        outputs[index] = options.mapOutput / ("tile_" + std::to_string(tile.tileY) + "_" + std::to_string(tile.tileX) + ".lua");
        const fs::path temporary = outputs[index].string() + ".tmp";
        WriteLuaFile(temporary, options, tile);
        fs::rename(temporary, outputs[index]);
        progress.Advance();
    });
    progress.Finish();
    for (const fs::path& output : outputs)
    {
        std::cout << "Output: " << output.string() << '\n';
    }
    std::cout << std::flush;
}

// Read back a tile that WriteLuaFile wrote under the surfaces rule, as far as the graph and another WriteLuaFile need it. Only
// that function's own layout is understood. A cluster graph or steep exceptions in the file are dropped, to be built anew.
CompiledTile ReadLuaFile(const fs::path& path, const Options& options)
{
    const std::string text = ReadFileBytes(path, "compiled tile");
    const auto invalid = [&](const std::string& reason)
    {
        Fail("compiled tile " + path.string() + " " + reason);
    };
    CompiledTile tile;
    tile.source = path;
    const std::array<std::pair<std::string_view, std::vector<std::uint8_t>*>, 8> byteFields = {{
        {"cellMap", &tile.cellMap},
        {"fineTriangles", &tile.fineTriangles},
        {"groupExtras", &tile.groupExtras},
        {"groundMasks", &tile.groundMasks},
        {"layerCells", &tile.layerCells},
        {"layerPieces", &tile.layerPieces},
        {"layerMasks", &tile.layerMasks},
        {"layerLinks", &tile.layerLinks},
    }};
    std::map<std::string_view, std::string_view> values;
    std::vector<std::uint8_t> dropped;
    std::vector<std::uint8_t>* target = nullptr; // The byte field being read.
    std::string_view rest = text;
    bool complete = false;
    while (!rest.empty())
    {
        const std::size_t newline = rest.find('\n');
        std::string_view line = rest.substr(0, newline);
        rest.remove_prefix(newline == std::string_view::npos ? rest.size() : newline + 1);
        complete = line == "end";
        if (target != nullptr)
        {
            if (line == "    }),")
            {
                target = nullptr;
                continue;
            }
            if (line.size() < 11 || line.substr(0, 9) != "        \"" || line.substr(line.size() - 2) != "\",")
            {
                invalid("has an unreadable string");
            }
            line = line.substr(9, line.size() - 11);
            for (std::size_t index = 0; index < line.size();)
            {
                if (line[index] != '\\')
                {
                    target->push_back(static_cast<std::uint8_t>(line[index++]));
                    continue;
                }
                const std::size_t first = ++index;
                unsigned int value = 0;
                for (; index < line.size() && index < first + 3 && line[index] >= '0' && line[index] <= '9'; ++index)
                {
                    value = value * 10 + static_cast<unsigned int>(line[index] - '0');
                }
                if (index == first || value > 255)
                {
                    invalid("has an unreadable escape");
                }
                target->push_back(static_cast<std::uint8_t>(value));
            }
            continue;
        }
        const std::size_t equals = line.find(" = ");
        if (line.substr(0, 4) != "    " || equals == std::string_view::npos)
        {
            continue;
        }
        const std::string_view name = line.substr(4, equals - 4);
        const std::string_view value = line.substr(equals + 3);
        if (value == "table.concat({")
        {
            target = &dropped;
            for (const auto& field : byteFields)
            {
                target = field.first == name ? field.second : target;
            }
            if (target == &dropped && name != "clusterGraph" && name != "steepExceptions")
            {
                invalid("has the unknown field " + std::string(name));
            }
        }
        else if (!value.empty() && value.back() == ',')
        {
            values[name] = value.substr(0, value.size() - 1);
        }
    }
    int schemaVersion = 0;
    int mapID = 0;
    if (!complete || !ParseToken(values["schemaVersion"], schemaVersion) || !ParseToken(values["mapID"], mapID)
        || !ParseToken(values["tileY"], tile.tileY) || !ParseToken(values["tileX"], tile.tileX)
        || !ParseToken(values["originX"], tile.originX) || !ParseToken(values["originZ"], tile.originZ)
        || tile.cellMap.size() != static_cast<std::size_t>(kGroupCount) * 2 || tile.tileY < 0 || tile.tileY >= 64 || tile.tileX < 0
        || tile.tileX >= 64)
    {
        invalid("is incomplete");
    }
    if (schemaVersion != kSchemaVersion || mapID != options.mapID || values["sourceProduct"] != LuaQuote(options.sourceProduct)
        || values["sourceBuild"] != LuaQuote(options.sourceBuild))
    {
        invalid("comes from another map, build or format");
    }

    // Unpack what BuildFineData packed: each cell's level, and each triangle's code and movement class.
    tile.levels.assign(kTrianglesPerType, 0);
    tile.fineCodes.assign(kTriangleSlotCount, kTriangleAbsent);
    tile.moveClasses.assign(kTriangleSlotCount, 0);
    for (int group = 0; group < kGroupCount; ++group)
    {
        const unsigned int value = tile.cellMap[group * 2] | static_cast<unsigned int>(tile.cellMap[group * 2 + 1]) << 8;
        const std::size_t record = value < kCellMapFineBase ? 0 : static_cast<std::size_t>(value - kCellMapFineBase) * kFineRecordTriangles * 2;
        if (value >= kCellMapFineBase && record + kFineRecordTriangles * 2 > tile.fineTriangles.size())
        {
            invalid("names a fine record it lacks");
        }
        for (int quadrant = 0; quadrant < 4; ++quadrant)
        {
            const int cell = (group / kGroupsPerAxis * 2 + quadrant / 2) * kCellsPerAxis + group % kGroupsPerAxis * 2 + quadrant % 2;
            tile.levels[cell] = static_cast<std::uint8_t>(value < kCellMapFineBase ? value % kCellMapClassStep : 0);
            for (int type = 0; type < kTriangleTypeCount; ++type)
            {
                const int triangle = type * kTrianglesPerType + cell;
                if (value < kCellMapFineBase)
                {
                    tile.moveClasses[triangle] = static_cast<std::uint8_t>(value / kCellMapClassStep);
                    continue;
                }
                const std::size_t offset = record + static_cast<std::size_t>(quadrant * 4 + type) * 2;
                const auto code = static_cast<std::uint16_t>(tile.fineTriangles[offset] | tile.fineTriangles[offset + 1] << 8);
                tile.fineCodes[triangle] = code;
                if (code > kTriangleWalkable && code < kTriangleWalkable + kMoveClassCount)
                {
                    tile.moveClasses[triangle] = static_cast<std::uint8_t>(code - kTriangleWalkable);
                }
            }
        }
    }
    return tile;
}

void PutUnsigned(std::vector<std::uint8_t>& bytes, std::uint32_t value, int count)
{
    for (int index = 0; index < count; ++index)
    {
        bytes.push_back(static_cast<std::uint8_t>((value >> (8 * index)) & 0xFF));
    }
}

// Join the tiles' surfaces across their seams: connect components, open the outer sides of masked border cells, and link
// nodes across seams. Then keep the components that some open ground reaches.
void JoinSurfaceTiles(std::vector<CompiledTile>& tiles)
{
    std::unordered_map<int, std::size_t> byTile;
    std::vector<std::size_t> base(tiles.size() + 1, 0);
    for (std::size_t index = 0; index < tiles.size(); ++index)
    {
        byTile[tiles[index].tileY * 64 + tiles[index].tileX] = index;
        base[index + 1] = base[index] + tiles[index].surfaceData.seeded.size();
    }
    std::vector<std::size_t> parent(base.back());
    for (std::size_t index = 0; index < parent.size(); ++index)
    {
        parent[index] = index;
    }
    const auto findRoot = [&](std::size_t id)
    {
        while (parent[id] != id)
        {
            parent[id] = parent[parent[id]];
            id = parent[id];
        }
        return id;
    };
    for (std::size_t index = 0; index < tiles.size(); ++index)
    {
        for (int side = 0; side < 2; ++side)
        {
            // Terrain +X is the tile with the next lower tileY, and terrain +Z the one with the next lower tileX.
            const auto found = byTile.find((tiles[index].tileY - (side == 0 ? 1 : 0)) * 64 + tiles[index].tileX - (side == 1 ? 1 : 0));
            if (found == byTile.end())
            {
                continue;
            }
            const std::size_t other = found->second;
            SurfaceEncoding& a = tiles[index].surfaceData;
            SurfaceEncoding& b = tiles[other].surfaceData;
            const SurfaceSeam& seamA = a.seams[side];
            const SurfaceSeam& seamB = b.seams[side + 2];
            for (int k = 0; k < kRasterSide; ++k)
            {
                const int cellA = side == 0 ? k / kRasterPerCell * kCellsPerAxis + kCellsPerAxis - 1
                                            : (kCellsPerAxis - 1) * kCellsPerAxis + k / kRasterPerCell;
                const int cellB = side == 0 ? k / kRasterPerCell * kCellsPerAxis : k / kRasterPerCell;
                const int position = k % kRasterPerCell;
                for (std::uint32_t floorA = seamA.first[k]; floorA < seamA.first[k + 1]; ++floorA)
                {
                    const SeamFloor& fa = seamA.floors[floorA];
                    const SeamFloor* fb = nullptr;
                    for (std::uint32_t floorB = seamB.first[k]; floorB < seamB.first[k + 1] && fb == nullptr; ++floorB)
                    {
                        const SeamFloor& candidate = seamB.floors[floorB];
                        if (std::abs(candidate.height - fa.height) <= kStepHeight || (fa.level && candidate.level))
                        {
                            fb = &candidate;
                        }
                    }
                    if (fb == nullptr)
                    {
                        continue;
                    }
                    // Components join within step height only, as within a tile; two terrain-level floors still open the side
                    // between their triangles, whose steep codes rule on the slope.
                    if (std::abs(fb->height - fa.height) <= kStepHeight)
                    {
                        parent[findRoot(base[index] + fa.component)] = findRoot(base[other] + fb->component);
                    }
                    if (fa.level && fb->level)
                    {
                        const float drop = fa.height - fb->height;
                        if ((fa.swum && drop > kStepHeight) || (fb->swum && -drop > kStepHeight))
                        {
                            ++tiles[index].surfaces.cutSeamPairs;
                        }
                        if (fa.node == static_cast<std::uint32_t>(side) && fb->node == static_cast<std::uint32_t>(side + 2) && position > 0
                            && position + 1 < kRasterPerCell)
                        {
                            if (a.groundMaskOf[cellA] >= 0)
                            {
                                a.openSides[a.groundMaskOf[cellA]] |= static_cast<std::uint8_t>(1u << side);
                            }
                            if (b.groundMaskOf[cellB] >= 0)
                            {
                                b.openSides[b.groundMaskOf[cellB]] |= static_cast<std::uint8_t>(1u << (side + 2));
                            }
                        }
                        continue;
                    }
                    if (fa.node == kNoSurfaceNode || fb->node == kNoSurfaceNode
                        || !IsLinkCrossingReachable(fa.node, EdgeSample(side, position), kSideX[side] * 0.5, kSideZ[side] * 0.5)
                        || !IsLinkCrossingReachable(fb->node, EdgeSample(side + 2, position), -kSideX[side] * 0.5, -kSideZ[side] * 0.5))
                    {
                        continue;
                    }
                    a.links.push_back({cellA, fa.node, static_cast<std::uint8_t>(side + 1), true, fb->node,
                        static_cast<std::uint8_t>(EdgeSample(side, position))});
                    b.links.push_back({cellB, fb->node, static_cast<std::uint8_t>(side + 3), true, fa.node,
                        static_cast<std::uint8_t>(EdgeSample(side + 2, position))});
                }
            }
        }
    }
    std::vector<std::uint8_t> rootSeeded(parent.size(), 0);
    for (std::size_t index = 0; index < tiles.size(); ++index)
    {
        const std::vector<std::uint8_t>& seeded = tiles[index].surfaceData.seeded;
        for (std::size_t component = 0; component < seeded.size(); ++component)
        {
            rootSeeded[findRoot(base[index] + component)] |= seeded[component];
        }
    }
    for (std::size_t index = 0; index < tiles.size(); ++index)
    {
        SurfaceEncoding& encoding = tiles[index].surfaceData;
        encoding.kept.resize(encoding.seeded.size());
        for (std::size_t component = 0; component < encoding.kept.size(); ++component)
        {
            encoding.kept[component] = rootSeeded[findRoot(base[index] + component)];
        }

        // Number the kept pieces within their cells, bottom up.
        std::vector<std::size_t> order;
        for (std::size_t piece = 0; piece < encoding.pieces.size(); ++piece)
        {
            if (encoding.kept[encoding.pieces[piece].component])
            {
                order.push_back(piece);
            }
        }
        std::sort(order.begin(), order.end(), [&](std::size_t first, std::size_t second)
        {
            const LayerPiece& a = encoding.pieces[first];
            const LayerPiece& b = encoding.pieces[second];
            return a.cell != b.cell ? a.cell < b.cell : a.low != b.low ? a.low < b.low : first < second;
        });
        encoding.pieceNode.assign(encoding.pieces.size(), -1);
        int previousCell = -1;
        int next = 0;
        for (const std::size_t piece : order)
        {
            next = encoding.pieces[piece].cell == previousCell ? next + 1 : 0;
            previousCell = encoding.pieces[piece].cell;
            if (kLayerNodeBase + next > 255)
            {
                Fail("a cell of tile " + std::to_string(tiles[index].tileY) + "_" + std::to_string(tiles[index].tileX)
                    + " holds more layer pieces than a link can name");
            }
            encoding.pieceNode[piece] = kLayerNodeBase + next;
        }
        tiles[index].surfaces.keptPieces = order.size();
    }
}

// Finish a tile under the surfaces rule once tiles are joined: code its triangles, keeping cells with surface data fine,
// and pack the surface fields (see docs/world-features.md#phase-2-format). Neighbors are by side, or null.
void FinishSurfaceTile(CompiledTile& tile, const std::array<const SurfaceEncoding*, 4>& neighbors)
{
    SurfaceEncoding& encoding = tile.surfaceData;
    TileSurfaces& stats = tile.surfaces;
    const std::string name = std::to_string(tile.tileY) + "_" + std::to_string(tile.tileX);

    // Links between kept nodes, by cell, source, direction and target.
    struct PackedLink
    {
        int cell;
        int source;
        int direction;
        int target;
        int sample;
    };
    std::vector<PackedLink> links;
    for (const LayerLink& link : encoding.links)
    {
        const SurfaceEncoding* targetTile = link.crossTile ? neighbors[link.direction - 1] : &encoding;
        const int source = link.source < kLayerNodeBase ? static_cast<int>(link.source) : encoding.pieceNode[link.source - kLayerNodeBase];
        const int target = targetTile == nullptr ? -1
            : link.target < kLayerNodeBase ? static_cast<int>(link.target) : targetTile->pieceNode[link.target - kLayerNodeBase];
        if (source >= 0 && target >= 0)
        {
            links.push_back({link.cell, source, link.direction, target, link.sample});
        }
    }
    const auto key = [](const PackedLink& link)
    {
        return std::make_tuple(link.cell, link.source, link.direction, link.target);
    };
    std::stable_sort(links.begin(), links.end(), [&](const PackedLink& a, const PackedLink& b) { return key(a) < key(b); });
    links.erase(std::unique(links.begin(), links.end(), [&](const PackedLink& a, const PackedLink& b) { return key(a) == key(b); }),
        links.end());
    stats.keptLinks = links.size();

    std::vector<std::vector<std::size_t>> cellPieces(kTrianglesPerType);
    for (std::size_t piece = 0; piece < encoding.pieces.size(); ++piece)
    {
        if (encoding.pieceNode[piece] >= 0)
        {
            cellPieces[encoding.pieces[piece].cell].push_back(piece);
        }
    }
    std::vector<bool> extendedCells(kTrianglesPerType, false);
    std::vector<bool> fineCells(kTrianglesPerType, false);
    std::vector<std::size_t> firstLink(kTrianglesPerType + 1, 0);
    for (const PackedLink& link : links)
    {
        ++firstLink[link.cell + 1];
    }
    for (int cell = 0; cell < kTrianglesPerType; ++cell)
    {
        firstLink[cell + 1] += firstLink[cell];
        std::sort(cellPieces[cell].begin(), cellPieces[cell].end(), [&](std::size_t a, std::size_t b)
        {
            return encoding.pieceNode[a] < encoding.pieceNode[b];
        });
        extendedCells[cell] = encoding.groundMaskOf[cell] >= 0 || !cellPieces[cell].empty() || firstLink[cell + 1] > firstLink[cell];
        fineCells[cell] = extendedCells[cell];
        for (int type = 0; type < kTriangleTypeCount; ++type)
        {
            fineCells[cell] = fineCells[cell] || encoding.carvedSlots[type * kTrianglesPerType + cell];
        }
    }

    tile.moveClasses = std::move(encoding.moveClasses);
    std::vector<std::uint8_t> cellClasses;
    for (int cell = 0; cell < kTrianglesPerType && !tile.moveClasses.empty(); ++cell)
    {
        const std::uint8_t kind = tile.moveClasses[cell];
        bool same = true;
        for (int type = 1; type < kTriangleTypeCount; ++type)
        {
            same = same && tile.moveClasses[type * kTrianglesPerType + cell] == kind;
        }
        cellClasses.push_back(same ? kind : kMixedCellClass);
    }
    tile.levels = BuildAdaptiveLevelMap(tile.occupiedSlots, fineCells, tile.heightBytes, tile.heightMinimum, tile.heightScale, cellClasses);
    std::vector<int> groups;
    BuildFineData(tile, tile.occupiedSlots, encoding.carvedSlots, tile.heightBytes, tile.heightMinimum, tile.heightScale, extendedCells,
        &groups, encoding.coveredSlots);
    stats.extendedGroups = groups.size();

    std::map<std::array<std::uint8_t, kGroundMaskBytes>, std::uint32_t> groundIndex;
    std::map<SampleMask, std::uint32_t> layerMaskIndex;
    SampleMask full{};
    full.fill(0xFF);
    std::uint32_t layerCellCount = 0;
    std::uint32_t pieceCount = 0;
    for (const int group : groups)
    {
        const int baseCell = group / kGroupsPerAxis * 2 * kCellsPerAxis + group % kGroupsPerAxis * 2;
        std::array<std::uint32_t, 4> groundNumbers{};
        std::array<std::uint32_t, 4> layerNumbers{};
        for (int quadrant = 0; quadrant < 4; ++quadrant)
        {
            const int cell = baseCell + quadrant / 2 * kCellsPerAxis + quadrant % 2;
            const std::int32_t masked = encoding.groundMaskOf[cell];
            if (masked >= 0)
            {
                std::array<std::uint8_t, kGroundMaskBytes> record{};
                std::copy(encoding.groundMasks[masked].begin(), encoding.groundMasks[masked].end(), record.begin());
                record[kSampleMaskBytes] = encoding.openSides[masked];
                const auto inserted = groundIndex.emplace(record, static_cast<std::uint32_t>(groundIndex.size() + 1));
                if (inserted.second)
                {
                    tile.groundMasks.insert(tile.groundMasks.end(), record.begin(), record.end());
                }
                groundNumbers[quadrant] = inserted.first->second;
            }
            const std::size_t linkCount = firstLink[cell + 1] - firstLink[cell];
            if (cellPieces[cell].empty() && linkCount == 0)
            {
                continue;
            }
            layerNumbers[quadrant] = ++layerCellCount;
            const std::size_t linksWritten = tile.layerLinks.size() / kLayerLinkBytes;
            if (linkCount > 0xFFFF || linksWritten + linkCount > kLinkPortalTileSlots)
            {
                Fail("tile " + name + " has more layer links than its format holds");
            }
            PutUnsigned(tile.layerCells, static_cast<std::uint32_t>(cell), 2);
            PutUnsigned(tile.layerCells, pieceCount, 2);
            PutUnsigned(tile.layerCells, static_cast<std::uint32_t>(cellPieces[cell].size()), 1);
            PutUnsigned(tile.layerCells, static_cast<std::uint32_t>(linksWritten), 3);
            PutUnsigned(tile.layerCells, static_cast<std::uint32_t>(linkCount), 2);
            for (const std::size_t index : cellPieces[cell])
            {
                const LayerPiece& piece = encoding.pieces[index];
                std::uint32_t maskNumber = 0;
                if (piece.mask != full)
                {
                    const auto inserted = layerMaskIndex.emplace(piece.mask, static_cast<std::uint32_t>(layerMaskIndex.size() + 1));
                    if (inserted.second)
                    {
                        tile.layerMasks.insert(tile.layerMasks.end(), piece.mask.begin(), piece.mask.end());
                    }
                    maskNumber = inserted.first->second;
                }
                const double low = std::floor(piece.low * kLayerHeightScale);
                const double high = std::ceil(piece.high * kLayerHeightScale);
                if (low < -32768.0 || high > 32767.0)
                {
                    Fail("a layer piece of tile " + name + " lies outside the stored height range");
                }
                PutUnsigned(tile.layerPieces, maskNumber, 2);
                PutUnsigned(tile.layerPieces, static_cast<std::uint32_t>(static_cast<std::int32_t>(low)) & 0xFFFF, 2);
                PutUnsigned(tile.layerPieces, static_cast<std::uint32_t>(static_cast<std::int32_t>(high)) & 0xFFFF, 2);
                ++pieceCount;
            }
            for (std::size_t index = firstLink[cell]; index < firstLink[cell + 1]; ++index)
            {
                const PackedLink& link = links[index];
                PutUnsigned(tile.layerLinks, static_cast<std::uint32_t>(link.source), 1);
                PutUnsigned(tile.layerLinks, static_cast<std::uint32_t>(link.direction | link.target << 3), 2);
                PutUnsigned(tile.layerLinks, static_cast<std::uint32_t>(link.sample), 1);
            }
        }
        for (const std::uint32_t number : groundNumbers)
        {
            PutUnsigned(tile.groupExtras, number, 2);
        }
        for (const std::uint32_t number : layerNumbers)
        {
            PutUnsigned(tile.groupExtras, number, 2);
        }
    }
    if (groundIndex.size() > 0xFFFF || layerCellCount > 0xFFFF || pieceCount > 0xFFFF || layerMaskIndex.size() > 0xFFFF)
    {
        Fail("tile " + name + " has more surface records than its format holds");
    }
    stats.layerCells = layerCellCount;
    stats.groundMaskRecords = groundIndex.size();
    stats.layerMaskRecords = layerMaskIndex.size();
}

// Join the tiles' components across their seams, as JoinSurfaceTiles does, and return per tile the border components holding
// ground that no open ground of any tile reaches, sorted by number, for a second compile that culls them.
std::vector<std::vector<std::int32_t>> FindUnreachedBorderGround(const std::vector<CompiledTile>& tiles)
{
    std::unordered_map<int, std::size_t> byTile;
    std::vector<std::size_t> base(tiles.size() + 1, 0);
    for (std::size_t index = 0; index < tiles.size(); ++index)
    {
        byTile[tiles[index].tileY * 64 + tiles[index].tileX] = index;
        base[index + 1] = base[index] + tiles[index].surfaceData.seeded.size();
    }
    std::vector<std::size_t> parent(base.back());
    for (std::size_t index = 0; index < parent.size(); ++index)
    {
        parent[index] = index;
    }
    const auto findRoot = [&](std::size_t id)
    {
        while (parent[id] != id)
        {
            parent[id] = parent[parent[id]];
            id = parent[id];
        }
        return id;
    };
    for (std::size_t index = 0; index < tiles.size(); ++index)
    {
        for (int side = 0; side < 2; ++side)
        {
            const auto found = byTile.find((tiles[index].tileY - (side == 0 ? 1 : 0)) * 64 + tiles[index].tileX - (side == 1 ? 1 : 0));
            if (found == byTile.end())
            {
                continue;
            }
            const std::size_t other = found->second;
            const SurfaceSeam& seamA = tiles[index].surfaceData.seams[side];
            const SurfaceSeam& seamB = tiles[other].surfaceData.seams[side + 2];
            for (int k = 0; k < kRasterSide; ++k)
            {
                for (std::uint32_t floorA = seamA.first[k]; floorA < seamA.first[k + 1]; ++floorA)
                {
                    const SeamFloor& fa = seamA.floors[floorA];
                    for (std::uint32_t floorB = seamB.first[k]; floorB < seamB.first[k + 1]; ++floorB)
                    {
                        const SeamFloor& fb = seamB.floors[floorB];
                        if (std::abs(fb.height - fa.height) <= kStepHeight)
                        {
                            parent[findRoot(base[index] + fa.component)] = findRoot(base[other] + fb.component);
                            break;
                        }
                    }
                }
            }
        }
    }
    std::vector<std::uint8_t> rootSeeded(parent.size(), 0);
    for (std::size_t index = 0; index < tiles.size(); ++index)
    {
        const std::vector<std::uint8_t>& seeded = tiles[index].surfaceData.seeded;
        for (std::size_t component = 0; component < seeded.size(); ++component)
        {
            rootSeeded[findRoot(base[index] + component)] |= seeded[component];
        }
    }
    std::vector<std::vector<std::int32_t>> unreached(tiles.size());
    for (std::size_t index = 0; index < tiles.size(); ++index)
    {
        const std::vector<std::uint8_t>& borderGround = tiles[index].surfaceData.borderGround;
        for (std::size_t component = 0; component < borderGround.size(); ++component)
        {
            if (borderGround[component] && !rootSeeded[findRoot(base[index] + component)])
            {
                unreached[index].push_back(static_cast<std::int32_t>(component));
            }
        }
    }
    return unreached;
}

// Join the tiles compiled under the surfaces rule and finish each, on all cores.
void FinishSurfaceTiles(std::vector<CompiledTile>& tiles)
{
    JoinSurfaceTiles(tiles);
    std::unordered_map<int, const SurfaceEncoding*> byTile;
    for (const CompiledTile& tile : tiles)
    {
        byTile[tile.tileY * 64 + tile.tileX] = &tile.surfaceData;
    }
    std::atomic<std::size_t> next{0};
    std::vector<std::string> errors(tiles.size());
    const auto worker = [&]()
    {
        for (std::size_t index = next++; index < tiles.size(); index = next++)
        {
            CompiledTile& tile = tiles[index];
            std::array<const SurfaceEncoding*, 4> neighbors{};
            for (int side = 0; side < 4; ++side)
            {
                // Terrain +X is the tile with the next lower tileY, and terrain +Z the one with the next lower tileX.
                const int tileY = tile.tileY - kSideX[side];
                const int tileX = tile.tileX - kSideZ[side];
                const auto found = byTile.find(tileY * 64 + tileX);
                neighbors[side] = found == byTile.end() ? nullptr : found->second;
            }
            try
            {
                FinishSurfaceTile(tile, neighbors);
            }
            catch (const std::exception& exception)
            {
                errors[index] = exception.what();
            }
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
    for (const std::string& error : errors)
    {
        if (!error.empty())
        {
            Fail(error);
        }
    }
    for (CompiledTile& tile : tiles)
    {
        tile.surfaceData = {};
        tile.occupiedSlots = {};
        tile.heightBytes = {};
    }
}

CompiledTile CompileTile(const fs::path& inputPath, const ObstacleSet* obstacles, const LiquidRules* liquids,
    const std::vector<std::int32_t>* cull = nullptr)
{
    CompiledTile tile;
    tile.source = inputPath;
    tile.tileY = ParseTileCoordinate(inputPath, true);
    tile.tileX = ParseTileCoordinate(inputPath, false);

    std::vector<Vec3> vertices;
    std::vector<Face> faces;
    StageTimer timer;
    ReadOBJ(inputPath, vertices, faces);
    timer.Mark(kStageRead);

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
    // Owners of each edge, by its first vertex and direction: up to two, and how many faces claimed it.
    struct Edge
    {
        std::array<EdgeOwner, 2> owners;
        int count = 0;
    };
    std::vector<Edge> edgeOwners(static_cast<std::size_t>(kGridSide) * kGridSide * kEdgeDirections);
    std::array<std::vector<std::array<Point2, 2>>, kTriangleTypeCount> typeEdges;
    for (int type = 0; type < kTriangleTypeCount; ++type)
    {
        typeEdges[type] = GetCanonicalEdges(kPatterns[type].points);
    }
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
        const std::vector<std::array<Point2, 2>>& edges = typeEdges[type];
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
            Edge& edge = edgeOwners[EdgeIndex(edgeA, edgeB)];
            if (edge.count == 2)
            {
                Fail("terrain topology contains a non-manifold edge");
            }
            edge.owners[edge.count++] = {type, cellX, cellZ, static_cast<int>(edgeIndex)};
        }
    }

    if (maximumGridError > kGridTolerance)
    {
        Fail("grid reconstruction error exceeds tolerance");
    }

    std::array<std::array<bool, 3>, kTriangleTypeCount> hasNeighborRule{};
    std::array<std::array<std::array<int, 3>, 3>, kTriangleTypeCount> neighborRules{};
    for (const Edge& edge : edgeOwners)
    {
        if (edge.count != 2)
        {
            continue;
        }
        const std::array<EdgeOwner, 2>& owners = edge.owners;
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

    const bool surfaceRule = obstacles != nullptr && obstacles->rule == "surfaces";
    const bool swimFloors = liquids != nullptr && obstacles != nullptr && (surfaceRule || !obstacles->surfaceDirectory.empty());
    LiquidColumns liquidColumns;
    timer.Mark(kStageTopology);
    if (liquids != nullptr)
    {
        tile.liquids = ClassifyLiquids(inputPath, tile.tileY, tile.tileX, *liquids, occupiedSlots, heightBytes, minimumHeight, heightScale,
            swimFloors ? &liquidColumns : nullptr);
    }
    timer.Mark(kStageLiquids);
    if (obstacles != nullptr && (surfaceRule || !obstacles->surfaceDirectory.empty()))
    {
        tile.surfaces = BuildSurfaces(*obstacles, tile.tileY, tile.tileX, minimumX, minimumZ, occupiedSlots, heightBytes, minimumHeight,
            heightScale, surfaceRule ? &tile.surfaceData : nullptr, cull, swimFloors ? &liquidColumns : nullptr);
    }
    if (surfaceRule)
    {
        // Coded once the tiles are joined (see FinishSurfaceTile).
        tile.occupiedSlots = std::move(occupiedSlots);
        tile.heightBytes = std::move(heightBytes);
        tile.heightMinimum = minimumHeight;
        tile.heightScale = heightScale;
    }
    else
    {
        if (obstacles != nullptr && obstacles->rule != "none")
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
    }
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

// A portal pair of a steep triangle whose walkability differs from the steep rule. Slots name the triangle's portals as the
// runtime does: 1 to 3 its sides, and kSteepLinkSlotBase + k the link in the k-th record of its cell's layer links.
struct SteepPair
{
    int from;
    int to;
    bool allowed;
};
using SteepExceptionMap = std::map<std::int64_t, std::vector<SteepPair>>; // By triangle leaf key: tile index * 65536 + triangle.

// Read the lines "tileY tileX triangle fromSlot toSlot allowed" that tools\compiler\steep_exceptions.lua writes.
SteepExceptionMap ReadSteepExceptions(const fs::path& path)
{
    std::ifstream input(path);
    if (!input)
    {
        Fail("unable to open steep exceptions: " + path.string());
    }
    SteepExceptionMap exceptions;
    int tileY = 0;
    int tileX = 0;
    int triangle = 0;
    int from = 0;
    int to = 0;
    int allowed = 0;
    while (input >> tileY >> tileX >> triangle >> from >> to >> allowed)
    {
        if (tileY < 0 || tileY >= 64 || tileX < 0 || tileX >= 64 || triangle < 0 || triangle >= kTriangleSlotCount
            || from < 1 || from >= kSteepSlotLimit || to < 1 || to >= kSteepSlotLimit || from == to || (allowed != 0 && allowed != 1))
        {
            Fail("invalid steep exception in " + path.string());
        }
        exceptions[static_cast<std::int64_t>(tileY * 64 + tileX) * kTriangleSlotCount + triangle].push_back({from, to, allowed == 1});
    }
    if (!input.eof())
    {
        Fail("unreadable steep exceptions: " + path.string());
    }
    return exceptions;
}

struct GraphLeaf
{
    int tile;
    int triangle; // Canonical triangle ID, or -1 for a layer piece.
    int type;
    int leafX;
    int leafZ;
    int size;
    int cluster;
    bool steep;
    double gradientX;
    double gradientZ;
    int moveClass = 0; // Layer pieces and steep triangles are walked.
    bool piece = false;
    int cell = 0; // A layer piece's cell and node.
    int node = 0;
};

struct GraphPortal
{
    std::uint32_t key;
    int leafA; // Owner: the leaf whose whole side is the shared edge, or a link's owning piece.
    int leafB;
    int sideA; // The side holding the portal, or -1 for a link.
    int sideB;
    double worldX;
    double worldY;
    int direction = -1; // A link's direction (0 within a cell, else the side plus one), or -1 for a triangle side.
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
    std::vector<std::int16_t> openSides; // Per cell: the open-side byte of its ground mask, or -1 without one.
    std::vector<std::int32_t> layerCell; // Per cell: byte offset of its layerCells record, or -1.
    std::unordered_map<int, int> pieceLeaves; // Leaf index of each layer piece, by cell * 256 + node.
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

using MoveLengths = std::array<double, kMoveClassCount>; // Yards moved in each movement class.

/// An edge between two entrances of a cluster: the target's index and the stored length in each class, in eighths of a yard.
struct GraphEdge
{
    int target;
    std::array<std::uint16_t, kMoveClassCount> lengths;
};

/// A move between two portals of a cluster, across one leaf.
struct GraphArc
{
    int target; // Index of the portal among the cluster's.
    int moveClass;
    double length;
    int leaf;
};

/// A point of a path between two entrances while it is straightened, with the layer pieces on its two sides, or -1 for the ground.
struct PathPoint
{
    double worldX;
    double worldY;
    int inPiece;
    int outPiece;
};

class MapGraphBuilder
{
public:
    MapGraphBuilder(std::vector<CompiledTile>& tiles, const SteepExceptionMap& steepExceptions)
        : steepExceptions_(steepExceptions)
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
            view.openSides.assign(kTrianglesPerType, -1);
            view.layerCell.assign(kTrianglesPerType, -1);
            // Read each cell's surface records as the runtime does: an extended group's record index is below
            // #groupExtras / kGroupExtraBytes.
            for (int cell = 0; cell < kTrianglesPerType && !tile.groupExtras.empty(); ++cell)
            {
                const int cellX = cell % kCellsPerAxis;
                const int cellZ = cell / kCellsPerAxis;
                const int value = ReadU16(tile.cellMap, static_cast<std::size_t>((cellZ / 2 * kGroupsPerAxis + cellX / 2) * 2));
                const int record = value - static_cast<int>(kCellMapFineBase);
                if (record < 0 || static_cast<std::size_t>(record) * kGroupExtraBytes >= tile.groupExtras.size())
                {
                    continue;
                }
                const std::size_t extra = static_cast<std::size_t>(record) * kGroupExtraBytes + (cellZ % 2 * 2 + cellX % 2) * 2;
                const int mask = ReadU16(tile.groupExtras, extra);
                const int layer = ReadU16(tile.groupExtras, extra + 8);
                if (mask > 0)
                {
                    view.openSides[cell] = tile.groundMasks[static_cast<std::size_t>(mask - 1) * kGroundMaskBytes + kSampleMaskBytes];
                }
                if (layer > 0)
                {
                    view.layerCell[cell] = (layer - 1) * kLayerCellBytes;
                }
            }
            views_.push_back(std::move(view));
        }
    }

    void Build()
    {
        RunGraphStep("Collecting leaves", [&]() { CollectLeaves(); });
        RunGraphStep("Collecting portals", [&]() { CollectPortals(); });
        if (!steepExceptions_.empty())
        {
            RunGraphStep("Applying steep exceptions", [&]() { ApplySteepExceptions(); });
        }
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
    std::map<int, std::vector<std::vector<GraphEdge>>> clusterEdges_;
    std::unordered_map<int, std::pair<std::uint16_t, std::uint16_t>> hubMasks_; // Entrance portal: hubs it reaches, hubs reaching it.
    const SteepExceptionMap& steepExceptions_;
    std::unordered_map<int, std::unordered_map<int, bool>> steepOverrides_; // Leaf index: walkability by fromSlot * 256 + toSlot.

    static int ReadU16(const std::vector<std::uint8_t>& bytes, std::size_t offset)
    {
        return bytes[offset] | bytes[offset + 1] << 8;
    }

    static std::int64_t LeafKey(const GraphTileView& view, int triangle)
    {
        return static_cast<std::int64_t>(view.tile->tileY * 64 + view.tile->tileX) * kTriangleSlotCount + triangle;
    }

    std::int64_t KeyOf(const GraphLeaf& leaf) const
    {
        const GraphTileView& view = views_[leaf.tile];
        if (!leaf.piece)
        {
            return LeafKey(view, leaf.triangle);
        }
        return kPieceLeafBase + (static_cast<std::int64_t>(view.tile->tileY * 64 + view.tile->tileX) * kTrianglesPerType + leaf.cell) * 256
            + leaf.node;
    }

    // The leaf of a cell's node: ground triangle 0 to 3, or layer piece 4 and up; -1 when it is not a leaf.
    static int LeafOfNode(const GraphTileView& view, int cell, int node)
    {
        if (node < kLayerNodeBase)
        {
            return view.leafIndex[node * kTrianglesPerType + cell];
        }
        const auto found = view.pieceLeaves.find(cell * 256 + node);
        return found == view.pieceLeaves.end() ? -1 : found->second;
    }

    // The tile view and cell a link of a cell points to, by its direction; null off the compiled map.
    const GraphTileView* LinkTarget(const GraphTileView& view, int cell, int direction, int& targetCell) const
    {
        int cellX = cell % kCellsPerAxis;
        int cellZ = cell / kCellsPerAxis;
        const GraphTileView* target = &view;
        if (direction > 0)
        {
            cellX += kSideX[direction - 1];
            cellZ += kSideZ[direction - 1];
            // Terrain +X is the tile with the next lower tileY, and terrain +Z the one with the next lower tileX.
            if (cellX < 0 || cellX >= kCellsPerAxis || cellZ < 0 || cellZ >= kCellsPerAxis)
            {
                target = View(view.tile->tileY - kSideX[direction - 1], view.tile->tileX - kSideZ[direction - 1]);
                cellX = (cellX + kCellsPerAxis) % kCellsPerAxis;
                cellZ = (cellZ + kCellsPerAxis) % kCellsPerAxis;
            }
        }
        targetCell = cellZ * kCellsPerAxis + cellX;
        return target;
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
                        if (code == kTriangleAbsent)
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
                        leaf.moveClass = steep ? 0 : view.tile->MoveClass(triangle);
                        view.leafIndex[triangle] = static_cast<int>(leaves_.size());
                        clusterLeaves_[leaf.cluster].push_back(static_cast<int>(leaves_.size()));
                        leaves_.push_back(leaf);
                    }
                }
            }

            // Layer pieces: one leaf each, in the cluster of its cell, never steep.
            for (int cell = 0; cell < kTrianglesPerType; ++cell)
            {
                const std::int32_t record = view.layerCell[cell];
                if (record < 0)
                {
                    continue;
                }
                const int count = view.tile->layerCells[static_cast<std::size_t>(record) + 4];
                for (int piece = 0; piece < count; ++piece)
                {
                    GraphLeaf leaf{};
                    leaf.tile = slot;
                    leaf.triangle = -1;
                    leaf.type = -1;
                    leaf.leafX = cell % kCellsPerAxis;
                    leaf.leafZ = cell / kCellsPerAxis;
                    leaf.size = 1;
                    leaf.cluster = (view.tile->tileY * 64 + view.tile->tileX) * kClustersPerTile
                        + (leaf.leafZ / kClusterCells) * kClustersPerAxis + leaf.leafX / kClusterCells;
                    leaf.piece = true;
                    leaf.cell = cell;
                    leaf.node = kLayerNodeBase + piece;
                    view.pieceLeaves[cell * 256 + leaf.node] = static_cast<int>(leaves_.size());
                    clusterLeaves_[leaf.cluster].push_back(static_cast<int>(leaves_.size()));
                    leaves_.push_back(leaf);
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
        // A masked cell opens a side only where the two triangles' largest walkable pieces touch.
        const int open = leaf.size == 1 ? view.openSides[leaf.leafZ * kCellsPerAxis + leaf.leafX] : -1;
        if (deltaX == 0 && deltaZ == 0)
        {
            const int bit = neighborType == (leaf.type + 1) % kTriangleTypeCount ? 4 + leaf.type : 4 + neighborType;
            if (open >= 0 && (open & (1 << bit)) == 0)
            {
                return;
            }
            const int neighbor = view.leafIndex[neighborType * kTrianglesPerType + leaf.leafZ * kCellsPerAxis + leaf.leafX];
            if (neighbor >= 0)
            {
                visit(neighbor, FacingSide(neighborType, leaf.type, false));
            }
            return;
        }

        // Across the cell side, the side is open where the masked cell, this one or its fine neighbor, says so; the open
        // bits of two masked cells facing each other agree.
        if (open >= 0 && (open & (1 << leaf.type)) == 0)
        {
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
                const int neighborOpen = open < 0 && size == 1 ? neighborView->openSides[neighborZ * kCellsPerAxis + neighborX] : -1;
                if (triangle != previous && neighbor >= 0 && (neighborOpen < 0 || (neighborOpen & (1 << neighborType)) != 0))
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
            if (leaf.piece)
            {
                continue;
            }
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
        CollectLinkPortals(lists);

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

    // Add a portal for every link, from the record its owner holds, located between the two samples where it crosses, as
    // the runtime's GetLinkPortal does.
    void CollectLinkPortals(std::vector<std::vector<LeafPortal>>& lists)
    {
        std::size_t missing = 0;
        for (const GraphTileView& view : views_)
        {
            const CompiledTile& tile = *view.tile;
            const std::uint32_t tileIndex = static_cast<std::uint32_t>(tile.tileY * 64 + tile.tileX);
            for (int cell = 0; cell < kTrianglesPerType; ++cell)
            {
                const std::int32_t record = view.layerCell[cell];
                if (record < 0)
                {
                    continue;
                }
                const std::size_t base = static_cast<std::size_t>(record);
                const std::uint32_t firstLink = tile.layerCells[base + 5] | tile.layerCells[base + 6] << 8 | tile.layerCells[base + 7] << 16;
                const int linkCount = ReadU16(tile.layerCells, base + 8);
                for (int index = 0; index < linkCount; ++index)
                {
                    const std::uint32_t link = firstLink + static_cast<std::uint32_t>(index);
                    const std::size_t offset = static_cast<std::size_t>(link) * kLayerLinkBytes;
                    const int source = tile.layerLinks[offset];
                    const int packed = ReadU16(tile.layerLinks, offset + 1);
                    const int direction = packed & 7;
                    const int target = packed >> 3;
                    const int sample = tile.layerLinks[offset + 3];
                    // A link from the ground is owned by its piece, so only a piece's record can name the portal.
                    if (source < kLayerNodeBase)
                    {
                        continue;
                    }
                    int targetCell = 0;
                    const GraphTileView* targetView = LinkTarget(view, cell, direction, targetCell);
                    const int sourceLeaf = LeafOfNode(view, cell, source);
                    const int targetLeaf = targetView == nullptr ? -1 : LeafOfNode(*targetView, targetCell, target);
                    if (sourceLeaf < 0 || targetLeaf < 0)
                    {
                        ++missing;
                        continue;
                    }
                    if (target >= kLayerNodeBase && KeyOf(leaves_[targetLeaf]) < KeyOf(leaves_[sourceLeaf]))
                    {
                        continue;
                    }

                    // Between the centers of the two samples, in samples from the tile origin.
                    double sampleX = cell % kCellsPerAxis * kRasterPerCell + sample % kRasterPerCell + 0.5;
                    double sampleZ = cell / kCellsPerAxis * kRasterPerCell + sample / kRasterPerCell + 0.5;
                    if (direction > 0)
                    {
                        sampleX += kSideX[direction - 1] * 0.5;
                        sampleZ += kSideZ[direction - 1] * 0.5;
                    }
                    else
                    {
                        // Within a cell, the other sample is the one the target's record names.
                        for (int other = 0; other < linkCount; ++other)
                        {
                            const std::size_t reverse = static_cast<std::size_t>(firstLink + static_cast<std::uint32_t>(other)) * kLayerLinkBytes;
                            if (tile.layerLinks[reverse] == target && ReadU16(tile.layerLinks, reverse + 1) == source << 3)
                            {
                                const int otherSample = tile.layerLinks[reverse + 3];
                                sampleX += (otherSample % kRasterPerCell - sample % kRasterPerCell) * 0.5;
                                sampleZ += (otherSample / kRasterPerCell - sample / kRasterPerCell) * 0.5;
                                break;
                            }
                        }
                    }
                    if (link >= kLinkPortalTileSlots)
                    {
                        Fail("tile " + std::to_string(tile.tileY) + "_" + std::to_string(tile.tileX) + " has more links than portal keys hold");
                    }
                    GraphPortal portal{};
                    portal.key = kLinkPortalBase + tileIndex * kLinkPortalTileSlots + link;
                    portal.leafA = sourceLeaf;
                    portal.leafB = targetLeaf;
                    portal.sideA = -1;
                    portal.sideB = -1;
                    portal.worldX = tile.originZ + sampleZ * kRasterStep;
                    portal.worldY = tile.originX + sampleX * kRasterStep;
                    portal.direction = direction;
                    const int portalIndex = static_cast<int>(portals_.size());
                    portals_.push_back(portal);
                    lists[sourceLeaf].push_back({portalIndex, kLinkPortalSide});
                    lists[targetLeaf].push_back({portalIndex, kLinkPortalSide});
                }
            }
        }
        if (missing > 0)
        {
            std::cout << "Warning: " << missing << " links name a node that is not a leaf\n";
        }
    }

    // The slot of a portal on a ground triangle leaf, as the runtime numbers it: the side plus one, or for a link,
    // kSteepLinkSlotBase plus the place among the cell's link records of the triangle's own record of it.
    int PortalSlot(int leafIndex, int portalIndex) const
    {
        for (std::size_t entry = leafPortalStart_[leafIndex]; entry < leafPortalStart_[leafIndex + 1]; ++entry)
        {
            const LeafPortal& listed = leafPortals_[entry];
            if (listed.portal != portalIndex)
            {
                continue;
            }
            if (listed.side != kLinkPortalSide)
            {
                return listed.side + 1;
            }
            // A link to the ground is owned by its piece's record; the triangle's own record names the piece back.
            const GraphPortal& portal = portals_[portalIndex];
            const GraphLeaf& ground = leaves_[leafIndex];
            const GraphLeaf& piece = leaves_[portal.leafA];
            const GraphTileView& view = views_[ground.tile];
            const std::int32_t record = view.layerCell[ground.leafZ * kCellsPerAxis + ground.leafX];
            if (record >= 0 && portal.leafB == leafIndex)
            {
                const std::vector<std::uint8_t>& cells = view.tile->layerCells;
                const std::size_t base = static_cast<std::size_t>(record);
                const std::uint32_t firstLink = cells[base + 5] | cells[base + 6] << 8 | cells[base + 7] << 16;
                const int linkCount = ReadU16(cells, base + 8);
                for (int index = 0; index < linkCount; ++index)
                {
                    const std::size_t offset = static_cast<std::size_t>(firstLink + static_cast<std::uint32_t>(index)) * kLayerLinkBytes;
                    const int packed = ReadU16(view.tile->layerLinks, offset + 1);
                    if (view.tile->layerLinks[offset] == ground.type && (packed & 7) == kLinkReverse[portal.direction]
                        && packed >> 3 == piece.node)
                    {
                        return kSteepLinkSlotBase + index;
                    }
                }
            }
            Fail("a link portal of a steep triangle has no record of its own");
        }
        return -1;
    }

    // Whether a move across a leaf from one of its portals to another is allowed: the steep rule's answer, unless a steep
    // exception overrides it.
    bool IsMovePermitted(int leafIndex, int fromPortal, int toPortal, bool rule) const
    {
        const auto found = steepOverrides_.find(leafIndex);
        if (found == steepOverrides_.end())
        {
            return rule;
        }
        const auto pair = found->second.find(PortalSlot(leafIndex, fromPortal) * 256 + PortalSlot(leafIndex, toPortal));
        return pair == found->second.end() ? rule : pair->second;
    }

    // Load the steep exceptions into per-leaf overrides, checking that each names a steep triangle and two of its portals, and
    // encode each tile's steepExceptions field: a uint16 count of triangles, then per triangle in ID order a uint16 triangle ID
    // and a uint16 byte offset of its pairs in the field; at that offset a uint8 pair count, then per pair a uint8 from slot
    // plus 128 when the pair is walkable, and a uint8 to slot.
    void ApplySteepExceptions()
    {
        std::map<int, std::map<int, const std::vector<SteepPair>*>> byTile; // Tile slot: pairs by triangle.
        std::size_t pairCount = 0;
        for (const auto& [leafKey, pairs] : steepExceptions_)
        {
            const int tileIndex = static_cast<int>(leafKey / kTriangleSlotCount);
            const int triangle = static_cast<int>(leafKey % kTriangleSlotCount);
            const int slot = tileSlots_[tileIndex];
            const int leafIndex = slot < 0 ? -1 : views_[slot].leafIndex[triangle];
            if (leafIndex < 0 || !leaves_[leafIndex].steep || leaves_[leafIndex].size != 1)
            {
                Fail("a steep exception names no steep fine triangle: tile " + std::to_string(tileIndex / 64) + "_"
                    + std::to_string(tileIndex % 64) + " triangle " + std::to_string(triangle) + "; regenerate the exceptions");
            }
            std::unordered_set<int> slots;
            for (std::size_t entry = leafPortalStart_[leafIndex]; entry < leafPortalStart_[leafIndex + 1]; ++entry)
            {
                slots.insert(PortalSlot(leafIndex, leafPortals_[entry].portal));
            }
            std::unordered_map<int, bool>& overrides = steepOverrides_[leafIndex];
            for (const SteepPair& pair : pairs)
            {
                if (!slots.count(pair.from) || !slots.count(pair.to))
                {
                    Fail("a steep exception names a portal its triangle lacks: tile " + std::to_string(tileIndex / 64) + "_"
                        + std::to_string(tileIndex % 64) + " triangle " + std::to_string(triangle) + "; regenerate the exceptions");
                }
                overrides[pair.from * 256 + pair.to] = pair.allowed;
            }
            byTile[slot][triangle] = &pairs;
            pairCount += pairs.size();
        }

        std::size_t byteCount = 0;
        for (const auto& [slot, triangles] : byTile)
        {
            std::vector<std::uint8_t>& bytes = views_[slot].tile->steepExceptions;
            bytes.clear();
            const auto put16 = [&](std::size_t offset, std::size_t value)
            {
                if (value > 0xFFFF)
                {
                    Fail("a tile's steep exceptions exceed 64 KiB");
                }
                bytes[offset] = static_cast<std::uint8_t>(value & 0xFF);
                bytes[offset + 1] = static_cast<std::uint8_t>(value >> 8);
            };
            bytes.assign(2 + triangles.size() * 4, 0);
            put16(0, triangles.size());
            std::size_t index = 0;
            for (const auto& [triangle, pairs] : triangles)
            {
                put16(2 + index * 4, static_cast<std::size_t>(triangle));
                put16(2 + index * 4 + 2, bytes.size());
                bytes.push_back(static_cast<std::uint8_t>(pairs->size()));
                for (const SteepPair& pair : *pairs)
                {
                    bytes.push_back(static_cast<std::uint8_t>(pair.from + (pair.allowed ? 128 : 0)));
                    bytes.push_back(static_cast<std::uint8_t>(pair.to));
                }
                ++index;
            }
            byteCount += bytes.size();
        }
        std::cout << "Steep exceptions: " << pairCount << " portal pairs on " << steepExceptions_.size() << " triangles, "
            << byteCount << " bytes\n";
    }

    // List the portals of a cluster's leaves in order.
    void CollectClusterPortals(int cluster, std::vector<int>& local) const
    {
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
    }

    static int LocalIndex(const std::vector<int>& local, int portal)
    {
        return static_cast<int>(std::lower_bound(local.begin(), local.end(), portal) - local.begin());
    }

    // Search portal-to-portal inside one cluster from a source portal, stopping beyond a cost limit.
    // A reverse search finds the cost of walking from each portal to the source. Moves through a leaf of another class than
    // moveClass count kOtherClassWeight times their length.
    // Distances are indexed by a portal's place in local, the cluster's portals in order.
    void SearchCluster(int cluster, const std::vector<int>& local, int source, bool reverse, double limit, int moveClass,
        std::vector<double>& distance) const
    {
        using QueueEntry = std::pair<double, int>;
        std::priority_queue<QueueEntry, std::vector<QueueEntry>, std::greater<QueueEntry>> queue;
        distance.assign(local.size(), std::numeric_limits<double>::infinity());
        source = LocalIndex(local, source);
        distance[source] = 0.0;
        queue.push({0.0, source});
        while (!queue.empty())
        {
            const auto [cost, current] = queue.top();
            queue.pop();
            if (cost > distance[current])
            {
                continue;
            }
            const int currentPortal = local[current];
            const GraphPortal& portal = portals_[currentPortal];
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
                    const bool rule = !leaf.steep || (reverse ? uphill >= 0 : uphill <= 0);
                    if (!(reverse ? IsMovePermitted(leafIndex, next.portal, currentPortal, rule) : IsMovePermitted(leafIndex, currentPortal, next.portal, rule)))
                    {
                        continue;
                    }
                    const double candidate = cost + std::sqrt(deltaX * deltaX + deltaY * deltaY)
                        * (leaf.moveClass == moveClass ? 1.0 : kOtherClassWeight);
                    if (candidate > limit)
                    {
                        continue;
                    }
                    const int reached = LocalIndex(local, next.portal);
                    if (candidate < distance[reached])
                    {
                        distance[reached] = candidate;
                        queue.push({candidate, reached});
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
            // Cluster borders are cell lines, so only a leaf's external side, or a link between cells, can lie on one.
            const bool link = portal.direction >= 0;
            const bool alongWorldX = link ? portal.direction % 2 == 1 : a.type == 0 || a.type == 2;
            const double along = alongWorldX ? portal.worldX : portal.worldY;
            const double perpendicular = alongWorldX ? portal.worldY : portal.worldX;
            groups[{std::min(a.cluster, b.cluster), std::max(a.cluster, b.cluster), std::llround(perpendicular * 100.0)}]
                .push_back({index, along, link ? kRasterStep / 2.0 : a.size * kGridStep});
        }

        // A border portal is represented by another one only when each can walk to the other inside both clusters with a
        // small detour. Any route crossing the border at the portal can then cross at the representative instead, so the
        // cluster graph keeps every connection of the full portal graph.
        std::vector<std::pair<const std::tuple<int, int, long long>, std::vector<BorderPortal>>*> runs;
        for (auto& entry : groups)
        {
            runs.push_back(&entry);
        }
        std::vector<std::vector<int>> entrances(runs.size()); // Each run's representatives, kept in run order.
        Progress progress("  Border runs", runs.size());
        ParallelFor(runs.size(), [&](std::size_t run)
        {
            const int clusters[2] = {std::get<0>(runs[run]->first), std::get<1>(runs[run]->first)};
            std::vector<BorderPortal>& list = runs[run]->second;
            std::sort(list.begin(), list.end(), [](const BorderPortal& p, const BorderPortal& q) { return p.along < q.along; });
            std::vector<int> locals[2];
            CollectClusterPortals(clusters[0], locals[0]);
            CollectClusterPortals(clusters[1], locals[1]);
            std::vector<double> distances[4];
            std::size_t representative = 0;
            const auto classIn = [&](int portal, int cluster)
            {
                const GraphLeaf& leaf = leaves_[portals_[portal].leafA];
                return (leaf.cluster == cluster ? leaf : leaves_[portals_[portal].leafB]).moveClass;
            };
            const auto startGroup = [&](std::size_t index)
            {
                representative = index;
                const double limit = kEntranceMaxSpan * kEntranceDetourFactor + kEntranceDetourAllowance;
                for (int search = 0; search < 4; ++search)
                {
                    SearchCluster(clusters[search / 2], locals[search / 2], list[index].portal, search % 2 == 1, limit,
                        classIn(list[index].portal, clusters[search / 2]), distances[search]);
                }
                entrances[run].push_back(list[index].portal);
            };
            startGroup(0);
            for (std::size_t index = 1; index < list.size(); ++index)
            {
                const BorderPortal& candidate = list[index];
                const BorderPortal& first = list[representative];
                const double gap = std::abs(candidate.along - first.along);
                const double limit = gap * kEntranceDetourFactor + kEntranceDetourAllowance;
                bool joins = (candidate.along + candidate.half) - (first.along - first.half) <= kEntranceMaxSpan
                    && classIn(candidate.portal, clusters[0]) == classIn(first.portal, clusters[0])
                    && classIn(candidate.portal, clusters[1]) == classIn(first.portal, clusters[1]);
                for (int search = 0; search < 4 && joins; ++search)
                {
                    joins = distances[search][LocalIndex(locals[search / 2], candidate.portal)] <= limit;
                }
                if (!joins)
                {
                    startGroup(index);
                }
            }
            progress.Advance();
        });
        std::size_t represented = 0;
        for (std::size_t run = 0; run < runs.size(); ++run)
        {
            represented += runs[run]->second.size() - entrances[run].size();
            for (const int portal : entrances[run])
            {
                clusterEntrances_[leaves_[portals_[portal].leafA].cluster].push_back(portal);
                clusterEntrances_[leaves_[portals_[portal].leafB].cluster].push_back(portal);
            }
        }
        progress.Finish();
        std::cout << "Entrances: " << represented << " border portals represented by another entrance\n";
    }

    static GraphEdge EncodeEdge(int cluster, int target, const MoveLengths& lengths)
    {
        GraphEdge edge{target, {}};
        for (int kind = 0; kind < kMoveClassCount; ++kind)
        {
            const double scaled = std::round(lengths[kind] * kGraphCostScale);
            if (scaled > kGraphMaxCost)
            {
                Fail(DescribeCluster(cluster) + " has an edge of " + FormatNumber(lengths[kind])
                    + " yd; the cluster graph format stores at most " + FormatNumber(kGraphMaxCost / kGraphCostScale)
                    + " yd per edge (kGraphMaxCost)");
            }
            edge.lengths[kind] = static_cast<std::uint16_t>(scaled);
        }
        if (edge.lengths[0] + edge.lengths[1] + edge.lengths[2] == 0)
        {
            edge.lengths[std::max_element(lengths.begin(), lengths.end()) - lengths.begin()] = 1;
        }
        return edge;
    }

    // The tile view holding a world position, or null off the compiled map.
    const GraphTileView* ViewAt(double worldX, double worldY) const
    {
        return View(static_cast<int>(std::floor(32.0 - worldY / kTileSize)), static_cast<int>(std::floor(32.0 - worldX / kTileSize)));
    }

    // Whether a cell's ground mask, if it has one, holds a sample.
    static bool GroundHolds(const GraphTileView& view, int cell, int sample)
    {
        if (view.openSides[cell] < 0)
        {
            return true;
        }
        const int cellX = cell % kCellsPerAxis;
        const int cellZ = cell / kCellsPerAxis;
        const int value = ReadU16(view.tile->cellMap, static_cast<std::size_t>((cellZ / 2 * kGroupsPerAxis + cellX / 2) * 2));
        const std::size_t extra = static_cast<std::size_t>(value - static_cast<int>(kCellMapFineBase)) * kGroupExtraBytes
            + static_cast<std::size_t>(cellZ % 2 * 2 + cellX % 2) * 2;
        const std::size_t mask = static_cast<std::size_t>(ReadU16(view.tile->groupExtras, extra) - 1) * kGroundMaskBytes;
        return (view.tile->groundMasks[mask + static_cast<std::size_t>(sample >> 3)] >> (sample & 7) & 1) != 0;
    }

    // Whether a layer piece holds a sample of its cell.
    static bool PieceHolds(const GraphTileView& view, const GraphLeaf& piece, int sample)
    {
        const CompiledTile& tile = *view.tile;
        const std::size_t record = static_cast<std::size_t>(view.layerCell[piece.cell]);
        const std::size_t index = static_cast<std::size_t>(ReadU16(tile.layerCells, record + 2) + piece.node - kLayerNodeBase);
        const int mask = ReadU16(tile.layerPieces, index * kLayerPieceBytes);
        return mask == 0
            || (tile.layerMasks[static_cast<std::size_t>(mask - 1) * kSampleMaskBytes + static_cast<std::size_t>(sample >> 3)] >> (sample & 7) & 1) != 0;
    }

    // Visit the raster samples a segment passes, in order, with positions in samples and the fractions from and to; stop and
    // return false when the visitor does. The visitor gets the sample and the side it was entered through, or -1 for the first.
    template <typename Visitor>
    static bool WalkSamples(double x, double z, double slopeX, double slopeZ, double from, double to, Visitor visit)
    {
        constexpr double kNever = std::numeric_limits<double>::infinity();
        x += from * slopeX;
        z += from * slopeZ;
        int sampleX = static_cast<int>(std::floor(x));
        int sampleZ = static_cast<int>(std::floor(z));
        double nextX = slopeX > 0 ? from + (sampleX + 1 - x) / slopeX : slopeX < 0 ? from + (sampleX - x) / slopeX : kNever;
        double nextZ = slopeZ > 0 ? from + (sampleZ + 1 - z) / slopeZ : slopeZ < 0 ? from + (sampleZ - z) / slopeZ : kNever;
        int side = -1;
        while (visit(sampleX, sampleZ, side))
        {
            if (nextX >= to && nextZ >= to)
            {
                return true;
            }
            if (nextX <= nextZ)
            {
                sampleX += slopeX > 0 ? 1 : -1;
                nextX += 1.0 / std::abs(slopeX);
                side = slopeX > 0 ? 0 : 2;
            }
            else
            {
                sampleZ += slopeZ > 0 ? 1 : -1;
                nextZ += 1.0 / std::abs(slopeZ);
                side = slopeZ > 0 ? 1 : 3;
            }
        }
        return false;
    }

    // Whether a straight segment on the ground is walkable, as the runtime's IsSegmentInteriorWalkable tests it, adding its length
    // in each movement class to lengths.
    bool IsGroundLineWalkable(double startX, double startY, double endX, double endY, MoveLengths& lengths) const
    {
        const double deltaX = endX - startX;
        const double deltaY = endY - startY;
        const double length = std::sqrt(deltaX * deltaX + deltaY * deltaY);
        if (length < kWalkProbe)
        {
            return true;
        }
        const double probeStep = kWalkProbe / length;
        const double slopeX = deltaY / kGridStep; // Grid steps along exported X over the whole segment.
        const double slopeZ = deltaX / kGridStep;
        double progress = 0.0;
        while (progress < 1.0 - probeStep)
        {
            const double probe = progress + probeStep;
            const GraphTileView* view = ViewAt(startX + probe * deltaX, startY + probe * deltaY);
            if (view == nullptr)
            {
                return false;
            }
            constexpr double kGridLast = kCellsPerAxis * 2 - 1e-6;
            const double originX = (startY - view->tile->originX) / kGridStep; // The segment's start in this tile's grid.
            const double originZ = (startX - view->tile->originZ) / kGridStep;
            const double gridX = std::clamp(originX + probe * slopeX, 0.0, kGridLast); // Neighboring grids leave a hair-wide gap at seams.
            const double gridZ = std::clamp(originZ + probe * slopeZ, 0.0, kGridLast);
            int level = 0;
            int leafX = 0;
            int leafZ = 0;
            int size = 1;
            AdaptiveCell(*view, static_cast<int>(gridX / 2), static_cast<int>(gridZ / 2), level, leafX, leafZ, size);

            // Leave the leaf's square at its near sides in the segment's direction.
            double exit = 1.0;
            if (slopeX != 0.0)
            {
                exit = std::min(exit, probe + ((slopeX > 0 ? leafX + size : leafX) * 2 - gridX) / slopeX);
            }
            if (slopeZ != 0.0)
            {
                exit = std::min(exit, probe + ((slopeZ > 0 ? leafZ + size : leafZ) * 2 - gridZ) / slopeZ);
            }
            exit = std::max(exit, probe);

            // Both diagonals split the square into its four triangles.
            const double offsetX = gridX - leafX * 2 - size;
            const double offsetZ = gridZ - leafZ * 2 - size;
            double cuts[4] = {progress, exit, exit, exit};
            int count = 1;
            const double crossings[2] = {
                slopeX != slopeZ ? probe + (offsetZ - offsetX) / (slopeX - slopeZ) : -1.0,
                slopeX != -slopeZ ? probe - (offsetX + offsetZ) / (slopeX + slopeZ) : -1.0,
            };
            for (const double crossing : {std::min(crossings[0], crossings[1]), std::max(crossings[0], crossings[1])})
            {
                if (crossing > progress + probeStep && crossing < exit - probeStep)
                {
                    cuts[count++] = crossing;
                }
            }
            cuts[count] = exit;
            for (int piece = 0; piece < count; ++piece)
            {
                const double middle = (cuts[piece] + cuts[piece + 1]) / 2.0 - probe;
                const double x = offsetX + middle * slopeX;
                const double z = offsetZ + middle * slopeZ;
                // Triangle types 0 to 3 lie toward +x, +z, -x and -z; a piece on a diagonal is checked against both triangles.
                const double tolerance = kDiagonalTolerance * size;
                const bool inside[4] = {x >= std::abs(z) - tolerance, z >= std::abs(x) - tolerance,
                    -x >= std::abs(z) - tolerance, -z >= std::abs(x) - tolerance};
                int moveClass = 0;
                for (int type = 0; type < 4; ++type)
                {
                    if (!inside[type])
                    {
                        continue;
                    }
                    const int index = view->leafIndex[type * kTrianglesPerType + leafZ * kCellsPerAxis + leafX];
                    if (index < 0)
                    {
                        return false;
                    }
                    const GraphLeaf& leaf = leaves_[index];
                    if (leaf.steep && leaf.gradientX * deltaY + leaf.gradientZ * deltaX > 0)
                    {
                        return false;
                    }
                    moveClass = leaf.moveClass;
                }
                lengths[moveClass] += (cuts[piece + 1] - cuts[piece]) * length;
            }

            const int cell = leafZ * kCellsPerAxis + leafX;
            if (level == 0 && view->openSides[cell] >= 0 && exit - progress > 2.0 * probeStep)
            {
                constexpr double kSamplesPerGridStep = kRasterPerCell / 2.0;
                if (!WalkSamples((originX - leafX * 2) * kSamplesPerGridStep, (originZ - leafZ * 2) * kSamplesPerGridStep,
                    slopeX * kSamplesPerGridStep, slopeZ * kSamplesPerGridStep, progress + probeStep, exit - probeStep, [&](int sampleX, int sampleZ, int)
                {
                    return sampleX < 0 || sampleX >= kRasterPerCell || sampleZ < 0 || sampleZ >= kRasterPerCell
                        || GroundHolds(*view, cell, sampleZ * kRasterPerCell + sampleX);
                }))
                {
                    return false;
                }
            }
            progress = exit;
        }
        return true;
    }

    // Whether a straight segment on the ground is walkable, as the runtime's IsSegmentWalkable tests it: a segment along a cell
    // line borders the leaves on both sides of it, so it is also checked slightly to each side. An edge priced by a line the
    // runtime refuses sends routes on whatever detour the runtime then finds.
    bool IsGroundSegmentWalkable(double startX, double startY, double endX, double endY, MoveLengths& lengths) const
    {
        if (!IsGroundLineWalkable(startX, startY, endX, endY, lengths))
        {
            return false;
        }
        const GraphTileView* view = ViewAt(startX, startY);
        if (view == nullptr)
        {
            return true;
        }
        const auto onCellLine = [](double fromOrigin)
        {
            constexpr double kCellSide = kGridStep * 2.0;
            return std::abs(fromOrigin - std::round(fromOrigin / kCellSide) * kCellSide) <= kBoundaryTolerance;
        };
        double offsetX = 0.0;
        double offsetY = 0.0;
        if (std::abs(endX - startX) <= kBoundaryTolerance)
        {
            offsetX = onCellLine(startX - view->tile->originZ) ? kBoundaryOffset : 0.0;
        }
        else if (std::abs(endY - startY) <= kBoundaryTolerance)
        {
            offsetY = onCellLine(startY - view->tile->originX) ? kBoundaryOffset : 0.0;
        }
        if (offsetX == 0.0 && offsetY == 0.0)
        {
            return true;
        }
        MoveLengths unused{}; // The segment itself is measured; its two sides are only checked.
        return IsGroundLineWalkable(startX + offsetX, startY + offsetY, endX + offsetX, endY + offsetY, unused)
            && IsGroundLineWalkable(startX - offsetX, startY - offsetY, endX - offsetX, endY - offsetY, unused);
    }

    // Whether a straight segment stays on layer pieces joined by links, as the runtime's IsLayerSegmentWalkable tests it.
    bool IsLayerSegmentWalkable(double startX, double startY, double endX, double endY, int startPiece, int endPiece) const
    {
        const double deltaX = endX - startX;
        const double deltaY = endY - startY;
        const double length = std::sqrt(deltaX * deltaX + deltaY * deltaY);
        if (length < kWalkProbe)
        {
            return startPiece == endPiece;
        }
        int current = startPiece;
        const CompiledTile& base = *views_[leaves_[startPiece].tile].tile;
        const double skip = std::min(0.5, kWalkProbe / length); // A link crossing on a seam can lie a hair inside the neighboring raster.
        const bool walkable = WalkSamples((startY - base.originX) / kRasterStep, (startX - base.originZ) / kRasterStep, deltaY / kRasterStep,
            deltaX / kRasterStep, skip, 1.0 - skip, [&](int sampleX, int sampleZ, int side)
        {
            // Samples continue across the start tile's edges.
            const int wrappedX = (sampleX % kRasterSide + kRasterSide) % kRasterSide;
            const int wrappedZ = (sampleZ % kRasterSide + kRasterSide) % kRasterSide;
            const int cell = wrappedZ / kRasterPerCell * kCellsPerAxis + wrappedX / kRasterPerCell;
            const int sample = wrappedZ % kRasterPerCell * kRasterPerCell + wrappedX % kRasterPerCell;
            const GraphLeaf& leaf = leaves_[current];
            const GraphTileView& view = views_[leaf.tile];
            const bool entersCell = side >= 0 && (side % 2 == 0 ? wrappedX % kRasterPerCell == (side == 0 ? 0 : kRasterPerCell - 1)
                : wrappedZ % kRasterPerCell == (side == 1 ? 0 : kRasterPerCell - 1));
            if (!entersCell)
            {
                return cell == leaf.cell && PieceHolds(view, leaf, sample);
            }

            const CompiledTile& tile = *view.tile;
            const std::size_t record = static_cast<std::size_t>(view.layerCell[leaf.cell]);
            const std::uint32_t firstLink = tile.layerCells[record + 5] | tile.layerCells[record + 6] << 8 | tile.layerCells[record + 7] << 16;
            const int linkCount = ReadU16(tile.layerCells, record + 8);
            int targetCell = 0;
            const GraphTileView* target = LinkTarget(view, leaf.cell, side + 1, targetCell);
            if (target == nullptr)
            {
                return false;
            }
            for (int index = 0; index < linkCount; ++index)
            {
                const std::size_t offset = static_cast<std::size_t>(firstLink + static_cast<std::uint32_t>(index)) * kLayerLinkBytes;
                const int packed = ReadU16(tile.layerLinks, offset + 1);
                if (tile.layerLinks[offset] != leaf.node || (packed & 7) != side + 1 || packed >> 3 < kLayerNodeBase)
                {
                    continue;
                }
                const int next = LeafOfNode(*target, targetCell, packed >> 3);
                if (next >= 0 && PieceHolds(*target, leaves_[next], sample))
                {
                    current = next;
                    return true;
                }
            }
            return false;
        });
        return walkable && current == endPiece;
    }

    // Whether a path can go straight between two of its points, adding its length in each movement class to lengths.
    bool IsPathSegmentWalkable(const PathPoint& from, const PathPoint& to, MoveLengths& lengths) const
    {
        if (from.outPiece < 0 && to.inPiece < 0)
        {
            return IsGroundSegmentWalkable(from.worldX, from.worldY, to.worldX, to.worldY, lengths);
        }
        if (from.outPiece < 0 || to.inPiece < 0
            || !IsLayerSegmentWalkable(from.worldX, from.worldY, to.worldX, to.worldY, from.outPiece, to.inPiece))
        {
            return false;
        }
        lengths[0] += std::hypot(to.worldX - from.worldX, to.worldY - from.worldY);
        return true;
    }

    // Where a route crosses a portal: its midpoint, or on a side of a masked cell, the nearest place to it that both cells' masks hold.
    std::pair<double, double> PortalCrossing(const GraphPortal& portal) const
    {
        const GraphLeaf& leaf = leaves_[portal.leafA];
        if (portal.direction >= 0 || leaf.size != 1)
        {
            return {portal.worldX, portal.worldY};
        }
        const GraphTileView& view = views_[leaf.tile];
        const double centerX = view.tile->originZ + (leaf.leafZ * 2 + 1) * kGridStep;
        const double centerY = view.tile->originX + (leaf.leafX * 2 + 1) * kGridStep;
        double alongX = portal.worldX - centerX; // Half of the portal: toward the corner on a half-diagonal, along the cell side otherwise.
        double alongY = portal.worldY - centerY;
        if (kNeighbors[leaf.type][portal.sideA][1] != 0 || kNeighbors[leaf.type][portal.sideA][2] != 0)
        {
            std::swap(alongX, alongY);
        }
        const double half = std::hypot(alongX, alongY);
        alongX /= half;
        alongY /= half;
        const auto holds = [&](double worldX, double worldY)
        {
            const GraphTileView* at = ViewAt(worldX, worldY);
            if (at == nullptr)
            {
                return true;
            }
            const int sampleX = std::clamp(static_cast<int>(std::floor((worldY - at->tile->originX) / kRasterStep)), 0, kRasterSide - 1);
            const int sampleZ = std::clamp(static_cast<int>(std::floor((worldX - at->tile->originZ) / kRasterStep)), 0, kRasterSide - 1);
            return GroundHolds(*at, sampleZ / kRasterPerCell * kCellsPerAxis + sampleX / kRasterPerCell,
                sampleZ % kRasterPerCell * kRasterPerCell + sampleX % kRasterPerCell);
        };
        for (double offset = 0.0; offset < half; offset += kRasterStep / 2.0)
        {
            for (const double signedOffset : {offset, -offset})
            {
                const double worldX = portal.worldX + signedOffset * alongX;
                const double worldY = portal.worldY + signedOffset * alongY;
                constexpr double kAcross = kRasterStep / 2.0;
                if (holds(worldX - alongY * kAcross, worldY + alongX * kAcross) && holds(worldX + alongY * kAcross, worldY - alongX * kAcross))
                {
                    return {worldX, worldY};
                }
            }
        }
        return {portal.worldX, portal.worldY};
    }

    // Shorten a path between two entrances as the runtime's SmoothPath shortens a route: replace points by a straight segment
    // where one is walkable and costs no more than the path it replaces. hops holds the stored lengths between its points.
    MoveLengths StraightenPath(std::vector<PathPoint>& points, std::vector<MoveLengths>& hops, const MoveLengths& weight) const
    {
        const auto cost = [&](const MoveLengths& lengths)
        {
            return lengths[0] * weight[0] + lengths[1] * weight[1] + lengths[2] * weight[2];
        };
        std::vector<double> before;
        std::vector<PathPoint> kept;
        std::vector<MoveLengths> keptHops;
        for (const bool exhaustive : {false, true})
        {
            const std::size_t count = points.size();
            before.assign(count, 0.0);
            for (std::size_t index = 1; index < count; ++index)
            {
                before[index] = before[index - 1] + cost(hops[index - 1]);
            }
            MoveLengths found{};
            const auto reaches = [&](std::size_t from, std::size_t to)
            {
                MoveLengths lengths{};
                if (!IsPathSegmentWalkable(points[from], points[to], lengths) || cost(lengths) > (before[to] - before[from]) * (1.0 + 1e-6) + 1e-6)
                {
                    return false;
                }
                found = lengths;
                return true;
            };
            kept.assign(1, points[0]);
            keptHops.clear();
            for (std::size_t index = 0; index + 1 < count;)
            {
                std::size_t reachable = index + 1;
                found = hops[index];
                if (exhaustive)
                {
                    for (std::size_t candidate = count - 1; candidate > index + 1; --candidate)
                    {
                        if (reaches(index, candidate))
                        {
                            reachable = candidate;
                            break;
                        }
                    }
                }
                else
                {
                    std::size_t jump = 2;
                    std::size_t blocked = 0;
                    while (reachable + 1 < count && blocked == 0)
                    {
                        const std::size_t candidate = std::min(count - 1, index + jump);
                        if (reaches(index, candidate))
                        {
                            reachable = candidate;
                            jump *= 2;
                        }
                        else
                        {
                            blocked = candidate;
                        }
                    }
                    while (blocked > reachable + 1)
                    {
                        const std::size_t middle = (reachable + blocked) / 2;
                        (reaches(index, middle) ? reachable : blocked) = middle;
                    }
                }
                index = reachable;
                kept.push_back(points[index]);
                keptHops.push_back(found);
            }
            points.swap(kept);
            hops.swap(keptHops);
        }
        MoveLengths total{};
        for (const MoveLengths& hop : hops)
        {
            for (int kind = 0; kind < kMoveClassCount; ++kind)
            {
                total[kind] += hop[kind];
            }
        }
        return total;
    }

    // Find the cheapest paths between a cluster's entrances where a yard in each class costs its weight, and add to kept, by
    // source times entrance count plus target, the class lengths of those that neither an edge already kept nor a route
    // through other entrances matches.
    void SearchEntranceEdges(const std::vector<int>& entrances, const std::vector<int>& local, const std::vector<std::size_t>& arcStart,
        const std::vector<GraphArc>& arcs, const std::vector<std::pair<double, double>>& crossings, const MoveLengths& weight,
        std::vector<std::vector<MoveLengths>>& kept) const
    {
        using QueueEntry = std::pair<double, int>;
        const std::size_t count = entrances.size();
        const auto toLocal = [&](int portal)
        {
            return LocalIndex(local, portal);
        };
        std::vector<double> costs(count * count, std::numeric_limits<double>::infinity());
        std::vector<MoveLengths> paths(count * count);
        std::vector<double> distance;
        std::vector<std::pair<int, std::size_t>> parents(local.size()); // The portal and arc each portal was reached by.
        std::vector<PathPoint> points;
        std::vector<MoveLengths> hops;
        std::vector<char> closed;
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
                for (std::size_t index = arcStart[current]; index < arcStart[current + 1]; ++index)
                {
                    const GraphArc& arc = arcs[index];
                    const double candidate = cost + arc.length * weight[arc.moveClass];
                    if (!closed[arc.target] && candidate < distance[arc.target])
                    {
                        distance[arc.target] = candidate;
                        parents[arc.target] = {current, index};
                        queue.push({candidate, arc.target});
                    }
                }
            }
            for (std::size_t target = 0; target < count; ++target)
            {
                const int reached = toLocal(entrances[target]);
                if (target == source || distance[reached] == std::numeric_limits<double>::infinity())
                {
                    continue;
                }
                // The search's path steps between portals; store what the runtime walks after it straightens the route.
                points.clear();
                hops.clear();
                int leavingPiece = -1;
                for (int node = reached; node != start; node = parents[node].first)
                {
                    const GraphArc& arc = arcs[parents[node].second];
                    const int piece = leaves_[arc.leaf].piece ? arc.leaf : -1;
                    points.push_back({crossings[node].first, crossings[node].second, piece, leavingPiece});
                    leavingPiece = piece;
                    MoveLengths hop{};
                    hop[arc.moveClass] = arc.length;
                    hops.push_back(hop);
                }
                points.push_back({crossings[start].first, crossings[start].second, -1, leavingPiece});
                std::reverse(points.begin(), points.end());
                std::reverse(hops.begin(), hops.end());
                const MoveLengths straight = StraightenPath(points, hops, weight);
                costs[source * count + target] = straight[0] * weight[0] + straight[1] * weight[1] + straight[2] * weight[2];
                paths[source * count + target] = straight;
            }
        }

        // Drop an edge when a route through another entrance of the cluster is nearly as cheap; the search then takes that
        // route instead, which keeps the graph's distances within the tolerance and removes most edges.
        for (std::size_t source = 0; source < count; ++source)
        {
            for (std::size_t target = 0; target < count; ++target)
            {
                const double direct = costs[source * count + target];
                if (direct == std::numeric_limits<double>::infinity())
                {
                    continue;
                }
                std::vector<MoveLengths>& variants = kept[source * count + target];
                const double limit = direct + kEdgePruneAllowance + kEdgePruneFactor * direct;
                if (std::any_of(variants.begin(), variants.end(), [&](const MoveLengths& variant)
                {
                    return variant[0] * weight[0] + variant[1] * weight[1] + variant[2] * weight[2] <= limit;
                }))
                {
                    continue;
                }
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
                    variants.push_back(paths[source * count + target]);
                }
            }
        }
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
            std::vector<GraphArc> arcs;
            try
            {
                for (std::size_t item = nextCluster++; item < clusters.size(); item = nextCluster++)
                {
                    progress.Advance();
                    const int cluster = clusters[item];
                    const std::vector<int>& entrances = clusterEntrances_.at(cluster);
                    std::vector<std::vector<GraphEdge>>& edges = clusterEdges_.at(cluster);
                    const std::size_t count = entrances.size();

                    CollectClusterPortals(cluster, local);
                    const auto toLocal = [&](int portal)
                    {
                        return LocalIndex(local, portal);
                    };

                    // A move enters a leaf of the cluster through one portal and leaves through a portal on another side.
                    arcStart.assign(local.size() + 1, 0);
                    arcs.clear();
                    std::array<bool, kMoveClassCount> present{};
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
                                const bool rule = !leaf.steep || leaf.gradientX * deltaY + leaf.gradientZ * deltaX <= 0;
                                if (!IsMovePermitted(leafIndex, local[from], next.portal, rule))
                                {
                                    continue;
                                }
                                arcs.push_back({toLocal(next.portal), leaf.moveClass, std::sqrt(deltaX * deltaX + deltaY * deltaY), leafIndex});
                                present[leaf.moveClass] = true;
                            }
                        }
                        arcStart[from + 1] = arcs.size();
                    }

                    // The weights of each class to search with: one set where a single class makes the weight irrelevant.
                    std::vector<MoveLengths> weights;
                    for (const double ratio : kRunSwimRatios)
                    {
                        for (const double penalty : kDeepPenalties)
                        {
                            const double swim = present[0] ? ratio : 1.0;
                            weights.push_back({1.0, swim, present[0] || present[1] ? swim * penalty : 1.0});
                            if (!present[2] || !(present[0] || present[1]))
                            {
                                break;
                            }
                        }
                        if (!present[0] || !(present[1] || present[2]))
                        {
                            break;
                        }
                    }

                    std::vector<std::pair<double, double>> crossings;
                    crossings.reserve(local.size());
                    for (const int portal : local)
                    {
                        crossings.push_back(PortalCrossing(portals_[portal]));
                    }
                    std::vector<std::vector<MoveLengths>> kept(count * count);
                    for (const MoveLengths& weight : weights)
                    {
                        SearchEntranceEdges(entrances, local, arcStart, arcs, crossings, weight, kept);
                    }
                    for (std::size_t source = 0; source < count; ++source)
                    {
                        for (std::size_t target = 0; target < count; ++target)
                        {
                            for (const MoveLengths& variant : kept[source * count + target])
                            {
                                edges[source].push_back(EncodeEdge(cluster, static_cast<int>(target), variant));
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
                    const int to = node(entrances[edge.target]);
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
        std::array<std::size_t, kGraphModeCount> clustersByMode{};
        std::array<std::size_t, kGraphModeCount> edgesByMode{};
        std::array<std::size_t, 1 << kMoveClassCount> edgesByClasses{};
        std::size_t variantEdges = 0;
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
                const auto& edges = clusterEdges_.at(cluster);
                std::array<bool, kMoveClassCount> used{};
                for (const std::vector<GraphEdge>& row : edges)
                {
                    for (std::size_t index = 0; index < row.size(); ++index)
                    {
                        int classes = 0;
                        for (int kind = 0; kind < kMoveClassCount; ++kind)
                        {
                            used[kind] = used[kind] || row[index].lengths[kind] > 0;
                            classes += row[index].lengths[kind] > 0 ? 1 << kind : 0;
                        }
                        ++edgesByClasses[classes];
                        variantEdges += index > 0 && row[index].target == row[index - 1].target ? 1 : 0;
                    }
                }
                const int mode = used[2] ? (used[0] || used[1] ? kGraphMixedDeep : kGraphDeep)
                    : used[1] ? (used[0] ? kGraphWalkSwim : kGraphSwim) : kGraphWalk;
                PutU16(bytes, static_cast<unsigned int>(entrances->second.size()) | static_cast<unsigned int>(mode) << kGraphModeShift);
                ++clustersByMode[mode];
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
                for (const std::vector<GraphEdge>& row : edges)
                {
                    PutU16(bytes, static_cast<unsigned int>(row.size()));
                    for (const GraphEdge& edge : row)
                    {
                        const std::uint32_t packed = static_cast<std::uint32_t>(edge.target)
                            + (static_cast<std::uint32_t>(edge.lengths[mode <= kGraphDeep ? mode : 0]) << kGraphTargetBits);
                        for (int shift = 0; shift < 24; shift += 8)
                        {
                            bytes.push_back(static_cast<std::uint8_t>((packed >> shift) & 0xFF));
                        }
                        for (int kind = 1; mode > kGraphDeep && kind < (mode == kGraphMixedDeep ? 3 : 2); ++kind)
                        {
                            PutU16(bytes, edge.lengths[kind]);
                        }
                    }
                    edgesByMode[mode] += row.size();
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
        if (edgesByMode[kGraphWalk] < edgeCount)
        {
            static const std::array<const char*, kGraphModeCount> modes = {"walked", "swum", "deep", "walked and swum", "mixed with deep"};
            for (int mode = 0; mode < kGraphModeCount; ++mode)
            {
                std::cout << "  Clusters " << modes[mode] << ": " << clustersByMode[mode] << ", " << edgesByMode[mode] << " edges\n";
            }
            std::cout << "  Edges by classes moved in:";
            for (std::size_t classes = 1; classes < edgesByClasses.size(); ++classes)
            {
                std::cout << ' ' << (classes & 1 ? "walk" : "") << (classes & 2 ? "swim" : "") << (classes & 4 ? "deep" : "") << ' '
                    << edgesByClasses[classes];
            }
            std::cout << "; " << variantEdges << " are further edges between the same entrances\n";
        }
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

// Print the walkable-surfaces prototype totals.
void PrintSurfaceSummary(const std::vector<CompiledTile>& tiles)
{
    TileSurfaces total;
    std::size_t tilesWithLayers = 0;
    for (const CompiledTile& tile : tiles)
    {
        const TileSurfaces& surfaces = tile.surfaces;
        total.touchedColumns += surfaces.touchedColumns;
        total.floors += surfaces.floors;
        total.elevatedFloors += surfaces.elevatedFloors;
        for (std::size_t bucket = 0; bucket < total.columnsByFloors.size(); ++bucket)
        {
            total.columnsByFloors[bucket] += surfaces.columnsByFloors[bucket];
        }
        if (surfaces.maximumFloors > total.maximumFloors)
        {
            total.maximumFloors = surfaces.maximumFloors;
            total.maximumWorldX = surfaces.maximumWorldX;
            total.maximumWorldY = surfaces.maximumWorldY;
        }
        total.layerLinks += surfaces.layerLinks;
        total.components += surfaces.components;
        total.elevatedComponents += surfaces.elevatedComponents;
        total.smallComponents += surfaces.smallComponents;
        total.blockedSamples += surfaces.blockedSamples;
        total.culledSamples += surfaces.culledSamples;
        total.dropPockets.insert(total.dropPockets.end(), surfaces.dropPockets.begin(), surfaces.dropPockets.end());
        tilesWithLayers += surfaces.maximumFloors > 1 ? 1 : 0;
    }
    std::cout << "Surfaces: " << total.floors << " walkable floors in " << total.touchedColumns << " touched columns; "
        << total.elevatedFloors << " away from terrain level; columns by floors:";
    for (std::size_t bucket = 0; bucket < total.columnsByFloors.size(); ++bucket)
    {
        std::cout << (bucket == 0 ? " " : ", ") << bucket << (bucket + 1 == total.columnsByFloors.size() ? "+ " : " ")
            << total.columnsByFloors[bucket];
    }
    std::cout << "\nSurfaces: at most " << total.maximumFloors << " floors in a column (near worldX " << FormatNumber(total.maximumWorldX)
        << ", worldY " << FormatNumber(total.maximumWorldY) << "); " << tilesWithLayers << " of " << tiles.size()
        << " tiles hold a column with more than one floor; " << total.layerLinks << " links between floor ranks; " << total.components
        << " components within tiles, " << total.elevatedComponents << " never at terrain level, " << total.smallComponents
        << " smaller than a cell; " << total.blockedSamples
        << " samples with no walkable floor at terrain level, " << total.culledSamples
        << " of them culled as ground no step-height path joins to open ground\n";
    std::size_t dropSamples = 0;
    std::size_t dropEntries = 0;
    for (const DropPocket& pocket : total.dropPockets)
    {
        dropSamples += pocket.samples;
        dropEntries += pocket.entries;
    }
    std::cout << "Surfaces: " << total.dropPockets.size() << " culled pockets within tiles a player could drop into, " << dropSamples
        << " samples, " << dropEntries << " of them below a drop; largest:\n";
    std::vector<DropPocket> largest = total.dropPockets;
    std::sort(largest.begin(), largest.end(), [](const DropPocket& a, const DropPocket& b) { return a.samples > b.samples; });
    for (std::size_t index = 0; index < std::min<std::size_t>(largest.size(), 15); ++index)
    {
        std::cout << "  " << largest[index].samples << " samples, " << largest[index].entries << " below a drop, near worldX "
            << FormatNumber(largest[index].worldX) << ", worldY " << FormatNumber(largest[index].worldY) << '\n';
    }

    TileSurfaces swim;
    for (const CompiledTile& tile : tiles)
    {
        const TileSurfaces& surfaces = tile.surfaces;
        swim.swimFloors += surfaces.swimFloors;
        swim.deepFloors += surfaces.deepFloors;
        swim.blockedSwimSamples += surfaces.blockedSwimSamples;
        swim.diveSamples += surfaces.diveSamples;
        swim.shorePairs += surfaces.shorePairs;
        swim.brokenShorePairs += surfaces.brokenShorePairs;
        swim.objectLandings += surfaces.objectLandings;
        swim.cutSwimSamples += surfaces.cutSwimSamples;
        swim.cutSeamPairs += surfaces.cutSeamPairs;
        swim.swimTriangles += surfaces.swimTriangles;
        swim.deepTriangles += surfaces.deepTriangles;
        swim.mixedTriangles += surfaces.mixedTriangles;
        swim.steepShoreTriangles += surfaces.steepShoreTriangles;
    }
    if (swim.swimFloors + swim.deepFloors + swim.blockedSwimSamples > 0)
    {
        std::cout << "Swim floors: " << swim.swimFloors << " swum, " << swim.deepFloors << " deep; " << swim.blockedSwimSamples
            << " samples of swum water blocked by collision, " << swim.diveSamples << " of them with room to dive under it; "
            << swim.objectLandings << " connections between water and floors of placed objects; " << swim.brokenShorePairs << " of "
            << swim.shorePairs << " shore sample pairs do not connect\n";
        for (const CompiledTile& tile : tiles)
        {
            if (tile.surfaces.brokenShorePairs > 0)
            {
                std::cout << "  Broken shore: " << tile.surfaces.brokenShorePairs << " pairs in tile " << tile.tileY << '_' << tile.tileX
                    << ", one near worldX " << FormatNumber(tile.surfaces.brokenWorldX) << ", worldY " << FormatNumber(tile.surfaces.brokenWorldY) << '\n';
            }
        }
    }

    if (swim.swimTriangles + swim.deepTriangles > 0)
    {
        std::cout << "Swim triangles: " << swim.swimTriangles << " swum, " << swim.deepTriangles << " deep; " << swim.mixedTriangles
            << " triangles on a shore, " << swim.steepShoreTriangles << " of them steep; " << swim.cutSwimSamples
            << " samples dropped where water ends above its neighbor, " << swim.cutSeamPairs << " such sample pairs left across tile seams\n";
    }

    std::size_t pieces = 0;
    std::size_t keptPieces = 0;
    std::size_t keptLinks = 0;
    std::size_t unreachableLinks = 0;
    std::size_t masked = 0;
    std::size_t carved = 0;
    std::size_t covered = 0;
    std::size_t coveredSteep = 0;
    std::size_t partlyCovered = 0;
    std::size_t split = 0;
    std::size_t minor = 0;
    std::size_t extended = 0;
    std::size_t layerCells = 0;
    std::size_t groundRecords = 0;
    std::size_t layerMaskRecords = 0;
    std::array<std::size_t, 8> bytes{};
    for (const CompiledTile& tile : tiles)
    {
        const TileSurfaces& surfaces = tile.surfaces;
        pieces += surfaces.pieces;
        keptPieces += surfaces.keptPieces;
        keptLinks += surfaces.keptLinks;
        unreachableLinks += surfaces.unreachableLinks;
        masked += surfaces.maskedCells;
        carved += surfaces.carvedTriangles;
        covered += surfaces.coveredTriangles;
        coveredSteep += surfaces.coveredSteepTriangles;
        partlyCovered += surfaces.partlyCoveredTriangles;
        split += surfaces.splitTriangles;
        minor += surfaces.minorSamples;
        extended += surfaces.extendedGroups;
        layerCells += surfaces.layerCells;
        groundRecords += surfaces.groundMaskRecords;
        layerMaskRecords += surfaces.layerMaskRecords;
        bytes[0] += tile.cellMap.size();
        bytes[1] += tile.fineTriangles.size();
        bytes[2] += tile.groupExtras.size();
        bytes[3] += tile.groundMasks.size();
        bytes[4] += tile.layerCells.size();
        bytes[5] += tile.layerPieces.size();
        bytes[6] += tile.layerMasks.size();
        bytes[7] += tile.layerLinks.size();
    }
    if (pieces == 0 && masked == 0)
    {
        return;
    }
    std::cout << "Surface format: " << masked << " masked cells (" << groundRecords << " distinct masks), " << carved
        << " triangles carved whole, " << split << " triangles split into pieces (" << minor << " samples outside the largest); "
        << keptPieces << " of " << pieces << " layer pieces reached from terrain level (" << layerMaskRecords
        << " distinct partial masks), " << keptLinks << " links (" << unreachableLinks
        << " floor connections within tiles dropped, their crossing outside the ground triangle), " << layerCells << " layer cells, " << extended << " extended groups\n";
    std::cout << "Steep triangles under floors of placed objects: " << covered << " coded walkable, " << coveredSteep
        << " kept steep under a steep or uneven floor, " << partlyCovered << " kept steep as only partly covered\n";
    const std::array<const char*, 8> names = {
        "cellMap", "fineTriangles", "groupExtras", "groundMasks", "layerCells", "layerPieces", "layerMasks", "layerLinks"};
    std::cout << "Surface format bytes:";
    for (std::size_t field = 0; field < names.size(); ++field)
    {
        std::cout << (field == 0 ? " " : ", ") << names[field] << ' ' << bytes[field];
    }
    std::cout << '\n';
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

// Load the liquid types for the liquid prototype, or return nothing when it is off.
std::unique_ptr<LiquidRules> LoadLiquids(const Options& options, const fs::path& mapDirectory)
{
    if (options.swimDepth == 0.0)
    {
        return nullptr;
    }
    return std::make_unique<LiquidRules>(LoadLiquidRules(VersionRootOfMap(mapDirectory), options.swimDepth));
}

// Print every liquid type the tiles use with its class, so a new or renamed type shows, and the area of each liquid class.
void PrintLiquidSummary(const std::vector<CompiledTile>& tiles, const LiquidRules& rules)
{
    static const std::array<const char*, kLiquidClassCount> names = {"shallow", "swum", "deep", "hazard"};
    TileLiquids total;
    std::size_t liquidTiles = 0;
    for (const CompiledTile& tile : tiles)
    {
        liquidTiles += tile.liquids.typeCells.empty() ? 0 : 1;
        for (const auto& [type, cells] : tile.liquids.typeCells)
        {
            total.typeCells[type] += cells;
        }
        for (int index = 0; index < kLiquidClassCount; ++index)
        {
            total.samples[index] += tile.liquids.samples[index];
        }
        total.noGroundSamples += tile.liquids.noGroundSamples;
    }
    std::cout << "Liquids: " << liquidTiles << " of " << tiles.size() << " tiles hold liquid; swim depth " << rules.swimDepth << " yd\n";
    for (const auto& [type, cells] : total.typeCells)
    {
        const LiquidType& row = rules.types.at(type);
        std::cout << "  Liquid type " << type << " \"" << row.name << "\": " << (row.hazard ? "hazard" : "water") << ", " << cells << " cells\n";
    }
    const auto area = [](std::size_t samples)
    {
        return std::llround(static_cast<double>(samples) * kRasterStep * kRasterStep);
    };
    for (int index = 0; index < kLiquidClassCount; ++index)
    {
        std::cout << "  Liquid area " << names[index] << ": " << area(total.samples[index]) << " square yards\n";
    }
    std::cout << "  Liquid area over absent terrain: " << area(total.noGroundSamples) << " square yards\n";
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
    const std::unique_ptr<LiquidRules> liquids = LoadLiquids(options, options.input.parent_path());
    std::vector<CompiledTile> tiles;
    tiles.push_back(CompileTile(options.input, obstacles.get(), liquids.get()));
    const bool surfaceRule = obstacles && obstacles->rule == "surfaces";
    if (surfaceRule)
    {
        FinishSurfaceTiles(tiles);
    }
    WriteLuaFile(options.output, options, tiles[0]);
    PrintTileReport(options, tiles[0], options.output);
    if (obstacles && obstacles->rule != "none" && !surfaceRule)
    {
        PrintObstacleSummary(tiles);
    }
    if (obstacles && obstacles->rule != "none")
    {
        PrintSnapReport(options, tiles);
    }
    if (obstacles && (surfaceRule || !obstacles->surfaceDirectory.empty()))
    {
        PrintSurfaceSummary(tiles);
    }
    if (liquids)
    {
        PrintLiquidSummary(tiles, *liquids);
    }
}

void CompileMap(const Options& options)
{
    static const std::regex filenamePattern(R"(^adt_([0-9]+)_([0-9]+)\.obj$)");
    const auto start = std::chrono::steady_clock::now();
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
    const std::unique_ptr<LiquidRules> liquids = LoadLiquids(options, options.mapInput);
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
                tiles[index] = CompileTile(inputs[index], obstacles.get(), liquids.get());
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
    PrintStageTimes();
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

    const bool surfaceRule = obstacles && obstacles->rule == "surfaces";
    if (surfaceRule)
    {
        // Ground sealed off across tile seams is found only once the tiles join: compile its tiles again, culling it.
        const std::vector<std::vector<std::int32_t>> unreached = FindUnreachedBorderGround(compiled);
        std::vector<std::size_t> again;
        std::size_t components = 0;
        for (std::size_t index = 0; index < compiled.size(); ++index)
        {
            if (!unreached[index].empty())
            {
                again.push_back(index);
                components += unreached[index].size();
            }
        }
        std::cout << "Surfaces: " << components << " ground components reach a tile border but no open ground; compiling "
            << again.size() << " tiles again to cull them\n";
        std::atomic<std::size_t> nextAgain{0};
        Progress againProgress("Culling sealed ground", again.size());
        const auto againWorker = [&]()
        {
            for (std::size_t item = nextAgain++; item < again.size(); item = nextAgain++)
            {
                const std::size_t index = again[item];
                try
                {
                    compiled[index] = CompileTile(compiled[index].source, obstacles.get(), liquids.get(), &unreached[index]);
                    againProgress.Advance();
                }
                catch (const std::exception& exception)
                {
                    errors[index] = compiled[index].source.string() + ": " + exception.what();
                }
            }
        };
        std::vector<std::thread> againThreads;
        for (unsigned int index = 0; index < threadCount; ++index)
        {
            againThreads.emplace_back(againWorker);
        }
        for (std::thread& thread : againThreads)
        {
            thread.join();
        }
        againProgress.Finish();
        PrintStageTimes();
        for (const std::string& error : errors)
        {
            if (!error.empty())
            {
                Fail(error);
            }
        }
        FinishSurfaceTiles(compiled);
    }
    if (obstacles && obstacles->rule != "none" && !surfaceRule)
    {
        PrintObstacleSummary(compiled);
    }
    if (obstacles && obstacles->rule != "none")
    {
        PrintSnapReport(options, compiled);
    }
    if (obstacles && (surfaceRule || !obstacles->surfaceDirectory.empty()))
    {
        PrintSurfaceSummary(compiled);
    }
    if (liquids)
    {
        PrintLiquidSummary(compiled, *liquids);
    }
    if (!options.noGraph)
    {
        const SteepExceptionMap steepExceptions;
        MapGraphBuilder(compiled, steepExceptions).Build();
    }
    WriteMapTiles(options, compiled);
    std::cout << "Compiled " << compiled.size() << " tiles in "
        << FormatDuration(std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count()) << '\n';
}

// Add the cluster graph and the steep exceptions to a map's tiles, as the map form wrote them with --no-graph.
void BuildMapGraph(const Options& options)
{
    const auto start = std::chrono::steady_clock::now();
    std::vector<fs::path> inputs;
    for (const fs::directory_entry& entry : fs::directory_iterator(options.graphInput))
    {
        if (entry.is_regular_file() && entry.path().extension() == ".lua")
        {
            inputs.push_back(entry.path());
        }
    }
    std::sort(inputs.begin(), inputs.end());
    if (inputs.empty())
    {
        Fail("no compiled tiles found in " + options.graphInput.string());
    }
    std::vector<CompiledTile> tiles(inputs.size());
    Progress reading("Reading tiles", inputs.size());
    ParallelFor(inputs.size(), [&](std::size_t index)
    {
        tiles[index] = ReadLuaFile(inputs[index], options);
        reading.Advance();
    });
    reading.Finish();
    const SteepExceptionMap steepExceptions = ReadSteepExceptions(options.steepExceptions);
    MapGraphBuilder(tiles, steepExceptions).Build();
    WriteMapTiles(options, tiles);
    std::cout << "Built the graph of " << tiles.size() << " tiles in "
        << FormatDuration(std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count()) << '\n';
}

} // namespace

int main(int argc, char** argv)
{
    try
    {
        const Options options = ParseArguments(argc, argv);
        if (!options.graphInput.empty())
        {
            BuildMapGraph(options);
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
