#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <charconv>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iomanip>
#include <iostream>
#include <iterator>
#include <limits>
#include <map>
#include <memory>
#include <mutex>
#include <numbers>
#include <numeric>
#include <optional>
#include <queue>
#include <random>
#include <set>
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

#ifdef _MSC_VER
#pragma warning(push)
#pragma warning(disable : 4559) // Its operator new adds __declspec(restrict) to the CRT's declaration, which is harmless.
#endif
#include <mimalloc-new-delete.h> // Every new and delete goes to mimalloc: its per-thread heaps reuse freed blocks without a lock.
#ifdef _MSC_VER
#pragma warning(pop)
#endif
#include <zlib.h>
#include <zstd.h>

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
const std::string kByteEncoding = "zlib-base64"; // How the tile files encode packed bytes; must match the library's TILE_ENCODING.NAME.

// Cell map: one uint16 per aligned 2-by-2 group of cells, row-major. Values below kCellMapFineBase name the merged leaf covering
// the group: its level, 1 to 7, plus kCellMapClassStep times its triangle code minus one, so water merges too; kCellMapEmpty marks a fine group whose sixteen triangles are all absent; a value from kCellMapFineBase up is
// kCellMapFineBase plus the index of the group's record in the fine triangle data.
constexpr int kGroupsPerAxis = kCellsPerAxis / 2;
constexpr int kGroupCount = kGroupsPerAxis * kGroupsPerAxis;
constexpr unsigned int kCellMapEmpty = 0;
constexpr unsigned int kCellMapClassStep = 8;
constexpr unsigned int kCellMapFineBase = 24;
constexpr int kFineRecordTriangles = 16; // Four cells of four triangles; triangle (cellZ % 2 * 2 + cellX % 2) * 4 + type.
constexpr int kFineRecordBytes = 4; // One byte per cell, 2 bits per triangle: type 0 in the lowest bits.

// Fine triangle codes, uint16 each. Codes 4 to 63 are reserved for later terrain classes.
constexpr std::uint8_t kTriangleAbsent = 0; // No source triangle, or a missing height.
constexpr std::uint8_t kTriangleWalkable = 1; // Present and not steep; water is this plus its movement class, with liquids.
constexpr int kMoveClassCount = 3; // Movement classes: 0 walking, 1 swimming and 2 swimming in deep water, where fatigue sets in.
constexpr std::uint8_t kMixedCellClass = 255; // The class of a cell whose triangles differ in theirs.
constexpr std::uint8_t kTriangleSteep = 4; // Steep ground, which a player only slides down; the compiler's own code, written as absent.

// Placed-object collision and player movement. The player's collision radius and height are read per version from the export's DB2 tables
// (ReadPlayerSize); the values below are not in client data. Sources are recorded in docs/PLAYER_MOVEMENT.md.
constexpr double kSwimDepth = 1.52; // Yards of water at which a player starts to swim; shallower water is walked through like dry ground.
constexpr double kRunSpeed = 7.0; // Yards per second of a player running without bonuses; the same in every version of the game.
constexpr double kSwimSpeed = 4.7222218513489; // Yards per second of a player swimming without bonuses; the same in every version of the game.
constexpr double kStepHeight = 1.15; // Yards a player walks up without jumping: between the highest rise walked in game (1.134) and the lowest blocked (1.169).
constexpr int kRasterPerCell = 16; // Raster samples per cell side: kGridStep / 8, about 0.26 yd.
constexpr int kRasterSide = kCellsPerAxis * kRasterPerCell; // Raster samples per tile side.
constexpr double kRasterStep = kTileSize / kRasterSide; // Yards between raster samples.
constexpr double kPlacementOffset = 17066.666666666666; // Placement PositionX and PositionZ are this minus terrain X and Z.
constexpr double kSnapSearchLimit = 512.0; // Yards searched for a present triangle when reporting the endpoint snap radius.
constexpr int kSnapBlockCells = 16; // Cells per side of the blocks the endpoint snap report skips while they hold no present triangle.
constexpr int kSnapWorstSites = 10; // Farthest carved triangles listed by the snap report.
const char* const kPlayerRaceFlags = "0x600000"; // ChrRaces.Flags bits set exactly on the playable races (see ReadPlayerSize).
constexpr unsigned long kPlayerRaceFlagMask = 0x600000;
constexpr double kCoveringFloorTolerance = 0.01; // Yards a floor must lie above the terrain to cover it, beyond height rounding.
constexpr double kWalkableSlopeDegrees = 50.0; // A player walks up slopes under this; terrain at or over it is coded steep.

// Walkable surfaces (docs/WORLD_FEATURES.md#step-1-walkable-surfaces): a column heightfield on the collision raster.
constexpr int kSurfaceFloorBuckets = 5; // Columns are counted by walkable floors: none, one, two, three, and more.
constexpr std::uint8_t kSpanWalkableTop = 1; // Terrain or a slope under kWalkableSlopeDegrees lies within step height of the top.
constexpr std::uint8_t kSpanBlockedTop = 2; // Collision within the player's radius reaches the band above the top.
constexpr std::uint8_t kSpanMarginTop = 4; // Collision within the clearance, or a ledge, lies beside the top.
constexpr std::uint8_t kSpanSwimTop = 8; // The top is the swim floor of WMO water over a floor of placed collision.
constexpr double kClearanceFactor = 2.0; // Player radii kept between a route and collision where there is room.
constexpr int kClearanceReach = 4; // Samples from floor with full clearance beyond which floor without it is kept.
constexpr int kClearanceDetour = 6; // Triangles and pieces the clearance may add to the way between two that connect without it.
constexpr std::uint8_t kSeedOpen = 1; // A component's seed bit: it holds the ground of a column without collision.
constexpr std::uint8_t kSeedFlight = 2; // A component's seed bit: it holds the floor under a flight master's flight point.
constexpr unsigned int kTaxiFactionFlags = 3; // TaxiNodes Flags bits of the Alliance and Horde flight masters.
constexpr double kFlightPointReach = 10.0; // Yards from a flight point within which the floor walked to it must have a node.
constexpr double kDockReach = 20.0; // Yards from a transport's stop within which the dock beside it must have a node.
constexpr double kDockBelow = 20.0; // Yards a dock may lie below the position of its vehicle; at zeppelins it is about 18.
constexpr double kDockAbove = 8.0; // Yards a dock may lie above it; at ships it is about 6.
constexpr int kDockIdBase = 1 << 24; // Added to the number of a transport's stop to tell its ID from those of TaxiNodes.
constexpr unsigned int kTaxiTeleportFlag = 1; // TaxiPathNode Flags bit of a point from which a transport jumps to the next.
constexpr double kTransportJump = 1000.0; // Yards; a transport jumps, not travels, between the ends of a route that lie farther apart.
constexpr std::uint8_t kComponentAny = 1; // A tile component's flags at the cull point: it has a floor,
constexpr std::uint8_t kComponentLevel = 2; // one at terrain level,
constexpr std::uint8_t kComponentOpen = 4; // the ground of a column without collision,
constexpr std::uint8_t kComponentBorder = 8; // and a floor on the tile's border.

// Surface records of the generated data: sample masks, layer cells, pieces and links.
constexpr int kCellSamples = kRasterPerCell * kRasterPerCell;
constexpr int kSampleMaskBytes = kCellSamples / 8; // Bit sampleX % 8 of byte sampleZ * 2 + sampleX / 8.
constexpr int kLayerNodeBase = kTriangleTypeCount; // A cell's nodes: ground triangles 0 to 3, then layer piece k as 4 + k.
constexpr int kGroundMaskBytes = kSampleMaskBytes + 1; // The mask, then the open sides of the cell's triangles.
constexpr int kGroupExtraBytes = 16;
constexpr int kLayerCellBytes = 10;
constexpr int kLayerPieceBytes = 2;
constexpr int kPieceClassShift = 14; // A piece's uint16 holds its mask number below this bit and its movement class from it.
constexpr std::uint32_t kPieceMaskLimit = (1u << kPieceClassShift) - 1; // Highest mask number a piece can name.
constexpr int kLayerLinkBytes = 4;
constexpr int kLinkGapBytes = 6;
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
constexpr unsigned int kWmoLiquidTileEmpty = 0xF; // Bits 0-3 of a WMO liquid tile with this value: the tile holds no liquid.

// Cluster graph tuning: these trade route quality against data size and search time.
constexpr double kEntranceMaxSpan = 60.0; // Yards of border represented by one entrance.
constexpr double kEntranceDetourFactor = 1.5; // Allowed walking cost between a border portal and its entrance, per yard apart.
constexpr double kEntranceDetourAllowance = 4.0; // Extra yards of walking allowed between a border portal and its entrance.
constexpr double kOtherClassWeight = 3.0; // Weight of crossing water to a land entrance, or land to a water one: about a fast mount's run-to-swim ratio.
constexpr double kEdgePruneAllowance = 1.0; // Yards by which a route through another entrance may exceed a dropped edge.
constexpr double kEdgePruneFactor = 0.01; // Fraction of a dropped edge's cost that such a route may also exceed it by.
// The segment walk mirrors the runtime's IsSegmentInteriorWalkable operation for operation, with its constants, so both decide
// a segment that grazes a sample line, a diagonal or a leaf boundary the same way.
constexpr double kRuntimeTileSize = 533.0 + 1.0 / 3.0; // The runtime's TILE_SIZE, one ulp off kTileSize.
constexpr double kRuntimeGridStep = kRuntimeTileSize / 256.0; // The runtime's TILE_GRID_STEP.
constexpr double kRuntimeGridLast = 256.0; // The runtime's TILE_GRID_LAST.
constexpr double kRuntimeRasterStep = kRuntimeTileSize / 2048.0; // The runtime's SURFACE.STEP.
constexpr int kCrossingOrder[] = {7, 8, 6, 9, 5, 10, 4, 11, 3, 12, 2, 13, 1, 14}; // Positions along a masked cell side tried for a crossing; EDGE_ORDER.
constexpr int kWalkLinkRadius = 1; // Samples around a step's end sample, along each axis, that a leaf walk may link straight to the end; WALK_LINK_RADIUS.
constexpr double kWalkProbe = 0.0001; // Yards past a leaf boundary at which a segment walk looks up the next leaf; PATH_SMOOTH_PROBE_STEP.
constexpr double kWalkTieTolerance = 0.000001; // PATH_SMOOTH_TIE_TOLERANCE.
constexpr double kWalkDiagonalBand = 2.0 * kWalkTieTolerance; // PATH_SMOOTH_DIAGONAL_BAND.
constexpr double kWalkCrossingTolerance = 0.000001; // PATH_SMOOTH_CROSSING_TOLERANCE.
constexpr double kWalkEdgeTolerance = 0.000001; // PATH_SMOOTH_EDGE_TOLERANCE.
constexpr double kWalkSeamTolerance = 0.000001; // PATH_SMOOTH_SEAM_TOLERANCE.
constexpr double kWalkParallelEpsilon = 0.000000000001; // PARALLEL_EPSILON.
constexpr double kBoundaryTolerance = 0.000001; // Yards within which a segment lies on a cell line; PATH_BOUNDARY_TOLERANCE.
constexpr double kBoundaryOffset = 0.005; // Yards to each side at which a segment on a cell line is also checked, as in the runtime.
constexpr int kReachabilityHubs = 16; // Largest strongly connected entrance groups whose reachability each entrance records.

// With liquids, an edge stores its length in each movement class, and the runtime takes the cheapest at the query's speeds. The
// compiler searches at these run-to-swim speed ratios, from aquatic form to a fast mount, and at these deep water penalties, and
// keeps an edge per length split that is needed to stay within the pruning tolerance at every one of them.
constexpr double kRunSwimRatios[] = {0.75, kRunSpeed / kSwimSpeed, 3.0};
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
constexpr unsigned int kGraphTieredFlag = 1u << 15; // Set where a cluster's entrances have an edge count per fall tier.
constexpr unsigned int kGraphMaxEntrances = 1u << kGraphTargetBits; // Entrances per cluster: target indices 0 to 511.
constexpr unsigned int kGraphMaxCost = (1u << (24 - kGraphTargetBits)) - 1; // 32,767 eighths: 4,095.875 yd.

// Cluster paths: the straightened path of every edge, in the order of the cluster graph (see docs/NAVMESH_COMPILER.md#cluster-paths).
constexpr int kPathUnitsPerSample = 64; // Stored path positions are in these fractions of a raster sample from the cluster's corner.
constexpr double kTieGridTolerance = 0.000001; // Path units within which a path point lies on that grid: its computed position's rounding.
constexpr unsigned int kPathPositionLimit = 1u << 15; // Positions are below this; bit 15 of each holds a flag.
constexpr unsigned int kPathMouthFlag = 1u << 15; // On a point's X: the start of a slide, whose landing is the next point.
constexpr unsigned int kPathSurfacesFlag = 1u << 15; // On a point's Z, or on a path's header: two surfaces follow.
constexpr unsigned int kPathMissingFlag = 1u << 14; // On a path's header: no path is stored, and the runtime searches the hop.
constexpr unsigned int kPathMaxPoints = kPathMissingFlag - 1; // Inner points a header can count.
constexpr int kPathPieceSlots = 64; // A stored surface is 1 + its cell in the cluster * this + its piece number; 0 is the ground.

// Landmarks: entrances whose travel times from and to every other entrance bound the time a search still needs (see
// docs/NAVMESH_COMPILER.md#landmark-times). Times are at the paces below, the runtime's defaults; the runtime must match.
constexpr double kLandmarkWalkPace = 1.0 / kRunSpeed; // Seconds per yard.
constexpr double kLandmarkSwimPace = 1.01 / kSwimSpeed; // With the runtime's TRAVEL.SWIM_PENALTY.
constexpr std::array<double, kMoveClassCount> kLandmarkPaces = {kLandmarkWalkPace, kLandmarkSwimPace, kLandmarkSwimPace * 4.0}; // By class; 4 is TRAVEL.DEEP_WATER_PENALTY.
constexpr std::size_t kLandmarkCount = 8; // Landmarks stored per map.
constexpr std::size_t kLandmarkCandidates = 32; // Entrances they are chosen from, a bit each in a 32-bit mask.
constexpr std::size_t kLandmarkSources = 40; // Origins of the training routes the candidates are judged on.
constexpr std::size_t kLandmarkRoutesPerSource = 3; // Two to anywhere, and one of the length below.
constexpr double kLandmarkShortRoute[] = {60.0, 900.0}; // Seconds a short training route takes, at least and at most.
constexpr int kLandmarkShortTries = 200; // Random destinations tried for it.
constexpr unsigned int kLandmarkSeed = 12345; // Fixed, so that a map always compiles to the same data.
constexpr std::size_t kLandmarkHeaderBytes = 4 + kClustersPerTile * 4;
constexpr unsigned int kLandmarkNoTime = 65535; // Stored where there is no way.

// Layer pieces are leaves too, keyed above every triangle leaf by tile, cell and node; links are portals, keyed above every
// triangle portal by the tile and index of the record held by their owner: the piece, or the lower-keyed of two pieces.
constexpr std::int64_t kPieceLeafBase = std::int64_t{1} << 28;
constexpr std::uint32_t kLinkPortalBase = 1u << 30;
constexpr int kLinkPortalSide = 3; // Side under which a leaf lists its link portals; no triangle side has it.
constexpr int kSlideOutSide = 4; // Side under which a leaf lists the slides that start on it.
constexpr int kSlideInSide = 5; // Side under which a leaf lists the slides that land on it.

// Slides: ways down steep ground, each traced from a gentle edge to the first gentle ground below (see docs/NAVMESH_COMPILER.md#slides).
constexpr int kFallTierCount = 4;
constexpr std::array<double, kFallTierCount> kFallTiers = {13.0, 30.0, 65.0, 82.0}; // Fall heights the graph is built for; a slide belongs to the first above its drop.
constexpr int kSlideBytes = 6;
constexpr int kSlideHeaderBytes = 32; // A uint16 per cluster: the index of its first slide.
constexpr double kSlideDropScale = 32.0; // Stored drops are in 1/32 yd, rounded up.
constexpr int kSlideMaxOffset = 255; // Most samples between a slide's mouth and its landing, along each axis.
constexpr std::uint32_t kSlidePortalBase = 1u << 31;
constexpr std::uint32_t kSlideTileSlots = 1u << 18; // Slide portal keys per tile: cluster * kSlideClusterSlots + index.
constexpr std::uint32_t kSlideClusterSlots = 1u << 14;
constexpr double kSlideStep = 0.05; // Yards between the points at which a slide is traced.
constexpr int kSlideStaleSteps = 80; // Steps without getting lower after which a slide counts as stuck.
constexpr int kSlideMaxSteps = 60000;
constexpr double kSlideLowerTolerance = 0.001; // Yards by which a step must get lower to count.
constexpr double kSlideStartInset = 0.01; // Yards past the edge at which a slide starts.
constexpr double kSlideMinDescent = 0.02; // Least downhill component, of a unit direction, for an edge to lead down.
constexpr std::array<double, 5> kSlideStarts = {0.0, -0.4, 0.4, -0.8, 0.8}; // Places along an edge a slide is traced from, in half edges from its middle.
constexpr double kSlideLandingSpread = 5.0; // Yards the landings of one edge may lie apart.
constexpr double kSlideMouthReach = 0.65; // Yards from the middle of an edge to the sample a slide starts from.
constexpr int kSlideLandingReach = 2; // Samples around the end of a slide searched for one to land on.
constexpr double kSlideDetourFactor = 1.25; // A slide is kept when every other way is longer than this times its length,
constexpr double kSlideDetourAllowance = 10.0; // plus this many yards.

// Neighbor type, cell X/Z offset, and doubled edge midpoint per triangle type and side (runtime FIND_PATH_NEIGHBORS).
constexpr int kNeighbors[kTriangleTypeCount][3][5] = {
    {{1, 0, 0, 3, 3}, {3, 0, 0, 3, 1}, {2, 1, 0, 4, 2}},
    {{0, 0, 0, 3, 3}, {2, 0, 0, 1, 3}, {3, 0, 1, 2, 4}},
    {{0, -1, 0, 0, 2}, {1, 0, 0, 1, 3}, {3, 0, 0, 1, 1}},
    {{1, 0, -1, 2, 0}, {0, 0, 0, 3, 1}, {2, 0, 0, 1, 1}},
};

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
    fs::path debug; // Where to write debug output: each tile's blocked bitmap, and in the tile form its floors.
    fs::path mapInput;
    fs::path mapOutput;
    int mapID = -1;
    std::string sourceProduct;
    std::string sourceBuild;
    bool report = false; // Whether to gather and print the statistics nothing in the data needs.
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

[[noreturn]] void Fail(const std::string& message)
{
    throw std::runtime_error(message);
}

bool IsFinite(double value)
{
    return std::isfinite(value);
}

std::string Usage()
{
    return
        "Usage:\n"
        "  navmesh_compile --map-input <map-dir> --map-output <data-map-dir> --map-id <id>\n"
        "                  --source-product <product> --source-build <build> [--debug <dir>] [--report]\n"
        "  navmesh_compile --input <tile.obj> --debug <dir> [--report]\n"
        "\n"
        "The map form compiles every adt_<Y>_<X>.obj in the directory with its search graph.\n"
        "Every tile records the source product and build it was compiled from.\n"
        "The tile form compiles one tile to inspect it: it prints its statistics and writes\n"
        "only debug output.\n"
        "--debug writes each tile's terrain-level blocked bitmap, and in the tile form also\n"
        "an OBJ of its walkable floors and a floor dump.\n"
        "--report also gathers the statistics nothing in the data needs, at the cost of compile\n"
        "time: the culled pockets a player could drop into, and in the map form the endpoint\n"
        "snap report.\n"
        "The player's collision size and the liquid types are read from the DB2 CSVs at the\n"
        "version root, two folders above the map directory.\n";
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
        if (argument == "--report")
        {
            options.report = true;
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
            else if (argument == "--debug")
            {
                options.debug = value;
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

    const bool tileMode = !options.input.empty();
    const bool mapMode = !options.mapInput.empty();
    if (tileMode == mapMode
        || (tileMode && (options.debug.empty() || !options.mapOutput.empty()))
        || (!tileMode && (options.mapOutput.empty() || options.mapID < 0 || options.sourceProduct.empty() || options.sourceBuild.empty())))
    {
        Fail("use either the map or the tile form, with all of its arguments\n" + Usage());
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

constexpr std::string_view kBase64Digits = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

// Read a field that WriteByteString wrote, quotes included, or return nothing when it is corrupt.
std::optional<std::vector<std::uint8_t>> DecodeByteString(std::string_view value)
{
    static const std::array<int, 256> digitValues = []
    {
        std::array<int, 256> values;
        values.fill(-1);
        for (std::size_t digit = 0; digit < kBase64Digits.size(); ++digit)
        {
            values[static_cast<unsigned char>(kBase64Digits[digit])] = static_cast<int>(digit);
        }
        return values;
    }();
    if (value.size() < 2 || value.front() != '"' || value.back() != '"' || value.size() % 4 != 2)
    {
        return std::nullopt;
    }
    value = value.substr(1, value.size() - 2);
    for (int padding = 0; padding < 2 && !value.empty() && value.back() == '='; ++padding)
    {
        value.remove_suffix(1);
    }
    std::vector<std::uint8_t> compressed;
    compressed.reserve(value.size() * 3 / 4);
    std::uint32_t bits = 0;
    int bitCount = 0;
    for (const char character : value)
    {
        const int digit = digitValues[static_cast<unsigned char>(character)];
        if (digit < 0)
        {
            return std::nullopt;
        }
        bits = (bits << 6 | static_cast<std::uint32_t>(digit)) & 0xFFFFFF;
        bitCount += 6;
        if (bitCount >= 8)
        {
            bitCount -= 8;
            compressed.push_back(static_cast<std::uint8_t>(bits >> bitCount & 0xFF));
        }
    }
    // Deflate expands at most about 1,032 times, so a larger buffer cannot help beyond that.
    for (std::size_t capacity = compressed.size() * 4 + 64; capacity / 2200 <= compressed.size(); capacity *= 2)
    {
        std::vector<std::uint8_t> bytes(capacity);
        uLongf size = static_cast<uLongf>(capacity);
        const int status = uncompress(bytes.data(), &size, compressed.data(), static_cast<uLong>(compressed.size()));
        if (status == Z_OK)
        {
            bytes.resize(size);
            return bytes;
        }
        if (status != Z_BUF_ERROR)
        {
            return std::nullopt;
        }
    }
    return std::nullopt;
}

// Write packed bytes as one Lua string literal: compressed in the zlib format, then encoded as Base64 so the file stays plain
// ASCII. The runtime undoes both with the client's C_EncodingUtil. The result is read back to prove it holds the same bytes.
void WriteByteString(std::string& output, const char* fieldName, const std::vector<std::uint8_t>& bytes)
{
    uLongf size = compressBound(static_cast<uLong>(bytes.size()));
    std::vector<std::uint8_t> compressed(size);
    if (compress2(compressed.data(), &size, bytes.data(), static_cast<uLong>(bytes.size()), Z_BEST_COMPRESSION) != Z_OK)
    {
        Fail(std::string("unable to compress the field ") + fieldName);
    }
    compressed.resize(size);

    std::string value = "\"";
    value.reserve((compressed.size() + 2) / 3 * 4 + 2);
    for (std::size_t offset = 0; offset < compressed.size(); offset += 3)
    {
        const std::size_t count = std::min<std::size_t>(3, compressed.size() - offset);
        std::uint32_t bits = 0;
        for (std::size_t i = 0; i < 3; ++i)
        {
            bits = bits << 8 | (i < count ? compressed[offset + i] : 0U);
        }
        for (std::size_t digit = 0; digit < 4; ++digit)
        {
            value += digit <= count ? kBase64Digits[bits >> (18 - 6 * digit) & 63] : '=';
        }
    }
    value += '"';
    if (DecodeByteString(value) != bytes)
    {
        Fail(std::string("the compressed field ") + fieldName + " does not decode to its bytes");
    }
    output.append("    ").append(fieldName).append(" = ").append(value).append(",\n");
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
    const std::vector<bool>& fineCells,
    const std::vector<std::uint8_t>& heightBytes,
    double heightMinimum,
    double heightScale,
    const std::vector<std::uint8_t>& cellClasses)
{
    const std::array<FaceShape, kTriangleTypeCount> patterns = {{
        {{{1, 1}, {2, 0}, {2, 2}}},
        {{{0, 2}, {1, 1}, {2, 2}}},
        {{{0, 0}, {0, 2}, {1, 1}}},
        {{{0, 0}, {1, 1}, {2, 0}}},
    }};
    const double maxGradientSquared = std::pow(std::tan(kWalkableSlopeDegrees * (std::numbers::pi / 180.0)), 2) * kAdaptiveSlopeMargin;
    std::array<std::vector<bool>, kAdaptiveMaxLevel + 1> flat;

    // A cell with surface data or a carved triangle never merges, so merged leaves stay entirely free.
    const auto blockIsFlat = [&](int cellX, int cellZ, int size)
    {
        if (size == 1 && fineCells[cellZ * kCellsPerAxis + cellX])
        {
            return false;
        }
        // Water is flat whatever its bed: a block of it merges when its terrain is all there.
        const std::uint8_t kind = cellClasses[cellZ * kCellsPerAxis + cellX];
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
            if (!IsFinite(gradientX) || !IsFinite(gradientZ) || gradientX * gradientX + gradientZ * gradientZ >= maxGradientSquared)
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
    kStageCache,
    kStageCount,
};
constexpr std::array<const char*, kStageCount> kStageNames = {
    "read", "topology", "liquids", "spans", "blocked floors", "connected floors", "culling", "encoding", "cache"};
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
// Placed-object collision.
//
// Every collision mesh placed by the map's placement CSVs is transformed into the exported terrain frame (X, height, Z).
// BuildSurfaces then rasterizes the meshes that reach a tile.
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

// Parse a position column: three numbers separated by commas.
std::array<double, 3> ParseCsvPosition(const CsvTable& table, const std::vector<std::string>& row, std::size_t column)
{
    std::array<double, 3> position{};
    std::size_t start = 0;
    for (std::size_t axis = 0; axis < 3; ++axis)
    {
        const std::size_t end = axis < 2 ? row[column].find(',', start) : row[column].size();
        if (end == std::string::npos)
        {
            Fail("invalid position \"" + row[column] + "\" in " + table.path.string());
        }
        position[axis] = std::stod(row[column].substr(start, end - start));
        start = end + 1;
    }
    return position;
}

/// A flight master's flight point, which seeds reachability, or a transport's stop, which does not.
struct FlightSeed
{
    bool dock = false; // Whether it is a transport's stop.
    int id = 0;
    std::string name;
    double worldX = 0.0;
    double worldY = 0.0;
    double height = 0.0;
    int tileY = 0;
    int tileX = 0;
};

// Read the flight points of a map's Alliance and Horde flight masters from TaxiNodes. Nodes without either faction bit are
// transport markers, quest-path waypoints and unused nodes, some of them on unreachable ground.
std::vector<FlightSeed> ReadFlightSeeds(const fs::path& versionRoot, int mapID)
{
    const fs::path path = versionRoot / "TaxiNodes-enUS.csv";
    std::vector<FlightSeed> seeds;
    if (!fs::exists(path))
    {
        return seeds;
    }
    const CsvTable table = ReadCsv(path);
    const std::size_t idColumn = table.Column("ID");
    const std::size_t nameColumn = table.Column("Name_lang");
    const std::size_t positionColumn = table.Column("Pos");
    const std::size_t mapColumn = table.Column("ContinentID");
    const std::size_t flagsColumn = table.Column("Flags");
    for (const std::vector<std::string>& row : table.rows)
    {
        if (static_cast<int>(ParseCsvNumber(table, row, mapColumn)) != mapID
            || (static_cast<unsigned int>(ParseCsvNumber(table, row, flagsColumn)) & kTaxiFactionFlags) == 0)
        {
            continue;
        }
        const std::array<double, 3> position = ParseCsvPosition(table, row, positionColumn);
        FlightSeed seed;
        seed.id = static_cast<int>(ParseCsvNumber(table, row, idColumn));
        seed.name = row[nameColumn];
        seed.worldX = position[0];
        seed.worldY = position[1];
        seed.height = position[2];
        seed.tileY = static_cast<int>(std::floor(32.0 - seed.worldY / kTileSize));
        seed.tileX = static_cast<int>(std::floor(32.0 - seed.worldX / kTileSize));
        seeds.push_back(seed);
    }
    return seeds;
}

/// A flight from one flight point of a map to another.
struct Flight
{
    int from = 0; // TaxiNodes IDs.
    int to = 0;
    double yards = 0.0; // Length of the route through its points.
};

// Read the flights between a map's flight points from TaxiPath and TaxiPathNode, by the IDs of their ends. Of several between the
// same two flight points, the shortest stays.
std::vector<Flight> ReadFlights(const fs::path& versionRoot, const std::vector<FlightSeed>& seeds)
{
    const fs::path pathsFile = versionRoot / "TaxiPath-enUS.csv";
    const fs::path pointsFile = versionRoot / "TaxiPathNode-enUS.csv";
    if (seeds.empty() || !fs::exists(pathsFile) || !fs::exists(pointsFile))
    {
        return {};
    }
    const CsvTable points = ReadCsv(pointsFile);
    const std::size_t pathColumn = points.Column("PathID");
    const std::size_t indexColumn = points.Column("NodeIndex");
    const std::size_t positionColumn = points.Column("Loc");
    std::unordered_map<int, std::vector<std::pair<int, std::array<double, 3>>>> routes;
    for (const std::vector<std::string>& row : points.rows)
    {
        routes[static_cast<int>(ParseCsvNumber(points, row, pathColumn))].emplace_back(
            static_cast<int>(ParseCsvNumber(points, row, indexColumn)), ParseCsvPosition(points, row, positionColumn));
    }
    std::unordered_set<int> ids;
    for (const FlightSeed& seed : seeds)
    {
        ids.insert(seed.id);
    }

    const CsvTable paths = ReadCsv(pathsFile);
    const std::size_t idColumn = paths.Column("ID");
    const std::size_t fromColumn = paths.Column("FromTaxiNode");
    const std::size_t toColumn = paths.Column("ToTaxiNode");
    std::map<std::pair<int, int>, double> shortest;
    for (const std::vector<std::string>& row : paths.rows)
    {
        const int from = static_cast<int>(ParseCsvNumber(paths, row, fromColumn));
        const int to = static_cast<int>(ParseCsvNumber(paths, row, toColumn));
        if (from == to || !ids.contains(from) || !ids.contains(to))
        {
            continue;
        }
        const int id = static_cast<int>(ParseCsvNumber(paths, row, idColumn));
        std::vector<std::pair<int, std::array<double, 3>>>& route = routes[id];
        if (route.size() < 2)
        {
            Fail("flight path " + std::to_string(id) + " has no route in " + pointsFile.string());
        }
        std::sort(route.begin(), route.end());
        double yards = 0.0;
        for (std::size_t index = 1; index < route.size(); ++index)
        {
            const std::array<double, 3>& last = route[index - 1].second;
            const std::array<double, 3>& next = route[index].second;
            yards += std::hypot(next[0] - last[0], next[1] - last[1], next[2] - last[2]);
        }
        const auto [found, inserted] = shortest.try_emplace({from, to}, yards);
        found->second = std::min(found->second, yards);
    }
    std::vector<Flight> flights;
    for (const auto& [ends, yards] : shortest)
    {
        flights.push_back({ends.first, ends.second, yards});
    }
    return flights;
}

/// A stop of a boat, zeppelin or skyboat, which runs in a loop over its stops.
struct TransportStop
{
    int path = 0; // TaxiPath ID.
    int number = 0; // Place in the loop, from 1.
    int count = 0; // Stops of the loop.
    int mapID = 0;
    std::array<double, 3> position{}; // Of the vehicle: worldX, worldY and height.
    double delay = 0.0; // Seconds the vehicle waits here.
    double yards = 0.0; // Length of the way to the next stop.
};

// The length of the Catmull-Rom curve from b to c, which a and d shape.
double CurveLength(const std::array<double, 3>& a, const std::array<double, 3>& b, const std::array<double, 3>& c, const std::array<double, 3>& d)
{
    constexpr int kSteps = 100;
    double length = 0.0;
    std::array<double, 3> last = b;
    for (int step = 1; step <= kSteps; ++step)
    {
        const double t = static_cast<double>(step) / kSteps;
        std::array<double, 3> point{};
        for (std::size_t axis = 0; axis < 3; ++axis)
        {
            point[axis] = 0.5 * (2.0 * b[axis] + (c[axis] - a[axis]) * t + (2.0 * a[axis] - 5.0 * b[axis] + 4.0 * c[axis] - d[axis]) * t * t
                + (3.0 * b[axis] - a[axis] - 3.0 * c[axis] + d[axis]) * t * t * t);
        }
        length += std::hypot(point[0] - last[0], point[1] - last[1], point[2] - last[2]);
        last = point;
    }
    return length;
}

// Read the stops of every transport of the build from TaxiPathNode: the points with a delay, on the paths with two or more. The first
// and last points of a path, and the two on either side of a map change, only shape the curve (see docs/WORLD_FEATURES.md#transport-links).
std::vector<TransportStop> ReadTransportStops(const fs::path& versionRoot)
{
    struct Point
    {
        int index = 0;
        int mapID = 0;
        unsigned int flags = 0;
        double delay = 0.0;
        std::array<double, 3> position{};
    };
    const fs::path pointsFile = versionRoot / "TaxiPathNode-enUS.csv";
    if (!fs::exists(pointsFile))
    {
        return {};
    }
    const CsvTable table = ReadCsv(pointsFile);
    const std::size_t pathColumn = table.Column("PathID");
    const std::size_t indexColumn = table.Column("NodeIndex");
    const std::size_t mapColumn = table.Column("ContinentID");
    const std::size_t flagsColumn = table.Column("Flags");
    const std::size_t delayColumn = table.Column("Delay");
    const std::size_t positionColumn = table.Column("Loc");
    std::map<int, std::vector<Point>> paths;
    for (const std::vector<std::string>& row : table.rows)
    {
        paths[static_cast<int>(ParseCsvNumber(table, row, pathColumn))].push_back({static_cast<int>(ParseCsvNumber(table, row, indexColumn)),
            static_cast<int>(ParseCsvNumber(table, row, mapColumn)), static_cast<unsigned int>(ParseCsvNumber(table, row, flagsColumn)),
            ParseCsvNumber(table, row, delayColumn), ParseCsvPosition(table, row, positionColumn)});
    }

    std::vector<TransportStop> stops;
    for (auto& [path, points] : paths)
    {
        if (std::count_if(points.begin(), points.end(), [](const Point& point) { return point.delay > 0.0; }) < 2)
        {
            continue;
        }
        std::sort(points.begin(), points.end(), [](const Point& left, const Point& right) { return left.index < right.index; });
        std::vector<std::size_t> passed; // The points the vehicle passes, by index.
        for (std::size_t index = 1; index + 1 < points.size(); ++index)
        {
            if (points[index - 1].mapID == points[index].mapID && points[index].mapID == points[index + 1].mapID)
            {
                passed.push_back(index);
            }
        }
        // The length from each point passed to the next, around the loop.
        std::vector<double> lengths(passed.size(), 0.0);
        for (std::size_t place = 0; place < passed.size(); ++place)
        {
            const Point& from = points[passed[place]];
            const Point& to = points[passed[(place + 1) % passed.size()]];
            const double apart = std::hypot(to.position[0] - from.position[0], to.position[1] - from.position[1], to.position[2] - from.position[2]);
            if (from.mapID != to.mapID || (from.flags & kTaxiTeleportFlag) != 0 || (place + 1 == passed.size() && apart > kTransportJump))
            {
                continue;
            }
            lengths[place] = place + 1 == passed.size() ? apart
                : CurveLength(points[passed[place] - 1].position, from.position, to.position, points[passed[place + 1] + 1].position);
        }

        std::vector<TransportStop> loop;
        double before = 0.0; // Yards to the first stop, which end the way from the last.
        for (std::size_t place = 0; place < passed.size(); ++place)
        {
            const Point& point = points[passed[place]];
            if (point.delay > 0.0)
            {
                loop.push_back({path, 0, 0, point.mapID, point.position, point.delay, 0.0});
            }
            (loop.empty() ? before : loop.back().yards) += lengths[place];
        }
        if (loop.size() < 2)
        {
            Fail("transport path " + std::to_string(path) + " stops at a point it does not pass in " + pointsFile.string());
        }
        loop.back().yards += before;
        // A path may start and end at one stop, which then holds its delay in two parts.
        if (loop.back().mapID == loop.front().mapID && loop.back().yards < 1.0)
        {
            loop.front().delay += loop.back().delay;
            loop.pop_back();
        }
        for (std::size_t index = 0; index < loop.size() && loop.size() > 1; ++index)
        {
            loop[index].number = static_cast<int>(index) + 1;
            loop[index].count = static_cast<int>(loop.size());
            stops.push_back(loop[index]);
        }
    }
    return stops;
}

// The stops of transports on a map as places to walk to. Their IDs are kDockIdBase plus their index in stops.
std::vector<FlightSeed> DockSeeds(const std::vector<TransportStop>& stops, int mapID)
{
    std::vector<FlightSeed> seeds;
    for (std::size_t index = 0; index < stops.size(); ++index)
    {
        const TransportStop& stop = stops[index];
        if (stop.mapID != mapID)
        {
            continue;
        }
        FlightSeed seed;
        seed.dock = true;
        seed.id = kDockIdBase + static_cast<int>(index);
        seed.name = "stop " + std::to_string(stop.number) + " of transport " + std::to_string(stop.path);
        seed.worldX = stop.position[0];
        seed.worldY = stop.position[1];
        seed.height = stop.position[2];
        seed.tileY = static_cast<int>(std::floor(32.0 - seed.worldY / kTileSize));
        seed.tileX = static_cast<int>(std::floor(32.0 - seed.worldX / kTileSize));
        seeds.push_back(seed);
    }
    return seeds;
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

Mat3 MatInverse(const Mat3& m)
{
    const double determinant = m[0] * (m[4] * m[8] - m[5] * m[7]) - m[1] * (m[3] * m[8] - m[5] * m[6]) + m[2] * (m[3] * m[7] - m[4] * m[6]);
    if (std::abs(determinant) < 1e-12)
    {
        Fail("placement transform is not invertible");
    }
    const double scale = 1.0 / determinant;
    return {
        (m[4] * m[8] - m[5] * m[7]) * scale, (m[2] * m[7] - m[1] * m[8]) * scale, (m[1] * m[5] - m[2] * m[4]) * scale,
        (m[5] * m[6] - m[3] * m[8]) * scale, (m[0] * m[8] - m[2] * m[6]) * scale, (m[2] * m[3] - m[0] * m[5]) * scale,
        (m[3] * m[7] - m[4] * m[6]) * scale, (m[1] * m[6] - m[0] * m[7]) * scale, (m[0] * m[4] - m[1] * m[3]) * scale,
    };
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
    double minZ = 0.0;
    double maxZ = 0.0;
};

/// A placed WMO's liquid file, before it is read.
struct WmoLiquidFile
{
    fs::path path;
    Mat3 toTerrain{}; // Terrain = toTerrain * native point + offset.
    Vec3 offset{};
};

/// One liquid group of a placed WMO: a grid of square tiles in the WMO's native frame (see docs/EXPORTED_ASSETS.md#wmo-liquid-json-liquidjson).
struct PlacedLiquid
{
    Mat3 toTerrain{};
    Vec3 offset{};
    Mat3 toNative{}; // Inverse of toTerrain.
    double cornerX = 0.0;
    double cornerY = 0.0;
    double tileSize = 0.0;
    int tilesX = 0;
    int tilesY = 0;
    std::vector<float> heights; // (tilesX + 1) * (tilesY + 1) native Z values, row y.
    std::vector<std::uint8_t> wet; // tilesX * tilesY flags.
    long long type = 0; // LiquidType ID.
    bool hazard = false;
};

/// Every placed collision mesh of a map, bucketed by the tiles whose raster they can reach.
class ObstacleSet
{
public:
    PlayerSize player;
    fs::path debugDirectory; // Where to write debug output, if anywhere.
    bool debugFloors = false; // Whether the debug output includes the floor dump and OBJ.
    bool report = false; // Whether to gather the statistics nothing in the data needs.
    std::vector<PlacedInstance> instances;
    std::unordered_map<int, std::vector<std::uint32_t>> tileInstances; // tileY * 64 + tileX to instance indices.
    std::vector<WmoLiquidFile> liquidFiles; // Liquid files of the placed WMOs, read by LoadWmoLiquids.
    std::vector<PlacedLiquid> liquids;
    std::unordered_map<int, std::vector<std::uint32_t>> tileLiquids; // tileY * 64 + tileX to the liquid groups over its raster.

    void Load(const std::vector<fs::path>& placementFiles)
    {
        struct Pending
        {
            fs::path physics;
            Mat3 transform;
            Vec3 offset;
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
                        MatApply(kWorldToTerrain, location)});
                }
                else
                {
                    ++noCollision;
                }
                if (row[typeColumn] != "wmo")
                {
                    continue;
                }
                const fs::path liquid = withSuffix(model, ".liquid.json");
                if (fileExists(liquid))
                {
                    liquidFiles.push_back({liquid, MatMul(kWorldToTerrain, world), MatApply(kWorldToTerrain, location)});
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
                        MatApply(kWorldToTerrain, doodadLocation)});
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
            instance.minX = instance.minZ = std::numeric_limits<double>::infinity();
            instance.maxX = instance.maxZ = -std::numeric_limits<double>::infinity();
            for (const Vec3& vertex : mesh->vertices)
            {
                const Vec3 point = Place(instance, vertex);
                instance.minX = std::min(instance.minX, point.x);
                instance.maxX = std::max(instance.maxX, point.x);
                instance.minZ = std::min(instance.minZ, point.z);
                instance.maxZ = std::max(instance.maxZ, point.z);
            }
            triangles += mesh->faces.size();
            const auto index = static_cast<std::uint32_t>(instances.size());
            instances.push_back(instance);

            // A tile's raster reaches up to the clearance past its edge.
            const double reach = player.radius * kClearanceFactor + kRasterStep;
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
            << " without a collision mesh; " << liquidFiles.size() << " WMOs with liquid; " << expandedWMOs << " WMOs expanded into "
            << doodadRows << " doodads ("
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

// Load the player size and the placements.
std::unique_ptr<ObstacleSet> LoadObstacles(const Options& options, const fs::path& mapDirectory, const std::vector<fs::path>& placementFiles)
{
    auto obstacles = std::make_unique<ObstacleSet>();
    obstacles->debugDirectory = options.debug;
    obstacles->report = options.report;
    obstacles->player = ReadPlayerSize(VersionRootOfMap(mapDirectory));
    std::cout << "Step height " << kStepHeight << " yd, raster step " << kRasterStep << " yd\n";
    obstacles->Load(placementFiles);
    if (!options.debug.empty())
    {
        fs::create_directories(options.debug);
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

// Height range of the part of a triangle within a horizontal distance of a point; false when there is none. The height is linear
// over that part, so its extremes lie at corners within the distance, where edges cross the circle, or at the circle's own
// lowest and highest points on the triangle's plane.
bool CylinderHeightRange(const Vec3& a, const Vec3& b, const Vec3& c, double x, double z, double distance, double& low, double& high)
{
    low = std::numeric_limits<double>::infinity();
    high = -std::numeric_limits<double>::infinity();
    const auto add = [&](double height)
    {
        low = std::min(low, height);
        high = std::max(high, height);
    };
    const double squared = distance * distance;
    const std::array<const Vec3*, 3> corners = {&a, &b, &c};
    for (int side = 0; side < 3; ++side)
    {
        const Vec3& from = *corners[side];
        const Vec3& to = *corners[(side + 1) % 3];
        const double fromX = from.x - x;
        const double fromZ = from.z - z;
        const double deltaX = to.x - from.x;
        const double deltaZ = to.z - from.z;
        const double excess = fromX * fromX + fromZ * fromZ - squared;
        if (excess <= 0.0)
        {
            add(from.y);
        }
        const double lengthSquared = deltaX * deltaX + deltaZ * deltaZ;
        const double half = fromX * deltaX + fromZ * deltaZ;
        const double discriminant = half * half - lengthSquared * excess;
        if (lengthSquared <= 0.0 || discriminant < 0.0)
        {
            continue;
        }
        const double root = std::sqrt(discriminant);
        for (const double t : {(-half - root) / lengthSquared, (-half + root) / lengthSquared})
        {
            if (t >= 0.0 && t <= 1.0)
            {
                add(from.y + (to.y - from.y) * t);
            }
        }
    }
    const double abX = b.x - a.x;
    const double abZ = b.z - a.z;
    const double acX = c.x - a.x;
    const double acZ = c.z - a.z;
    const double area = abX * acZ - acX * abZ;
    if (area != 0.0)
    {
        const double slopeX = ((b.y - a.y) * acZ - (c.y - a.y) * abZ) / area;
        const double slopeZ = ((c.y - a.y) * abX - (b.y - a.y) * acX) / area;
        const double slope = std::sqrt(slopeX * slopeX + slopeZ * slopeZ);
        for (const double reach : {-distance, distance})
        {
            const double offsetX = x + (slope > 0.0 ? slopeX / slope * reach : 0.0) - a.x;
            const double offsetZ = z + (slope > 0.0 ? slopeZ / slope * reach : 0.0) - a.z;
            const double weightB = (offsetX * acZ - acX * offsetZ) / area;
            const double weightC = (abX * offsetZ - offsetX * abZ) / area;
            if (weightB >= 0.0 && weightC >= 0.0 && weightB + weightC <= 1.0)
            {
                add(a.y + slopeX * offsetX + slopeZ * offsetZ);
            }
        }
    }
    return low <= high;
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

//----------------------------------------------------------------------------------------------------------------------
// Walkable surfaces (docs/WORLD_FEATURES.md#step-1-walkable-surfaces).
//
// Terrain and every placed collision mesh are rasterized together into the columns of the raster. Each column holds
// the solid spans its meshes occupy, merged where they overlap; the terrain adds a span of zero thickness at the sample's
// ground. A span's top is a walkable floor when its surface is terrain or slopes under kWalkableSlopeDegrees, no collision
// within the player's radius reaches the band from step height to player height above it, and the next span up the column
// leaves the player's height of headroom. Floors of neighboring columns within step height of each other are connected.

/// A solid span of one raster column.
struct SurfaceSpan
{
    float bottom = 0.0f;
    float top = 0.0f; // Of everything merged into the span, steep parts too.
    float floor = 0.0f; // The highest walkable surface merged into the span, or minus infinity: where a player stands.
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

void ClearMaskBit(SampleMask& mask, int sample)
{
    mask[sample >> 3] = static_cast<std::uint8_t>(mask[sample >> 3] & ~(1u << (sample & 7)));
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

/// A connected piece of a cell's walkable floors away from terrain level, or of its ground outside its triangles' largest pieces.
struct LayerPiece
{
    int cell = 0;
    SampleMask mask{};
    float low = 0.0f; // Its lowest floor, which orders the pieces of a cell.
    std::int32_t component = 0; // Tile-local component number.
    int samples = 0;
    int swimSamples = 0; // Samples on the swim floor of WMO water.
    std::uint8_t moveClass = 0; // Swimming where most samples are, on a tie too; a piece of ground has its triangle's class.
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
    std::uint32_t node = kNoSurfaceNode; // As in LayerLink; kNoSurfaceNode for ground on an absent triangle outside its largest piece.
    bool level = false; // At terrain level.
    bool swum = false; // At terrain level in swum water.
    bool absent = false; // At terrain level on a ground triangle coded absent, which no link names.
    bool outerAbsent = false; // The cell's triangle along the side is coded absent, so no ground link crosses the side in it.
};

/// The floors of one side of a tile, column by column along it.
struct SurfaceSeam
{
    std::vector<std::uint32_t> first; // kRasterSide + 1 offsets into floors.
    std::vector<SeamFloor> floors;
};

/// Where a walk to a flight point ends: the sample of a node nearest to it, on the floor the flight master stands on, or on a dock.
struct FlightFloor
{
    int id = 0; // TaxiNodes ID.
    int cell = 0;
    int sample = 0;
    std::uint32_t node = 0; // As in LayerLink; in a compiled tile, the node's number in its cell.
    double apart = 0.0; // Samples from the flight point.
};

/// The walkable-surfaces encoding of one tile, before tiles are joined and unreachable pieces dropped.
struct SurfaceEncoding
{
    std::vector<std::int32_t> groundMaskOf; // Per cell, its index in groundMasks, or -1.
    std::vector<SampleMask> groundMasks; // Walkable terrain-level samples of each masked cell, but for those on layer pieces.
    std::vector<SampleMask> majorMasks; // The samples of each triangle's largest walkable piece.
    std::vector<std::uint8_t> openSides; // Bit t: triangle t's outer side is open; bit 4 + t: its side to triangle t + 1.
    std::vector<bool> carvedSlots; // Present triangles without a walkable sample.
    std::vector<bool> coveredSlots; // Steep triangles walked only on the gentle floor of placed collision that covers them.
    std::vector<std::uint8_t> moveClasses; // The movement class of every triangle slot.
    std::vector<std::int32_t> cornerMaskOf; // Per cell, its index in cornerMasks, or -1.
    std::vector<SampleMask> cornerMasks; // Ground samples that leave their triangle's node for a layer piece (see FindCornerContacts).
    std::vector<LayerPiece> pieces;
    std::vector<LayerLink> links;
    std::vector<LayerLink> linkGaps; // Where linked nodes hold neighboring samples too far apart in height; direction is always a side plus one.
    std::vector<std::uint8_t> seeded; // Per component: seed bits, kSeedOpen and kSeedFlight.
    std::vector<std::uint8_t> componentFlags; // Per component: its kComponentAny, kComponentLevel, kComponentOpen and kComponentBorder.
    // The component of each sample's walkable terrain-level floor, where slides start and land: per cell, -1 for none, the
    // component all its such floors share, or -2 - n for the cell's samples in sampleComponents[n].
    std::vector<std::int32_t> cellComponents;
    std::vector<std::array<std::int32_t, kCellSamples>> sampleComponents;
    std::vector<int> skippedSeeds; // Flight points of the tile without a walkable floor within step height.
    std::vector<FlightFloor> flightFloors; // Where walks to the tile's flight points end.
    std::vector<std::uint8_t> kept; // Per component: the map pass reaches it.
    std::size_t unjoinedLinks = 0; // The sizes of links and linkGaps before tiles are joined, and openSides, so a join can run again.
    std::size_t unjoinedLinkGaps = 0;
    std::vector<std::uint8_t> unjoinedOpenSides;
    bool joined = false;
    std::vector<std::int32_t> pieceNode; // Per piece once kept pieces are numbered: its node in its cell, or -1.
    std::array<SurfaceSeam, 4> seams;

    bool IsCornerSample(int cell, int sample) const
    {
        return cornerMaskOf[cell] >= 0 && MaskBit(cornerMasks[cornerMaskOf[cell]], sample);
    }

    void AddCornerSample(int cell, int sample)
    {
        if (cornerMaskOf[cell] < 0)
        {
            cornerMaskOf[cell] = static_cast<std::int32_t>(cornerMasks.size());
            cornerMasks.emplace_back();
        }
        SetMaskBit(cornerMasks[cornerMaskOf[cell]], sample);
    }
};

/// Culled ground that a player could drop into from kept floor beside it, with a clear fall.
struct DropPocket
{
    double worldX = 0.0; // A sample of the pocket.
    double worldY = 0.0;
    std::size_t samples = 0; // Culled samples of the pocket's component in the tile.
    std::size_t entries = 0; // Those with a drop into them.
};

/// Walkable-surfaces statistics of one tile.
struct TileSurfaces
{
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
    std::size_t culledSamples = 0; // Of those, samples whose ground floor the map pass left unreached.
    std::size_t culledSteepSamples = 0; // Of those, samples of bare steep ground that touches only culled ground.
    std::size_t marginFloors = 0; // Floors dropped for being too close to collision or a ledge.
    std::size_t narrowFloors = 0; // Floors as close, kept because there is no room.
    std::size_t restoredCells = 0; // Cells that kept those floors because the encoding could not hold a connection without them.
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
    std::size_t steepShoreTriangles = 0; // Of those, steep ones, kept steep instead of coded as water.
    std::size_t cutSeamPairs = 0; // Sample pairs across tile seams where water ends more than step height above its neighbor.
    std::size_t objectLandings = 0; // Connections between swim floors and walkable ones where placed collision is involved.
    std::size_t wmoTerrainSamples = 0; // WMO liquid samples over the terrain, joined to its liquid.
    std::size_t wmoSwimSamples = 0; // WMO water samples over a floor of placed collision that gained a swim floor.
    std::size_t wmoHazardSamples = 0; // WMO hazard samples over a floor of placed collision.
    std::size_t wmoUnbeddedSamples = 0; // WMO liquid samples with no walkable floor below.
    std::size_t swimPieces = 0; // Layer pieces swum, before unreachable ones are dropped.
    std::size_t maskedCells = 0; // Cells whose present triangles are partly blocked.
    std::size_t carvedTriangles = 0; // Present triangles without a walkable sample.
    std::size_t coveredTriangles = 0; // Steep triangles under a gentle floor, coded walkable.
    std::size_t coveredSteepTriangles = 0; // Steep triangles under a floor that is steep, uneven or too small to judge.
    std::size_t partlyCoveredTriangles = 0; // Steep triangles with both covered and bare walkable samples.
    std::size_t splitTriangles = 0; // Triangles whose walkable samples form more than one piece.
    std::size_t minorSamples = 0; // Walkable samples outside their triangle's largest piece.
    std::size_t groundPieces = 0; // Layer pieces that hold them.
    std::size_t droppedPieces = 0; // Such pieces dropped because no route needs them.
    std::size_t cornerSamples = 0; // Ground samples on layer pieces to connect through the corner or center of a cell.
    std::size_t pieces = 0; // Layer pieces before unreachable ones are dropped.
    std::size_t keptPieces = 0;
    std::size_t keptLinks = 0;
    std::size_t unreachableLinks = 0; // Links within the tile dropped because their ground triangle, or the one they cross in, is absent.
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
        const auto& weights = GetSampleWeights();
        for (int sample = 0; sample < kCellSamples; ++sample)
        {
            result[sample] = static_cast<std::uint8_t>(weights[sample].type);
        }
        return result;
    }();
    return triangles;
}

// The samples of a ground mask in a triangle's largest piece, chosen as the runtime does: the first of the largest in sample order.
SampleMask LargestMaskPiece(const std::uint8_t* mask, int type)
{
    const std::array<std::uint8_t, kCellSamples>& triangles = SampleTriangles();
    const auto held = [&](int sample)
    {
        return triangles[sample] == type && (mask[sample >> 3] >> (sample & 7) & 1) != 0;
    };
    SampleMask seen{};
    SampleMask largest{};
    int largestSize = 0;
    std::array<int, kCellSamples> samples; // On the stack: each sample is added once, so the flood never allocates.
    for (int start = 0; start < kCellSamples; ++start)
    {
        if (MaskBit(seen, start) || !held(start))
        {
            continue;
        }
        int count = 0;
        samples[count++] = start;
        SetMaskBit(seen, start);
        for (int item = 0; item < count; ++item)
        {
            for (int side = 0; side < 4; ++side)
            {
                const int x = samples[item] % kRasterPerCell + kSideX[side];
                const int z = samples[item] / kRasterPerCell + kSideZ[side];
                const int next = z * kRasterPerCell + x;
                if (x >= 0 && x < kRasterPerCell && z >= 0 && z < kRasterPerCell && !MaskBit(seen, next) && held(next))
                {
                    SetMaskBit(seen, next);
                    samples[count++] = next;
                }
            }
        }
        if (count > largestSize)
        {
            largestSize = count;
            largest = SampleMask{};
            for (int item = 0; item < count; ++item)
            {
                SetMaskBit(largest, samples[item]);
            }
        }
    }
    return largest;
}

// Whether a node of a tile being built is a layer piece, not a ground triangle or none.
bool IsPieceNode(std::uint32_t node)
{
    return node != kNoSurfaceNode && node >= static_cast<std::uint32_t>(kLayerNodeBase);
}

// The ground triangle a route on a node walks last to reach a link's crossing, half a sample from the sample's center toward its
// neighbor: the node itself where its closed region holds the crossing, as for every layer piece. Beside a cell's diagonal, whose
// samples belong to one of the two triangles meeting there, the crossing can lie in the other one, which must be present then.
std::uint32_t LinkCrossingTriangle(std::uint32_t node, int sample, double offsetX, double offsetZ)
{
    const double x = sample % kRasterPerCell + 0.5 + offsetX - kRasterPerCell / 2.0;
    const double z = sample / kRasterPerCell + 0.5 + offsetZ - kRasterPerCell / 2.0;
    const std::array<bool, kTriangleTypeCount> holds{x >= std::abs(z), z >= std::abs(x), -x >= std::abs(z), -z >= std::abs(x)};
    if (node >= static_cast<std::uint32_t>(kLayerNodeBase) || holds[node])
    {
        return node;
    }
    return static_cast<std::uint32_t>(std::find(holds.begin(), holds.end(), true) - holds.begin());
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

/// The surface of a WMO's liquid over a raster sample.
struct WmoSurface
{
    float height = 0.0f;
    bool hazard = false;
};

/// The liquid over every raster sample of a tile.
struct LiquidColumns
{
    std::vector<std::uint8_t> classes; // LiquidClass, or kLiquidNone.
    std::vector<float> surfaces; // Surface height where there is liquid.
    std::vector<std::uint32_t> wmoFirst; // Index of each column's first WMO surface, and the end; empty without WMO liquid.
    std::vector<WmoSurface> wmoSurfaces; // By column, from the lowest.
};

bool TriangleGradient(const std::vector<std::uint8_t>& heightBytes, double heightMinimum, double heightScale,
    int cellX, int cellZ, int size, int type, double& gradientX, double& gradientZ);

// Per triangle slot of a tile: whether the terrain triangle slopes at kWalkableSlopeDegrees or more.
std::vector<std::uint8_t> SteepSlots(const std::vector<std::uint8_t>& heightBytes, double heightMinimum, double heightScale)
{
    const double steepGradientSquared = std::pow(std::tan(kWalkableSlopeDegrees * (std::numbers::pi / 180.0)), 2.0);
    std::vector<std::uint8_t> steep(kTriangleSlotCount, 0);
    for (int slot = 0; slot < kTriangleSlotCount; ++slot)
    {
        const int cell = slot % kTrianglesPerType;
        double gradientX = 0.0;
        double gradientZ = 0.0;
        steep[slot] = TriangleGradient(heightBytes, heightMinimum, heightScale, cell % kCellsPerAxis, cell / kCellsPerAxis, 1,
            slot / kTrianglesPerType, gradientX, gradientZ) && gradientX * gradientX + gradientZ * gradientZ >= steepGradientSquared ? 1 : 0;
    }
    return steep;
}

/// Writes a tile cache file through zstd at level 1: about 5 times faster than zlib at its fastest level, for a cache about
/// 40% larger.
class CacheWriter
{
public:
    explicit CacheWriter(const fs::path& path) : path_(path), file_(path, std::ios::binary), context_(ZSTD_createCCtx())
    {
        if (!file_ || context_ == nullptr || ZSTD_isError(ZSTD_CCtx_setParameter(context_, ZSTD_c_compressionLevel, 1)))
        {
            Fail("could not create the tile cache " + path.string());
        }
    }

    ~CacheWriter()
    {
        ZSTD_freeCCtx(context_);
    }

    CacheWriter(const CacheWriter&) = delete;
    CacheWriter& operator=(const CacheWriter&) = delete;

    void Write(const void* data, std::size_t size)
    {
        ZSTD_inBuffer input{data, size, 0};
        while (input.pos < input.size)
        {
            Pump(input, ZSTD_e_continue);
        }
    }

    template <typename T>
    void WriteVector(const std::vector<T>& values)
    {
        const std::uint64_t count = values.size();
        Write(&count, sizeof(count));
        Write(values.data(), values.size() * sizeof(T));
    }

    void Finish()
    {
        ZSTD_inBuffer input{nullptr, 0, 0};
        while (Pump(input, ZSTD_e_end) != 0)
        {
        }
        file_.close();
        if (!file_)
        {
            Fail("could not write the tile cache " + path_.string());
        }
    }

private:
    // Compress what input holds into the buffer and write it out; returns what zstd has left to flush.
    std::size_t Pump(ZSTD_inBuffer& input, ZSTD_EndDirective mode)
    {
        ZSTD_outBuffer output{buffer_.data(), buffer_.size(), 0};
        const std::size_t remaining = ZSTD_compressStream2(context_, &output, &input, mode);
        if (ZSTD_isError(remaining))
        {
            Fail("could not compress the tile cache " + path_.string());
        }
        file_.write(reinterpret_cast<const char*>(buffer_.data()), static_cast<std::streamsize>(output.pos));
        return remaining;
    }

    fs::path path_;
    std::ofstream file_;
    ZSTD_CCtx* context_ = nullptr;
    std::vector<std::uint8_t> buffer_ = std::vector<std::uint8_t>(ZSTD_CStreamOutSize());
};

/// Reads a tile cache file that CacheWriter wrote.
class CacheReader
{
public:
    explicit CacheReader(const fs::path& path) : path_(path), file_(path, std::ios::binary), context_(ZSTD_createDCtx())
    {
        if (!file_ || context_ == nullptr)
        {
            Fail("could not open the tile cache " + path.string());
        }
    }

    ~CacheReader()
    {
        ZSTD_freeDCtx(context_);
    }

    CacheReader(const CacheReader&) = delete;
    CacheReader& operator=(const CacheReader&) = delete;

    void Read(void* data, std::size_t size)
    {
        ZSTD_outBuffer output{data, size, 0};
        while (output.pos < output.size)
        {
            const std::size_t before = output.pos;
            ZSTD_inBuffer input{buffer_.data(), inputSize_, inputPos_};
            if (ZSTD_isError(ZSTD_decompressStream(context_, &output, &input)))
            {
                Fail("could not decompress the tile cache " + path_.string());
            }
            inputPos_ = input.pos;
            // Read more of the file only once zstd has nothing left to give from what it holds.
            if (output.pos == before && inputPos_ == inputSize_)
            {
                file_.read(reinterpret_cast<char*>(buffer_.data()), static_cast<std::streamsize>(buffer_.size()));
                inputPos_ = 0;
                inputSize_ = static_cast<std::size_t>(file_.gcount());
                if (inputSize_ == 0)
                {
                    Fail("the tile cache ends early: " + path_.string());
                }
            }
        }
    }

    template <typename T>
    void ReadVector(std::vector<T>& values)
    {
        std::uint64_t count = 0;
        Read(&count, sizeof(count));
        values.resize(static_cast<std::size_t>(count));
        Read(values.data(), values.size() * sizeof(T));
    }

private:
    fs::path path_;
    std::ifstream file_;
    ZSTD_DCtx* context_ = nullptr;
    std::vector<std::uint8_t> buffer_ = std::vector<std::uint8_t>(ZSTD_DStreamInSize());
    std::size_t inputPos_ = 0;
    std::size_t inputSize_ = 0;
};

/// A tile's surfaces at the cull point: everything culling and encoding read, cached to disk between the compile of every
/// tile and the map-wide reachability pass, so that a tile with ground to cull resumes here instead of compiling again.
struct SurfaceState
{
    explicit SurfaceState(double playerHeight) : headroom(playerHeight)
    {
    }

    double headroom = 0.0;
    std::vector<float> ground; // Not cached: RasterGround rebuilds it from the tile's heights.
    std::vector<std::uint8_t> steep; // Not cached: SteepSlots rebuilds it from the tile's heights.
    std::vector<float> base;
    LiquidColumns liquids;
    std::vector<std::array<float, 2>> drowned; // Per WMO surface: the heights it drowns, from and below.
    std::vector<std::int32_t> head;
    std::vector<std::uint8_t> touched;
    std::vector<std::uint8_t> sealed;
    std::vector<std::uint8_t> touchedCells;
    std::vector<SurfaceSpan> spans;
    std::vector<std::uint8_t> collided;
    std::vector<std::int32_t> parent;
    std::vector<std::uint8_t> bits;
    std::vector<std::uint8_t> layered;
    std::vector<std::uint8_t> layeredCells;
    std::vector<std::uint8_t> groundWalk;
    std::vector<std::uint32_t> cornerColumns; // As FindCornerContacts returns them.
    std::vector<std::uint8_t> rootFlags;
    std::vector<std::uint32_t> rootSizes;
    std::vector<std::int32_t> componentNumber;
    std::int32_t componentCount = 0;

    static std::size_t CellOf(std::size_t column)
    {
        return column / kRasterSide / kRasterPerCell * kCellsPerAxis + column % kRasterSide / kRasterPerCell;
    }

    std::uint8_t LiquidClass(std::size_t column) const
    {
        return liquids.classes[column];
    }

    bool IsSwum(std::size_t column) const
    {
        const std::uint8_t kind = LiquidClass(column);
        return kind == kLiquidSwim || kind == kLiquidDeep;
    }

    // Whether a height lies under the swimmer's level or under a hazard's surface, over the bed. Floors below the bed, such
    // as those of a cave under a lake, are dry.
    bool IsSubmerged(std::size_t column, float height) const
    {
        const bool wmoLiquid = !liquids.wmoSurfaces.empty();
        for (std::uint32_t index = wmoLiquid ? liquids.wmoFirst[column] : 0; wmoLiquid && index < liquids.wmoFirst[column + 1]; ++index)
        {
            if (height >= drowned[index][0] && height < drowned[index][1])
            {
                return true;
            }
        }
        if (std::isnan(ground[column]) || height < ground[column] - kStepHeight)
        {
            return false;
        }
        return IsSwum(column) ? height < liquids.surfaces[column] - kSwimDepth - kSwimFloorTolerance
            : LiquidClass(column) == kLiquidHazard && height < liquids.surfaces[column];
    }

    // The walkable floors of a column, bottom up.
    void FloorsOf(std::size_t column, std::vector<SurfaceFloor>& floors) const
    {
        floors.clear();
        if (!touched[column])
        {
            if (!std::isnan(base[column]) && !sealed[column])
            {
                floors.push_back({base[column], static_cast<std::int32_t>(column)});
            }
            return;
        }
        const std::size_t columnCount = base.size();
        for (std::int32_t index = head[column]; index != -1; index = spans[index].next)
        {
            const SurfaceSpan& span = spans[index];
            if ((span.flags & kSpanWalkableTop) != 0 && (span.flags & kSpanBlockedTop) == 0
                && (span.next == -1 || spans[span.next].bottom - span.floor >= headroom) && !IsSubmerged(column, span.floor))
            {
                floors.push_back({span.floor, static_cast<std::int32_t>(columnCount + index)});
            }
        }
    }

    // Whether a floor is bare steep terrain, which a player only slides down.
    bool IsSlide(std::size_t column, float height) const
    {
        const std::size_t sample = column / kRasterSide % kRasterPerCell * kRasterPerCell + column % kRasterSide % kRasterPerCell;
        return steep[SampleTriangles()[sample] * kTrianglesPerType + CellOf(column)] != 0 && !IsSwum(column)
            && std::abs(height - base[column]) <= kCoveringFloorTolerance;
    }

    bool AtTerrainLevel(std::size_t column, float height) const
    {
        return !std::isnan(base[column]) && std::abs(height - base[column]) <= kStepHeight;
    }

    // The floor of a neighboring column a floor connects to, or -1: the one within step height. At most one can be, given the
    // headroom. Terrain-level floors farther apart are not joined: across a near-vertical face of the raster, a player can at
    // most drop, and joining them would connect pockets sealed inside models to the open ground (see
    // docs/WORLD_FEATURES.md#unreachable-ground).
    static int MatchFloor(const std::vector<SurfaceFloor>& floors, float height)
    {
        for (std::size_t index = 0; index < floors.size(); ++index)
        {
            if (std::abs(floors[index].height - height) <= kStepHeight)
            {
                return static_cast<int>(index);
            }
        }
        return -1;
    }

    std::int32_t FindRoot(std::int32_t id)
    {
        while (parent[id] != id)
        {
            parent[id] = parent[parent[id]];
            id = parent[id];
        }
        return id;
    }

    // Write the cached state: full-tile arrays as their exceptions, flags as bits and the union-find as runs of roots. The
    // ground is not written, and sealed and componentNumber follow from the rest.
    void Write(const fs::path& path)
    {
        CacheWriter file(path);
        const std::size_t columnCount = ground.size();
        const auto writeBits = [&](const std::vector<std::uint8_t>& flags)
        {
            std::vector<std::uint8_t> packed((flags.size() + 7) / 8, 0);
            for (std::size_t index = 0; index < flags.size(); ++index)
            {
                packed[index / 8] = static_cast<std::uint8_t>(packed[index / 8] | ((flags[index] != 0 ? 1u : 0u) << (index % 8)));
            }
            file.WriteVector(packed);
        };
        std::vector<std::uint32_t> changedColumns;
        std::vector<float> changedBases;
        for (std::size_t column = 0; column < columnCount; ++column)
        {
            if (std::memcmp(&base[column], &ground[column], sizeof(float)) != 0)
            {
                changedColumns.push_back(static_cast<std::uint32_t>(column));
                changedBases.push_back(base[column]);
            }
        }
        file.WriteVector(changedColumns);
        file.WriteVector(changedBases);
        file.WriteVector(liquids.classes);
        std::vector<float> surfaces;
        for (std::size_t column = 0; column < columnCount; ++column)
        {
            if (liquids.classes[column] != kLiquidNone)
            {
                surfaces.push_back(liquids.surfaces[column]);
            }
        }
        file.WriteVector(surfaces);
        std::vector<std::uint32_t> wmoColumns;
        for (std::size_t column = 0; !liquids.wmoFirst.empty() && column < columnCount; ++column)
        {
            for (std::uint32_t index = liquids.wmoFirst[column]; index < liquids.wmoFirst[column + 1]; ++index)
            {
                wmoColumns.push_back(static_cast<std::uint32_t>(column));
            }
        }
        const std::uint8_t hasWmo = liquids.wmoFirst.empty() ? 0 : 1;
        file.Write(&hasWmo, sizeof(hasWmo));
        file.WriteVector(wmoColumns);
        file.WriteVector(liquids.wmoSurfaces);
        file.WriteVector(drowned);
        writeBits(touched);
        std::vector<std::int32_t> heads;
        for (std::size_t column = 0; column < columnCount; ++column)
        {
            if (touched[column])
            {
                heads.push_back(head[column]);
            }
        }
        file.WriteVector(heads);
        file.WriteVector(touchedCells);
        file.WriteVector(spans);
        writeBits(collided);
        // Runs of ids sharing a root, or of ids that are their own roots (written as root -1).
        std::vector<std::uint32_t> runLengths;
        std::vector<std::int32_t> runRoots;
        for (std::size_t id = 0; id < parent.size(); ++id)
        {
            const std::int32_t root = FindRoot(static_cast<std::int32_t>(id));
            const std::int32_t written = root == static_cast<std::int32_t>(id) ? -1 : root;
            if (!runRoots.empty() && runRoots.back() == written)
            {
                ++runLengths.back();
            }
            else
            {
                runLengths.push_back(1);
                runRoots.push_back(written);
            }
        }
        const std::uint64_t ids = parent.size();
        file.Write(&ids, sizeof(ids));
        file.WriteVector(runLengths);
        file.WriteVector(runRoots);
        file.WriteVector(bits);
        writeBits(layered);
        file.WriteVector(layeredCells);
        writeBits(groundWalk);
        file.WriteVector(cornerColumns);
        std::vector<std::int32_t> roots;
        std::vector<std::uint8_t> flags;
        std::vector<std::uint32_t> sizes;
        for (std::size_t root = 0; root < rootFlags.size(); ++root)
        {
            if (rootFlags[root] != 0)
            {
                roots.push_back(static_cast<std::int32_t>(root));
                flags.push_back(rootFlags[root]);
                sizes.push_back(rootSizes[root]);
            }
        }
        file.WriteVector(roots);
        file.WriteVector(flags);
        file.WriteVector(sizes);
        file.Finish();
    }

    // Read the cached state; the ground must already be rebuilt.
    void Read(const fs::path& path)
    {
        CacheReader file(path);
        const std::size_t columnCount = ground.size();
        const auto readBits = [&](std::vector<std::uint8_t>& flags)
        {
            std::vector<std::uint8_t> packed;
            file.ReadVector(packed);
            flags.assign(columnCount, 0);
            for (std::size_t index = 0; index < columnCount; ++index)
            {
                flags[index] = static_cast<std::uint8_t>((packed[index / 8] >> (index % 8)) & 1u);
            }
        };
        std::vector<std::uint32_t> changedColumns;
        std::vector<float> changedBases;
        file.ReadVector(changedColumns);
        file.ReadVector(changedBases);
        base = ground;
        for (std::size_t index = 0; index < changedColumns.size(); ++index)
        {
            base[changedColumns[index]] = changedBases[index];
        }
        file.ReadVector(liquids.classes);
        std::vector<float> surfaces;
        file.ReadVector(surfaces);
        liquids.surfaces.assign(columnCount, 0.0f);
        for (std::size_t column = 0, next = 0; column < columnCount; ++column)
        {
            if (liquids.classes[column] != kLiquidNone)
            {
                liquids.surfaces[column] = surfaces[next++];
            }
        }
        std::uint8_t hasWmo = 0;
        file.Read(&hasWmo, sizeof(hasWmo));
        std::vector<std::uint32_t> wmoColumns;
        file.ReadVector(wmoColumns);
        file.ReadVector(liquids.wmoSurfaces);
        file.ReadVector(drowned);
        liquids.wmoFirst.clear();
        if (hasWmo != 0)
        {
            liquids.wmoFirst.assign(columnCount + 1, 0);
            for (const std::uint32_t column : wmoColumns)
            {
                ++liquids.wmoFirst[column + 1];
            }
            for (std::size_t column = 0; column < columnCount; ++column)
            {
                liquids.wmoFirst[column + 1] += liquids.wmoFirst[column];
            }
        }
        readBits(touched);
        std::vector<std::int32_t> heads;
        file.ReadVector(heads);
        head.assign(columnCount, -1);
        for (std::size_t column = 0, next = 0; column < columnCount; ++column)
        {
            if (touched[column])
            {
                head[column] = heads[next++];
            }
        }
        file.ReadVector(touchedCells);
        file.ReadVector(spans);
        readBits(collided);
        std::uint64_t ids = 0;
        file.Read(&ids, sizeof(ids));
        std::vector<std::uint32_t> runLengths;
        std::vector<std::int32_t> runRoots;
        file.ReadVector(runLengths);
        file.ReadVector(runRoots);
        parent.resize(static_cast<std::size_t>(ids));
        std::size_t id = 0;
        for (std::size_t run = 0; run < runLengths.size(); ++run)
        {
            for (std::uint32_t count = 0; count < runLengths[run]; ++count, ++id)
            {
                parent[id] = runRoots[run] < 0 ? static_cast<std::int32_t>(id) : runRoots[run];
            }
        }
        file.ReadVector(bits);
        readBits(layered);
        file.ReadVector(layeredCells);
        readBits(groundWalk);
        file.ReadVector(cornerColumns);
        std::vector<std::int32_t> roots;
        std::vector<std::uint8_t> flags;
        std::vector<std::uint32_t> sizes;
        file.ReadVector(roots);
        file.ReadVector(flags);
        file.ReadVector(sizes);
        rootFlags.assign(parent.size(), 0);
        rootSizes.assign(parent.size(), 0);
        componentNumber.assign(parent.size(), -1);
        for (std::size_t index = 0; index < roots.size(); ++index)
        {
            rootFlags[roots[index]] = flags[index];
            rootSizes[roots[index]] = sizes[index];
            componentNumber[roots[index]] = static_cast<std::int32_t>(index);
        }
        componentCount = static_cast<std::int32_t>(roots.size());
        sealed.assign(columnCount, 0);
    }
};

// Ground triangles open no side through the corner or the center of a cell. Where two triangles touch only there and no other way
// connects them within a cell's width, the samples that touch must become layer pieces, whose links can cross there: returns their
// columns. Contacts across the tile's border are found once tiles are joined (see FindSeamContacts).
std::vector<std::uint32_t> FindCornerContacts(const SurfaceState& state, const std::vector<bool>& occupiedSlots)
{
    const std::array<std::uint8_t, kCellSamples>& sampleTriangle = SampleTriangles();
    const auto sampleOf = [](std::size_t column)
    {
        return static_cast<int>(column / kRasterSide % kRasterPerCell * kRasterPerCell + column % kRasterSide % kRasterPerCell);
    };
    // Whether two neighboring floors that connect, the second to the given side of the first, do so once encoded.
    const auto holds = [&](std::size_t column, const SurfaceFloor& floor, int side, std::size_t neighbor, const SurfaceFloor& other)
    {
        if (!state.AtTerrainLevel(column, floor.height) || !state.AtTerrainLevel(neighbor, other.height))
        {
            return true;
        }
        const int type = sampleTriangle[sampleOf(column)];
        const int otherType = sampleTriangle[sampleOf(neighbor)];
        const std::size_t cell = SurfaceState::CellOf(column);
        const std::size_t otherCell = SurfaceState::CellOf(neighbor);
        if (state.steep[type * kTrianglesPerType + cell] || state.steep[otherType * kTrianglesPerType + otherCell])
        {
            return true;
        }
        if (cell == otherCell)
        {
            return (type + 2) % kTriangleTypeCount != otherType;
        }
        const int k = static_cast<int>(side % 2 == 0 ? column / kRasterSide % kRasterPerCell : column % kRasterSide % kRasterPerCell);
        return type == side && otherType == (side + 2) % 4 && k > 0 && k + 1 < kRasterPerCell;
    };
    std::vector<SurfaceFloor> beside;
    std::unordered_set<std::int32_t> met;
    std::vector<std::pair<std::size_t, SurfaceFloor>> flood;
    const auto connectsNearby = [&](std::size_t fromColumn, const SurfaceFloor& from, const SurfaceFloor& to)
    {
        met.clear();
        flood.clear();
        met.insert(from.id);
        flood.emplace_back(fromColumn, from);
        const int middleX = static_cast<int>(fromColumn % kRasterSide);
        const int middleZ = static_cast<int>(fromColumn / kRasterSide);
        for (std::size_t item = 0; item < flood.size(); ++item)
        {
            const auto [column, floor] = flood[item];
            if (floor.id == to.id)
            {
                return true;
            }
            for (int side = 0; side < 4; ++side)
            {
                const int x = static_cast<int>(column % kRasterSide) + kSideX[side];
                const int z = static_cast<int>(column / kRasterSide) + kSideZ[side];
                if (x < 0 || z < 0 || x >= kRasterSide || z >= kRasterSide || std::abs(x - middleX) > kRasterPerCell || std::abs(z - middleZ) > kRasterPerCell)
                {
                    continue;
                }
                const std::size_t neighbor = static_cast<std::size_t>(z) * kRasterSide + x;
                state.FloorsOf(neighbor, beside);
                const int match = SurfaceState::MatchFloor(beside, floor.height);
                if (match >= 0 && !state.IsSlide(neighbor, beside[match].height) && holds(column, floor, side, neighbor, beside[match])
                    && met.insert(beside[match].id).second)
                {
                    flood.emplace_back(neighbor, beside[match]);
                }
            }
        }
        return false;
    };

    // Only cells with steep ground or collision, or beside one, can hold a contact: everywhere else the ground connects.
    std::vector<std::uint8_t> mixedCells(kTrianglesPerType, 0);
    for (int cell = 0; cell < kTrianglesPerType; ++cell)
    {
        bool mixed = state.touchedCells[cell] != 0;
        for (int type = 0; type < kTriangleTypeCount; ++type)
        {
            mixed = mixed || state.steep[type * kTrianglesPerType + cell] || !occupiedSlots[type * kTrianglesPerType + cell];
        }
        for (int z = std::max(0, cell / kCellsPerAxis - 1); mixed && z <= std::min(kCellsPerAxis - 1, cell / kCellsPerAxis + 1); ++z)
        {
            for (int x = std::max(0, cell % kCellsPerAxis - 1); x <= std::min(kCellsPerAxis - 1, cell % kCellsPerAxis + 1); ++x)
            {
                mixedCells[z * kCellsPerAxis + x] = 1;
            }
        }
    }
    // The samples at a cell's corners and around its center, the only ones that can touch across them.
    constexpr int kLast = kRasterPerCell - 1;
    constexpr int kMiddle = kRasterPerCell / 2;
    constexpr std::array<std::array<int, 2>, 8> kContactSamples = {{{0, 0}, {kLast, 0}, {0, kLast}, {kLast, kLast},
        {kMiddle - 1, kMiddle - 1}, {kMiddle, kMiddle - 1}, {kMiddle - 1, kMiddle}, {kMiddle, kMiddle}}};
    std::vector<std::uint32_t> columns;
    std::vector<SurfaceFloor> here;
    std::vector<SurfaceFloor> there;
    for (std::size_t index = 0; index < mixedCells.size() * kContactSamples.size(); ++index)
    {
        const std::size_t cell = index / kContactSamples.size();
        if (!mixedCells[cell])
        {
            continue;
        }
        const auto [inX, inZ] = kContactSamples[index % kContactSamples.size()];
        const std::size_t column = (cell / kCellsPerAxis * kRasterPerCell + inZ) * kRasterSide + cell % kCellsPerAxis * kRasterPerCell + inX;
        const int sample = sampleOf(column);
        state.FloorsOf(column, here);
        for (int side = 0; side < 2; ++side)
        {
            if ((side == 0 ? column % kRasterSide : column / kRasterSide) + 1 >= kRasterSide)
            {
                continue;
            }
            const std::size_t neighbor = side == 0 ? column + 1 : column + kRasterSide;
            state.FloorsOf(neighbor, there);
            for (const SurfaceFloor& floor : here)
            {
                const int match = SurfaceState::MatchFloor(there, floor.height);
                if (match < 0 || state.IsSlide(column, floor.height) || state.IsSlide(neighbor, there[match].height)
                    || holds(column, floor, side, neighbor, there[match]) || connectsNearby(column, floor, there[match]))
                {
                    continue;
                }
                // One of the two is enough, unless a link would leave the other's triangle to cross (see LinkCrossingTriangle).
                const std::uint32_t type = sampleTriangle[sample];
                const std::uint32_t otherType = sampleTriangle[sampleOf(neighbor)];
                const bool crosses = LinkCrossingTriangle(type, sample, kSideX[side] * 0.5, kSideZ[side] * 0.5) == type;
                const bool otherCrosses = LinkCrossingTriangle(otherType, sampleOf(neighbor), -kSideX[side] * 0.5, -kSideZ[side] * 0.5) == otherType;
                if (otherCrosses || !crosses)
                {
                    columns.push_back(static_cast<std::uint32_t>(column));
                }
                if (!otherCrosses)
                {
                    columns.push_back(static_cast<std::uint32_t>(neighbor));
                }
            }
        }
    }
    return columns;
}

// Build a tile's column heightfield, keep its walkable floors and connect them, up to the cull point: state gets what
// CullSurfaces reads (see docs/NAVMESH_COMPILER.md#surface-fields). Water deep enough to swim replaces the terrain as its
// column's base floor, at the height of a swimmer's feet: the surface minus the swim depth. It thus meets the bed where the
// player starts to swim, and the step, headroom and radius rules apply to the swimmer unchanged. Floors under such water,
// and under a hazard's surface, stop being floors. The liquids move into state.
TileSurfaces BuildSurfaces(const ObstacleSet& obstacles, int tileY, int tileX, double originX, double originZ,
    const std::vector<bool>& occupiedSlots, const std::vector<std::uint8_t>& heightBytes, double heightMinimum, double heightScale,
    SurfaceState& state, LiquidColumns& liquidInput)
{
    TileSurfaces result;
    StageTimer timer;
    state.ground = RasterGround(occupiedSlots, heightBytes, heightMinimum, heightScale);
    state.steep = SteepSlots(heightBytes, heightMinimum, heightScale);
    const std::vector<float>& ground = state.ground;
    state.liquids = std::move(liquidInput);
    LiquidColumns& liquids = state.liquids;
    const std::size_t columnCount = ground.size();
    const double radius = obstacles.player.radius;
    const double clearance = radius * kClearanceFactor;
    const double headroom = obstacles.player.height;
    const double step = kStepHeight;
    const auto liquidClass = [&](std::size_t column)
    {
        return state.LiquidClass(column);
    };
    const auto isSwum = [&](std::size_t column)
    {
        return state.IsSwum(column);
    };
    std::vector<std::uint32_t> noInstances;
    const auto found = obstacles.tileInstances.find(tileY * 64 + tileX);
    const std::vector<std::uint32_t>& instanceIndices = found == obstacles.tileInstances.end() ? noInstances : found->second;
    // The placed collision triangles within the clearance of the tile.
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
        const double reach = clearance + kRasterStep;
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


    const double walkableNormal = std::cos(kWalkableSlopeDegrees * (std::numbers::pi / 180.0));
    const auto isWalkableTriangle = [&](const Vec3& a, const Vec3& b, const Vec3& c)
    {
        const double normalX = (b.y - a.y) * (c.z - a.z) - (b.z - a.z) * (c.y - a.y);
        const double normalY = (b.z - a.z) * (c.x - a.x) - (b.x - a.x) * (c.z - a.z);
        const double normalZ = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x);
        const double normalLength = std::sqrt(normalX * normalX + normalY * normalY + normalZ * normalZ);
        return normalLength > 0.0 && std::abs(normalY) > walkableNormal * normalLength;
    };

    // WMO liquid lies over a floor of placed collision where a walkable collision triangle rises more than a step above the
    // terrain under its surface, or there is no terrain. Elsewhere it lies over the terrain, joins its liquid and replaces it
    // where its surface is higher; the rest is applied to the spans below.
    const bool wmoLiquid = !liquids.wmoSurfaces.empty();
    std::vector<std::uint8_t> overFloor(liquids.wmoSurfaces.size(), 0);
    if (wmoLiquid)
    {
        std::vector<ClippedPolygon> slices;
        for (const auto& [a, b, c] : collision)
        {
            if (!isWalkableTriangle(a, b, c))
            {
                continue;
            }
            const int firstX = std::max(0, static_cast<int>(std::floor((std::min({a.x, b.x, c.x}) - originX) / kRasterStep)));
            const int lastX = std::min(kRasterSide - 1, static_cast<int>(std::floor((std::max({a.x, b.x, c.x}) - originX) / kRasterStep)));
            const int firstZ = std::max(0, static_cast<int>(std::floor((std::min({a.z, b.z, c.z}) - originZ) / kRasterStep)));
            const int lastZ = std::min(kRasterSide - 1, static_cast<int>(std::floor((std::max({a.z, b.z, c.z}) - originZ) / kRasterStep)));
            slices.clear();
            for (int sampleZ = firstZ; sampleZ <= lastZ; ++sampleZ)
            {
                for (int sampleX = firstX; sampleX <= lastX; ++sampleX)
                {
                    const std::size_t column = static_cast<std::size_t>(sampleZ) * kRasterSide + sampleX;
                    if (liquids.wmoFirst[column] == liquids.wmoFirst[column + 1])
                    {
                        continue;
                    }
                    if (slices.empty())
                    {
                        for (int x = firstX; x <= lastX; ++x)
                        {
                            const double left = originX + x * kRasterStep;
                            slices.push_back(ClipTriangleAlongX(a, b, c, left, left + kRasterStep));
                        }
                    }
                    double low = 0.0;
                    double high = 0.0;
                    const double z = originZ + sampleZ * kRasterStep;
                    if (!ClippedHeightRange(slices[sampleX - firstX], z, z + kRasterStep, low, high))
                    {
                        continue;
                    }
                    for (std::uint32_t index = liquids.wmoFirst[column]; index < liquids.wmoFirst[column + 1]; ++index)
                    {
                        if ((std::isnan(ground[column]) || high > ground[column] + step) && low <= liquids.wmoSurfaces[index].height)
                        {
                            overFloor[index] = 1;
                        }
                    }
                }
            }
        }
        for (std::size_t column = 0; column < columnCount; ++column)
        {
            for (std::uint32_t index = liquids.wmoFirst[column]; index < liquids.wmoFirst[column + 1]; ++index)
            {
                const WmoSurface& surface = liquids.wmoSurfaces[index];
                const double depth = surface.height - ground[column];
                if (overFloor[index] != 0 || std::isnan(ground[column]) || depth <= 0.0)
                {
                    overFloor[index] = 1;
                    continue;
                }
                ++result.wmoTerrainSamples;
                if (liquids.classes[column] == kLiquidNone || liquids.surfaces[column] < surface.height)
                {
                    liquids.classes[column] = static_cast<std::uint8_t>(surface.hazard ? kLiquidHazard : depth < kSwimDepth ? kLiquidShallow : kLiquidSwim);
                    liquids.surfaces[column] = surface.height;
                }
            }
        }
    }

    state.base = ground; // Each column's base floor: its ground or the feet of a swimmer, NaN where there is none.
    std::vector<float>& base = state.base;
    for (std::size_t column = 0; column < columnCount; ++column)
    {
        if (isSwum(column))
        {
            base[column] = static_cast<float>(liquids.surfaces[column] - kSwimDepth);
        }
        else if (liquidClass(column) == kLiquidHazard)
        {
            base[column] = std::numeric_limits<float>::quiet_NaN();
        }
    }
    // Where the client's liquid layer ends over ground it should cover, or steps at a waterfall, the water stops more than step
    // height above what lies beside it. The encoding drops those edge samples of the water, so that no triangle crosses the gap.
    // A dry cliff above water stays joined: it is steep ground, which a player only slides down.
    std::vector<std::size_t> cuts;
    for (std::size_t column = 0; column < columnCount; ++column)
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
    if (clearance >= kGridStep * 2.0)
    {
        Fail("the clearance exceeds a cell");
    }
    state.head.assign(columnCount, -1);
    std::vector<std::int32_t>& head = state.head;
    state.touched.assign(columnCount, 0);
    std::vector<std::uint8_t>& touched = state.touched;
    state.sealed.assign(columnCount, 0); // Untouched columns whose ground is culled, joined to no seed.
    std::vector<std::uint8_t> rasterTouched; // With swim floors over placed collision: the columns touched before they were added.
    std::vector<std::uint8_t> flagTouched; // With them: the columns the radius pass touched.
    state.touchedCells.assign(static_cast<std::size_t>(kTrianglesPerType), 0); // Cells holding a touched column.
    std::vector<std::uint8_t>& touchedCells = state.touchedCells;
    const auto cellOf = [](std::size_t column)
    {
        return SurfaceState::CellOf(column);
    };
    std::vector<SurfaceSpan>& spans = state.spans;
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
            spans.push_back({base[column], base[column], base[column], -1, kSpanWalkableTop});
            head[column] = static_cast<std::int32_t>(spans.size() - 1);
        }
    };

    // Insert a span into a column, merging the spans it overlaps. A steep edge does not hide a floor it borders, but the floor
    // keeps its own height: at the edge's top, a player could climb the edge from column to column.
    const auto addSpan = [&](std::size_t column, float bottom, float top, std::uint8_t flags)
    {
        touch(column);
        float floor = (flags & kSpanWalkableTop) != 0 ? top : -std::numeric_limits<float>::infinity();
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
            if (other.floor >= floor)
            {
                flags = other.floor > floor ? other.flags : static_cast<std::uint8_t>(flags | other.flags);
                floor = other.floor;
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
        // Collision rising more than a step above the walkable surface covers it.
        flags = static_cast<std::uint8_t>(floor >= top - step ? flags | kSpanWalkableTop : flags & ~kSpanWalkableTop);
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
        spans[index] = {bottom, top, floor, current, flags};
        if (previous == -1)
        {
            head[column] = index;
        }
        else
        {
            spans[previous].next = index;
        }
    };

    // Flag the floors with part of a triangle within a distance in the band above them: the player's radius for the floors it
    // blocks, the clearance for those in its margin. A steep triangle that rises past step height counts from its foot for the
    // margin, since a player bumps into the foot. Terrain triangles are tested only against touched columns and floors away from
    // the ground.
    const auto flagFloors = [&](const Vec3& a, const Vec3& b, const Vec3& c, bool terrain, double distance, std::uint8_t flag)
    {
        const double minX = std::min({a.x, b.x, c.x});
        const double maxX = std::max({a.x, b.x, c.x});
        const double minZ = std::min({a.z, b.z, c.z});
        const double maxZ = std::max({a.z, b.z, c.z});
        const int firstX = std::max(0, static_cast<int>(std::ceil((minX - distance - originX) / kRasterStep - 0.5)));
        const int lastX = std::min(kRasterSide - 1, static_cast<int>(std::floor((maxX + distance - originX) / kRasterStep - 0.5)));
        const int firstZ = std::max(0, static_cast<int>(std::ceil((minZ - distance - originZ) / kRasterStep - 0.5)));
        const int lastZ = std::min(kRasterSide - 1, static_cast<int>(std::floor((maxZ + distance - originZ) / kRasterStep - 0.5)));
        const double lowest = std::min({a.y, b.y, c.y});
        const double highest = std::max({a.y, b.y, c.y});
        const bool fromFoot = flag == kSpanMarginTop && !terrain && !isWalkableTriangle(a, b, c);
        double lean = 0.0; // How far over the ground a steep triangle leans while it rises by step height.
        if (fromFoot)
        {
            const double normalX = (b.y - a.y) * (c.z - a.z) - (b.z - a.z) * (c.y - a.y);
            const double normalY = (b.z - a.z) * (c.x - a.x) - (b.x - a.x) * (c.z - a.z);
            const double normalZ = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x);
            const double horizontal = std::sqrt(normalX * normalX + normalZ * normalZ);
            lean = horizontal > 0.0 ? step * std::abs(normalY) / horizontal : 0.0;
        }
        const auto canBlock = [&](const SurfaceSpan& span, double height)
        {
            const double floor = span.floor;
            return (span.flags & kSpanWalkableTop) != 0 && (span.flags & (kSpanBlockedTop | flag)) == 0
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
                if (PointTriangleDistanceSquared(x, z, a, b, c) > distance * distance)
                {
                    continue;
                }
                touch(column);
                if (!flagTouched.empty())
                {
                    flagTouched[column] = 1;
                }
                bool clipped = false;
                double low = 0.0;
                double high = 0.0;
                double reach = 0.0; // The highest the triangle rises from its part near the sample, within its lean.
                bool overlaps = true;
                for (std::int32_t index = head[column]; index != -1; index = spans[index].next)
                {
                    SurfaceSpan& span = spans[index];
                    const double floor = span.floor;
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
                            overlaps = CylinderHeightRange(a, b, c, x, z, distance, low, high);
                            reach = high;
                            double unused = 0.0;
                            if (fromFoot && overlaps)
                            {
                                CylinderHeightRange(a, b, c, x, z, distance + lean, unused, reach);
                            }
                        }
                        if (!overlaps || high <= floor || reach <= floor + step || low > floor + headroom)
                        {
                            continue;
                        }
                    }
                    span.flags |= flag;
                }
            }
        }
    };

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
        const std::uint8_t flags = isWalkableTriangle(a, b, c) ? kSpanWalkableTop : 0;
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

    // WMO liquid over a floor of placed collision: the bed is the highest walkable top under the surface. Water deep enough to
    // swim adds a swim floor at a swimmer's feet, as over the terrain; floors from a step below the bed up to the swimmer, or up
    // to a hazard's surface, drown.
    state.drowned.assign(liquids.wmoSurfaces.size(), {std::numeric_limits<float>::quiet_NaN(), std::numeric_limits<float>::quiet_NaN()});
    std::vector<std::array<float, 2>>& drowned = state.drowned;
    if (wmoLiquid)
    {
        rasterTouched = touched;
        flagTouched.assign(columnCount, 0);
    }
    for (std::size_t column = 0; wmoLiquid && column < columnCount; ++column)
    {
        for (std::uint32_t index = liquids.wmoFirst[column]; index < liquids.wmoFirst[column + 1]; ++index)
        {
            if (overFloor[index] == 0)
            {
                continue;
            }
            const WmoSurface& surface = liquids.wmoSurfaces[index];
            float bed = std::numeric_limits<float>::quiet_NaN();
            if (!touched[column])
            {
                bed = !std::isnan(base[column]) && base[column] <= surface.height ? base[column] : bed;
            }
            for (std::int32_t span = touched[column] ? head[column] : -1; span != -1 && spans[span].top <= surface.height; span = spans[span].next)
            {
                bed = (spans[span].flags & kSpanWalkableTop) != 0 ? spans[span].floor : bed;
            }
            if (std::isnan(bed))
            {
                ++result.wmoUnbeddedSamples;
                continue;
            }
            if (surface.hazard)
            {
                touch(column);
                drowned[index] = {static_cast<float>(bed - step), surface.height};
                ++result.wmoHazardSamples;
            }
            else if (surface.height - bed >= kSwimDepth)
            {
                const auto swimmer = static_cast<float>(surface.height - kSwimDepth);
                addSpan(column, swimmer, swimmer, kSpanWalkableTop | kSpanSwimTop);
                drowned[index] = {static_cast<float>(bed - step), swimmer - kSwimFloorTolerance};
                ++result.wmoSwimSamples;
            }
        }
    }

    timer.Mark(kStageSpans);

    // Flag floors beside or under collision in their headroom band: placed collision first, then the terrain.
    const auto flagAll = [&](double distance, std::uint8_t flag)
    {
        for (const auto& [a, b, c] : collision)
        {
            flagFloors(a, b, c, false, distance, flag);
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
            // Terrain blocks floors in touched columns only, and the distance reaches no farther than the next cell.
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
                flagFloors(points[0], points[1], points[2], true, distance, flag);
            }
        }
    };
    flagAll(radius, kSpanBlockedTop);
    state.collided = touched; // Columns holding placed collision, or within the player's radius of it.
    std::vector<std::uint8_t>& collided = state.collided;
    for (std::size_t column = 0; !rasterTouched.empty() && column < columnCount; ++column)
    {
        collided[column] = rasterTouched[column] | flagTouched[column]; // A swim floor alone is no collision.
    }
    flagAll(clearance, kSpanMarginTop);

    timer.Mark(kStageBlocking);

    const auto floorsOf = [&](std::size_t column, std::vector<SurfaceFloor>& floors)
    {
        state.FloorsOf(column, floors);
    };
    const auto atTerrainLevel = [&](std::size_t column, float height)
    {
        return state.AtTerrainLevel(column, height);
    };
    const auto matchFloor = [&](const std::vector<SurfaceFloor>& floors, float height)
    {
        return SurfaceState::MatchFloor(floors, height);
    };
    const auto isSlide = [&](std::size_t column, float height)
    {
        return state.IsSlide(column, height);
    };

    // Connect floors of neighboring columns within step height of each other. Bare steep terrain joins nothing and is no
    // component: a player only slides down it, which the map pass follows as one-way edges.
    state.parent.resize(columnCount + spans.size());
    std::vector<std::int32_t>& parent = state.parent;
    for (std::size_t index = 0; index < parent.size(); ++index)
    {
        parent[index] = static_cast<std::int32_t>(index);
    }
    const auto findRoot = [&](std::int32_t id)
    {
        return state.FindRoot(id);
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
    state.bits.assign(columnCount / 8, 0);
    std::vector<std::uint8_t>& bits = state.bits;
    state.layered.assign(columnCount, 0); // The column has a walkable floor away from terrain level.
    std::vector<std::uint8_t>& layered = state.layered;
    state.layeredCells.assign(static_cast<std::size_t>(kTrianglesPerType), 0); // The cell holds such a column.
    std::vector<std::uint8_t>& layeredCells = state.layeredCells;
    state.groundWalk.assign(columnCount, 0); // The column has a walkable floor at terrain level.
    std::vector<std::uint8_t>& groundWalk = state.groundWalk;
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
                if (isSlide(column, base[column]))
                {
                    continue;
                }
                if (hasRight && std::abs(base[column + 1] - base[column]) <= step && !isSlide(column + 1, base[column + 1]))
                {
                    join(static_cast<std::int32_t>(column), static_cast<std::int32_t>(column + 1));
                }
                if (hasBelow && std::abs(base[column + kRasterSide] - base[column]) <= step
                    && !isSlide(column + kRasterSide, base[column + kRasterSide]))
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
                    if (match < 0 || isSlide(column, here[rank].height) || isSlide(neighbor, there[match].height))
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

    state.cornerColumns = FindCornerContacts(state, occupiedSlots);
    timer.Mark(kStageConnecting);

    // Flag each component: it has a floor, one at terrain level, the ground of a column without collision, which is open to
    // the sky and seeds reachability, and a floor on the tile's border, where it may join a neighboring tile's. Bare steep
    // terrain is in no component.
    state.rootFlags.assign(parent.size(), 0);
    std::vector<std::uint8_t>& rootFlags = state.rootFlags;
    state.rootSizes.assign(parent.size(), 0);
    std::vector<std::uint32_t>& rootSizes = state.rootSizes;
    for (std::size_t column = 0; column < columnCount; ++column)
    {
        const std::size_t sampleX = column % kRasterSide;
        const std::size_t sampleZ = column / kRasterSide;
        const bool border = sampleX == 0 || sampleZ == 0 || sampleX + 1 == kRasterSide || sampleZ + 1 == kRasterSide;
        if (!touched[column])
        {
            if (!std::isnan(base[column]) && !isSlide(column, base[column]))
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
            if (isSlide(column, floor.height))
            {
                continue;
            }
            const std::int32_t root = findRoot(floor.id);
            rootFlags[root] |= static_cast<std::uint8_t>(kComponentAny | (atTerrainLevel(column, floor.height) ? kComponentLevel : 0)
                | (!collided[column] ? kComponentOpen : 0) | (border ? kComponentBorder : 0));
            ++rootSizes[root];
        }
    }

    // Number the components in the order of their roots, which is the same for every compile of the tile.
    state.componentNumber.assign(parent.size(), -1);
    std::vector<std::int32_t>& componentNumber = state.componentNumber;
    std::int32_t& componentCount = state.componentCount;
    for (std::size_t root = 0; root < rootFlags.size(); ++root)
    {
        if (rootFlags[root] != 0)
        {
            componentNumber[root] = componentCount++;
        }
    }

    return result;
}

// Cull a tile's surfaces from its state at the cull point, as BuildSurfaces leaves it or the tile cache restores it, and
// derive the tile's ground masks, layer pieces, links and seams, find the components under its flight points, and write any
// debug output. The ground of the components cull names, by number, is culled: those the map pass found unreached. seamCorners are
// the columns FindSeamContacts chose in the tile. The state is changed.
TileSurfaces CullSurfaces(SurfaceState& state, TileSurfaces result, const ObstacleSet& obstacles, int tileY, int tileX,
    double originX, double originZ, const std::vector<bool>& occupiedSlots, const std::vector<std::uint8_t>& heightBytes,
    double heightMinimum, double heightScale, SurfaceEncoding& out, const std::vector<std::int32_t>* cull,
    const std::vector<std::uint32_t>& seamCorners, const std::vector<FlightSeed>& seeds)
{
    StageTimer timer;
    const std::vector<float>& ground = state.ground;
    const std::size_t columnCount = ground.size();
    const double headroom = obstacles.player.height;
    const double step = kStepHeight;
    std::vector<float>& base = state.base;
    std::vector<std::int32_t>& head = state.head;
    std::vector<std::uint8_t>& touched = state.touched;
    std::vector<std::uint8_t>& sealed = state.sealed;
    std::vector<std::uint8_t>& touchedCells = state.touchedCells;
    std::vector<SurfaceSpan>& spans = state.spans;
    std::vector<std::uint8_t>& collided = state.collided;
    std::vector<std::uint8_t>& bits = state.bits;
    std::vector<std::uint8_t>& layered = state.layered;
    std::vector<std::uint8_t>& layeredCells = state.layeredCells;
    std::vector<std::uint8_t>& groundWalk = state.groundWalk;
    std::vector<std::uint8_t>& rootFlags = state.rootFlags;
    std::vector<std::uint32_t>& rootSizes = state.rootSizes;
    std::vector<std::int32_t>& componentNumber = state.componentNumber;
    const std::int32_t componentCount = state.componentCount;
    const auto liquidClass = [&](std::size_t column)
    {
        return state.LiquidClass(column);
    };
    const auto isSwum = [&](std::size_t column)
    {
        return state.IsSwum(column);
    };
    const auto cellOf = [](std::size_t column)
    {
        return SurfaceState::CellOf(column);
    };
    // Each touched column's floors, kept once culling is done: the margin and encoding passes ask for the same columns many times
    // over, and FloorsOf walks a column's spans and tests each against the liquids every time. A column is forgotten when its
    // floors change (see dropMargin). The buffers are reused by each thread from tile to tile: allocating them per tile on every
    // thread at once costs more than the cache saves.
    constexpr std::uint32_t kFloorsUnknown = std::numeric_limits<std::uint32_t>::max();
    bool keepFloors = false;
    thread_local std::vector<std::uint32_t> keptStart;
    thread_local std::vector<std::uint16_t> keptCount;
    thread_local std::vector<SurfaceFloor> keptFloors;
    const auto floorsOf = [&](std::size_t column, std::vector<SurfaceFloor>& floors)
    {
        if (!keepFloors || !touched[column]) // An untouched column's one floor costs nothing to read.
        {
            state.FloorsOf(column, floors);
            return;
        }
        if (keptStart[column] == kFloorsUnknown)
        {
            state.FloorsOf(column, floors);
            keptStart[column] = static_cast<std::uint32_t>(keptFloors.size());
            keptCount[column] = static_cast<std::uint16_t>(floors.size());
            keptFloors.insert(keptFloors.end(), floors.begin(), floors.end());
            return;
        }
        const auto first = keptFloors.begin() + keptStart[column];
        floors.assign(first, first + keptCount[column]);
    };
    const auto atTerrainLevel = [&](std::size_t column, float height)
    {
        return state.AtTerrainLevel(column, height);
    };
    const auto matchFloor = [&](const std::vector<SurfaceFloor>& floors, float height)
    {
        return SurfaceState::MatchFloor(floors, height);
    };
    const auto findRoot = [&](std::int32_t id)
    {
        return state.FindRoot(id);
    };
    std::vector<SurfaceFloor> here;
    std::vector<SurfaceFloor> there;

    // Cull the ground of the components that no seed reaches, such as the terrain sealed inside a model under a ramp.
    const auto culled = [&](std::int32_t root)
    {
        return rootFlags[root] != 0 && cull != nullptr && std::binary_search(cull->begin(), cull->end(), componentNumber[root]);
    };
    // Culled ground of each sample, for the report; only with --report, as it costs 16 MB per tile at every cull.
    std::vector<std::int32_t> culledRoot(obstacles.report ? columnCount : 0, -1);
    for (std::size_t column = 0; column < columnCount; ++column)
    {
        if (!groundWalk[column])
        {
            continue;
        }
        floorsOf(column, here);
        for (const SurfaceFloor& floor : here)
        {
            const std::int32_t root = findRoot(floor.id);
            if (atTerrainLevel(column, floor.height) && culled(root))
            {
                if (touched[column])
                {
                    spans[floor.id - static_cast<std::int32_t>(columnCount)].flags |= kSpanBlockedTop;
                }
                else
                {
                    sealed[column] = 1;
                    touchedCells[cellOf(column)] = 1; // Its cell needs a ground mask to drop the sample.
                }
                groundWalk[column] = 0;
                if (obstacles.report)
                {
                    culledRoot[column] = root;
                }
                bits[column / 8] |= static_cast<std::uint8_t>(1u << (column % 8));
                ++result.blockedSamples;
                ++result.culledSamples;
            }
        }
    }

    // Cull the bare steep ground that touches only culled ground, such as steep terrain sealed under a ramp. Steep floors join
    // no component, so the map pass cannot name them; left, they would keep the floor of placed collision over a buried
    // cliff from covering it. A steep region on the tile's border may touch kept ground across the seam, and stays.
    std::vector<std::uint8_t> steepSeen(cull != nullptr && !cull->empty() ? columnCount : 0, 0);
    const auto slideFloor = [&](std::size_t column)
    {
        floorsOf(column, here);
        for (const SurfaceFloor& floor : here)
        {
            if (atTerrainLevel(column, floor.height) && state.IsSlide(column, floor.height))
            {
                return floor;
            }
        }
        return SurfaceFloor{0.0f, -1};
    };
    std::vector<std::size_t> region;
    std::vector<std::size_t> regionFloors;
    for (std::size_t start = 0; start < steepSeen.size(); ++start)
    {
        if (steepSeen[start] || !groundWalk[start] || slideFloor(start).id < 0)
        {
            continue;
        }
        region.assign(1, start);
        steepSeen[start] = 1;
        bool kept = false;
        for (std::size_t item = 0; item < region.size(); ++item)
        {
            const std::size_t column = region[item];
            const float height = slideFloor(column).height;
            const int sampleX = static_cast<int>(column % kRasterSide);
            const int sampleZ = static_cast<int>(column / kRasterSide);
            kept = kept || sampleX == 0 || sampleZ == 0 || sampleX + 1 == kRasterSide || sampleZ + 1 == kRasterSide;
            for (int side = 0; side < 4; ++side)
            {
                const int x = sampleX + kSideX[side];
                const int z = sampleZ + kSideZ[side];
                if (x < 0 || x >= kRasterSide || z < 0 || z >= kRasterSide)
                {
                    continue;
                }
                const std::size_t neighbor = static_cast<std::size_t>(z) * kRasterSide + x;
                floorsOf(neighbor, there);
                const int match = matchFloor(there, height);
                if (match < 0)
                {
                    continue;
                }
                if (!atTerrainLevel(neighbor, there[match].height) || !state.IsSlide(neighbor, there[match].height))
                {
                    kept = true;
                }
                else if (groundWalk[neighbor] && !steepSeen[neighbor])
                {
                    steepSeen[neighbor] = 1;
                    region.push_back(neighbor);
                }
            }
        }
        if (kept)
        {
            continue;
        }
        for (const std::size_t column : region)
        {
            const SurfaceFloor floor = slideFloor(column);
            if (touched[column])
            {
                spans[floor.id - static_cast<std::int32_t>(columnCount)].flags |= kSpanBlockedTop;
            }
            else
            {
                sealed[column] = 1;
                touchedCells[cellOf(column)] = 1;
            }
            groundWalk[column] = 0;
            bits[column / 8] |= static_cast<std::uint8_t>(1u << (column % 8));
            ++result.blockedSamples;
            ++result.culledSteepSamples;
        }
    }

    // Find the culled pockets a player could drop into: a kept floor beside a culled sample, more than step height above its
    // ground, with nothing in the culled column from step height over its ground to the player's height over that floor.
    // The runtime's rules do not model such falls, so these pockets are culled; they are counted for the report, and only with
    // --report, since nothing in the data needs them.
    if (obstacles.report)
    {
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
    }
    for (std::size_t root = 0; root < rootFlags.size(); ++root)
    {
        result.components += rootFlags[root] != 0 ? 1 : 0;
        result.elevatedComponents += (rootFlags[root] & (kComponentAny | kComponentLevel)) == kComponentAny ? 1 : 0;
        result.smallComponents += rootFlags[root] != 0 && rootSizes[root] < kRasterPerCell * kRasterPerCell ? 1 : 0;
    }

    const double steepGradientSquared = std::pow(std::tan(kWalkableSlopeDegrees * (std::numbers::pi / 180.0)), 2.0);
    const std::array<std::uint8_t, kCellSamples>& sampleTriangle = SampleTriangles();
    const std::vector<std::uint8_t>& steep = state.steep;
    const auto isSlide = [&](std::size_t column, float height)
    {
        return state.IsSlide(column, height);
    };
    // The ground samples that leave their triangle's node to connect through a corner. A triangle's largest piece is chosen without
    // those within the tile, but with those of a seam: slides were traced before a seam's were known, and may start or land on it.
    out.cornerMaskOf.assign(kTrianglesPerType, -1);
    out.cornerMasks.clear();
    std::unordered_set<std::size_t> seamOnly;
    const auto sampleOfColumn = [](std::size_t column)
    {
        return static_cast<int>(column / kRasterSide % kRasterPerCell * kRasterPerCell + column % kRasterSide % kRasterPerCell);
    };
    const auto addCorner = [&](std::size_t column)
    {
        const int cell = static_cast<int>(cellOf(column));
        if (!groundWalk[column] || out.IsCornerSample(cell, sampleOfColumn(column)))
        {
            return false;
        }
        out.AddCornerSample(cell, sampleOfColumn(column));
        touchedCells[cell] = 1; // Its cell needs a ground mask.
        ++result.cornerSamples;
        return true;
    };
    for (const std::uint32_t column : state.cornerColumns)
    {
        addCorner(column);
    }
    for (const std::uint32_t column : seamCorners)
    {
        if (addCorner(column))
        {
            seamOnly.insert(column);
        }
    }
    // Culling is done: from here on only dropMargin changes floors.
    keepFloors = true;
    keptStart.assign(columnCount, kFloorsUnknown);
    keptCount.resize(columnCount);
    keptFloors.clear();

    // Keep routes clear of collision and ledges where there is room. Of the floors within the clearance of collision, or beside
    // a ledge of placed collision, peel off from the outside in those that do not connect the floors around them. Where a passage is
    // too narrow for the clearance, its floors stay, so whatever connects without the clearance still does. Floors on the tile's
    // border always stay, so that tiles join the same. Steep terrain takes no part: no one walks there, and a slide needs only the
    // player's radius. The floors along its edge stay, since slides start and land there.
    struct MarginFloor
    {
        std::size_t column = 0;
        std::int32_t span = -1;
        std::array<std::int32_t, 8> around{}; // Floors to each side, then in the corner between each side and the next.
        int distance = std::numeric_limits<int>::max(); // Samples to a floor with full clearance.
        bool kept = true;
        bool fixed = false;
    };
    constexpr std::int32_t kNoFloor = -1;
    constexpr std::int32_t kClearFloor = -2; // A floor with full clearance, which always stays.
    std::vector<MarginFloor> margin;
    std::vector<std::int32_t> marginOf(spans.size(), kClearFloor);
    for (std::size_t column = 0; column < columnCount; ++column)
    {
        if (!touched[column])
        {
            continue;
        }
        const int sampleX = static_cast<int>(column % kRasterSide);
        const int sampleZ = static_cast<int>(column / kRasterSide);
        const bool border = sampleX == 0 || sampleZ == 0 || sampleX + 1 == kRasterSide || sampleZ + 1 == kRasterSide;
        floorsOf(column, here);
        for (const SurfaceFloor& floor : here)
        {
            const std::int32_t span = floor.id - static_cast<std::int32_t>(columnCount);
            if (isSlide(column, floor.height))
            {
                continue;
            }
            bool flagged = (spans[span].flags & kSpanMarginTop) != 0;
            for (int side = 0; side < 4 && !flagged && !border && collided[column]; ++side)
            {
                // A drop from one terrain-level floor to another is a slope of the terrain, which its triangles describe.
                const std::size_t neighbor = static_cast<std::size_t>(sampleZ + kSideZ[side]) * kRasterSide + sampleX + kSideX[side];
                floorsOf(neighbor, there);
                flagged = matchFloor(there, floor.height) < 0 && !(atTerrainLevel(column, floor.height) && groundWalk[neighbor]);
            }
            if (flagged)
            {
                marginOf[span] = static_cast<std::int32_t>(margin.size());
                MarginFloor& added = margin.emplace_back();
                added.column = column;
                added.span = span;
                added.fixed = border || out.IsCornerSample(static_cast<int>(cellOf(column)), sampleOfColumn(column));
            }
        }
    }
    const auto marginNode = [&](std::size_t column, const SurfaceFloor& floor)
    {
        const std::int32_t id = floor.id;
        return isSlide(column, floor.height) ? kNoFloor
            : id < static_cast<std::int32_t>(columnCount) ? kClearFloor : marginOf[id - static_cast<std::int32_t>(columnCount)];
    };
    for (MarginFloor& floor : margin)
    {
        const int sampleX = static_cast<int>(floor.column % kRasterSide);
        const int sampleZ = static_cast<int>(floor.column / kRasterSide);
        const auto columnAt = [](int x, int z)
        {
            return static_cast<std::size_t>(z) * kRasterSide + x;
        };
        const auto connected = [&](int x, int z, float height)
        {
            if (x < 0 || x >= kRasterSide || z < 0 || z >= kRasterSide)
            {
                return SurfaceFloor{0.0f, kNoFloor};
            }
            floorsOf(columnAt(x, z), there);
            const int match = matchFloor(there, height);
            return match < 0 ? SurfaceFloor{0.0f, kNoFloor} : there[match];
        };
        std::array<SurfaceFloor, 4> sides{};
        for (int side = 0; side < 4; ++side)
        {
            sides[side] = connected(sampleX + kSideX[side], sampleZ + kSideZ[side], spans[floor.span].floor);
            if (sides[side].id == kNoFloor)
            {
                floor.around[side] = kNoFloor;
                continue;
            }
            const std::size_t neighbor = columnAt(sampleX + kSideX[side], sampleZ + kSideZ[side]);
            floor.around[side] = marginNode(neighbor, sides[side]);
            floor.fixed = floor.fixed || isSlide(neighbor, sides[side].height); // Slides start and land at the edge of steep terrain.
        }
        for (int side = 0; side < 4; ++side)
        {
            const int next = (side + 1) % 4;
            floor.around[4 + side] = kNoFloor;
            if (sides[side].id != kNoFloor && sides[next].id != kNoFloor)
            {
                const int x = sampleX + kSideX[side] + kSideX[next];
                const int z = sampleZ + kSideZ[side] + kSideZ[next];
                const SurfaceFloor corner = connected(x, z, sides[side].height);
                if (corner.id != kNoFloor && corner.id == connected(x, z, sides[next].height).id)
                {
                    floor.around[4 + side] = marginNode(columnAt(x, z), corner);
                }
            }
        }
    }

    // Floors far from any with full clearance lie in a narrow passage, or a dead end of one, and stay.
    std::vector<std::int32_t> queue;
    for (std::size_t index = 0; index < margin.size(); ++index)
    {
        if (std::find(margin[index].around.begin(), margin[index].around.begin() + 4, kClearFloor) != margin[index].around.begin() + 4)
        {
            margin[index].distance = 1;
            queue.push_back(static_cast<std::int32_t>(index));
        }
    }
    for (std::size_t item = 0; item < queue.size(); ++item)
    {
        const MarginFloor& floor = margin[queue[item]];
        for (int side = 0; side < 4; ++side)
        {
            const std::int32_t next = floor.around[side];
            if (next >= 0 && margin[next].distance > floor.distance + 1)
            {
                margin[next].distance = floor.distance + 1;
                queue.push_back(next);
            }
        }
    }
    for (MarginFloor& floor : margin)
    {
        floor.fixed = floor.fixed || floor.distance > kClearanceReach;
    }
    const auto stays = [&](std::int32_t node)
    {
        return node == kClearFloor || (node >= 0 && margin[node].kept);
    };
    std::vector<std::int32_t> peel;
    do
    {
        peel.clear();
        for (std::size_t index = 0; index < margin.size(); ++index)
        {
            const MarginFloor& floor = margin[index];
            if (floor.kept && !floor.fixed && !std::all_of(floor.around.begin(), floor.around.begin() + 4, stays))
            {
                peel.push_back(static_cast<std::int32_t>(index));
            }
        }
        std::size_t removed = 0;
        for (const std::int32_t index : peel)
        {
            MarginFloor& floor = margin[index];
            int groups = 0; // Groups of floors around this one that connect without it.
            for (int side = 0; side < 4; ++side)
            {
                const int next = (side + 1) % 4;
                groups += stays(floor.around[side]) ? 1 : 0;
                groups -= stays(floor.around[side]) && stays(floor.around[4 + side]) && stays(floor.around[next]) ? 1 : 0;
            }
            if (groups == 1)
            {
                floor.kept = false;
                ++removed;
            }
        }
        if (removed == 0)
        {
            break;
        }
    }
    while (true);

    // Peeling leaves a passage one sample wide: give it back the floors beside it.
    std::vector<std::int32_t> restored;
    for (const MarginFloor& floor : margin)
    {
        if (floor.kept && !(floor.fixed && floor.distance <= kClearanceReach))
        {
            std::copy_if(floor.around.begin(), floor.around.end(), std::back_inserter(restored), [](std::int32_t node) { return node >= 0; });
        }
    }
    for (const std::int32_t index : restored)
    {
        margin[index].kept = true;
    }
    // Take the floors that do not stay out of the surfaces, or put them back.
    const auto dropMargin = [&](bool drop)
    {
        for (const MarginFloor& floor : margin)
        {
            const bool blocked = drop && !floor.kept;
            const bool level = atTerrainLevel(floor.column, spans[floor.span].floor);
            spans[floor.span].flags = static_cast<std::uint8_t>(blocked ? spans[floor.span].flags | kSpanBlockedTop
                : spans[floor.span].flags & ~kSpanBlockedTop);
            keptStart[floor.column] = kFloorsUnknown; // Its floors changed.
            if (level)
            {
                groundWalk[floor.column] = blocked ? 0 : 1;
            }
            else
            {
                floorsOf(floor.column, here);
                layered[floor.column] = std::any_of(here.begin(), here.end(),
                    [&](const SurfaceFloor& other) { return !atTerrainLevel(floor.column, other.height); }) ? 1 : 0;
            }
        }
    };

    for (std::size_t column = 0; column < columnCount; ++column)
    {
        // A hazard's samples and the cut edges of water are not floors, so their cells need masks even without collision.
        if (std::isnan(base[column]) && !std::isnan(ground[column]))
        {
            touchedCells[cellOf(column)] = 1;
        }
    }
    timer.Mark(kStageCulling);
    const auto columnOf = [](int cell, int sample)
    {
        return static_cast<std::size_t>(cell / kCellsPerAxis * kRasterPerCell + sample / kRasterPerCell) * kRasterSide
            + static_cast<std::size_t>(cell % kCellsPerAxis * kRasterPerCell + sample % kRasterPerCell);
    };
    out.seeded.assign(static_cast<std::size_t>(componentCount), 0);
    out.componentFlags.assign(static_cast<std::size_t>(componentCount), 0);
    for (std::size_t root = 0; root < rootFlags.size(); ++root)
    {
        const std::uint8_t flags = rootFlags[root];
        if (flags != 0)
        {
            out.seeded[componentNumber[root]] = (flags & kComponentOpen) != 0 ? kSeedOpen : 0;
            out.componentFlags[componentNumber[root]] = flags;
        }
    }
    // A flight point seeds the component of the walkable floor nearest to it in its column, within step height.
    for (const FlightSeed& seed : seeds)
    {
        if (seed.dock)
        {
            continue;
        }
        // Terrain X is worldY and terrain Z is worldX.
        const int sampleX = std::clamp(static_cast<int>(std::floor((seed.worldY - originX) / kRasterStep)), 0, kRasterSide - 1);
        const int sampleZ = std::clamp(static_cast<int>(std::floor((seed.worldX - originZ) / kRasterStep)), 0, kRasterSide - 1);
        const std::size_t column = static_cast<std::size_t>(sampleZ) * kRasterSide + sampleX;
        floorsOf(column, here);
        std::int32_t component = -1;
        double nearest = kStepHeight;
        for (const SurfaceFloor& floor : here)
        {
            const double apart = std::abs(floor.height - seed.height);
            if (apart <= nearest && !isSlide(column, floor.height))
            {
                nearest = apart;
                component = componentNumber[findRoot(floor.id)];
            }
        }
        if (component < 0)
        {
            out.skippedSeeds.push_back(seed.id);
        }
        else
        {
            out.seeded[component] |= kSeedFlight;
        }
    }

    std::vector<std::int32_t> pieceOfSpan;
    // The layer piece of each sample of ground outside its triangle's largest piece, or -1: per cell, its index in
    // groundPieceSamples, or -1 when it has none.
    std::vector<std::int32_t> groundPiecesOf(kTrianglesPerType, -1);
    std::vector<std::array<std::int32_t, kCellSamples>> groundPieceSamples;
    const auto groundPieceAt = [&](int cell, int sample)
    {
        return groundPiecesOf[cell] < 0 ? std::int32_t{-1} : groundPieceSamples[groundPiecesOf[cell]][sample];
    };

    // Whether a terrain-level floor of a column is a ground node: it is, unless its cell is masked and the sample lies
    // outside its triangle's largest piece.
    const auto groundNode = [&](int cell, int sample)
    {
        const std::int32_t masked = out.groundMaskOf[cell];
        return masked < 0 || MaskBit(out.majorMasks[masked], sample);
    };

    // Whether a sample's ground triangle is coded absent: carved, or steep and neither covered nor swum. A link never names
    // one, since the search cannot stand there; its open sides stay, as slides start across them.
    const auto triangleAbsent = [&](int cell, std::uint32_t type)
    {
        const std::size_t slot = static_cast<std::size_t>(type) * kTrianglesPerType + cell;
        return !occupiedSlots[slot] || out.carvedSlots[slot] || (state.steep[slot] && !out.coveredSlots[slot] && out.moveClasses[slot] == 0);
    };
    const auto groundAbsent = [&](int cell, int sample)
    {
        return groundPieceAt(cell, sample) < 0 && triangleAbsent(cell, sampleTriangle[sample]);
    };

    // The node of a floor: its ground triangle on the triangle's largest piece at terrain level, else its layer piece;
    // kNoSurfaceNode for ground outside the largest piece of an absent triangle.
    const auto nodeOf = [&](std::size_t column, const SurfaceFloor& floor)
    {
        const int sampleX = static_cast<int>(column % kRasterSide);
        const int sampleZ = static_cast<int>(column / kRasterSide);
        const int cell = sampleZ / kRasterPerCell * kCellsPerAxis + sampleX / kRasterPerCell;
        const int sample = sampleZ % kRasterPerCell * kRasterPerCell + sampleX % kRasterPerCell;
        if (atTerrainLevel(column, floor.height))
        {
            const std::int32_t piece = groundPieceAt(cell, sample);
            return piece >= 0 ? static_cast<std::uint32_t>(kLayerNodeBase + piece)
                : groundNode(cell, sample) ? static_cast<std::uint32_t>(sampleTriangle[sample]) : kNoSurfaceNode;
        }
        return static_cast<std::uint32_t>(kLayerNodeBase + pieceOfSpan[floor.id - static_cast<std::int32_t>(columnCount)]);
    };

    const TileSurfaces unencoded = result;
    const auto encode = [&]()
    {
        result = unencoded;
        out.groundMasks.clear();
        out.majorMasks.clear();
        out.openSides.clear();
        out.pieces.clear();
        out.links.clear();
        out.linkGaps.clear();
        groundPiecesOf.assign(kTrianglesPerType, -1);
        groundPieceSamples.clear();

        // Terrain buried under stairs or a ramp can be a cliff that comes within step height of them, so that their floor counts
        // as ground there. A steep triangle walked only on such a floor takes the floor's slope instead of its own: that of the
        // plane fitted to the floor. It stays steep where the floor is more than step height from a walkable neighboring sample, and
        // where the floor covers only part of it; that part becomes layer pieces below.
        out.coveredSlots.assign(kTriangleSlotCount, false);
        std::vector<bool> partlyCoveredSlots(kTriangleSlotCount, false);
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
            if (!touchedCells[cell] || !occupiedSlots[slot]
                || !TriangleGradient(heightBytes, heightMinimum, heightScale, cell % kCellsPerAxis, cell / kCellsPerAxis, 1, type, gradientX, gradientZ)
                || gradientX * gradientX + gradientZ * gradientZ < steepGradientSquared)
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
                partlyCoveredSlots[slot] = covered > 0;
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
                gentle = floorX * floorX + floorZ * floorZ < steepGradientSquared;
            }
            out.coveredSlots[slot] = gentle;
            ++(gentle ? result.coveredTriangles : result.coveredSteepTriangles);
        }
        // Whether a walkable ground sample lies on the floor that covers part of its steep triangle. Only collision under the slope
        // limit raises a floor above the terrain (see addSpan), so that floor is walkable whatever the slope below it.
        const auto onCoveringFloor = [&](int cell, int sample)
        {
            const std::size_t column = columnOf(cell, sample);
            return partlyCoveredSlots[static_cast<std::size_t>(sampleTriangle[sample]) * kTrianglesPerType + cell] && !isSwum(column)
                && levelFloorOf(column) - base[column] > kCoveringFloorTolerance;
        };

        // Movement classes: a triangle takes the class most of its walkable samples have, water on a tie. A steep triangle that
        // is partly dry stays ground, since leaving the water there means climbing it.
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
                        gradientX, gradientZ) && gradientX * gradientX + gradientZ * gradientZ >= steepGradientSquared;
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

        // Ground masks: a cell needs one when a triangle it keeps is partly blocked. A triangle without a walkable sample
        // is carved. A triangle is one node and holds only its largest walkable piece; the others become layer pieces below,
        // as do the covered samples of a partly covered steep triangle, whose node holds only bare terrain, and corner samples.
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
            bool partial = out.cornerMaskOf[cell] >= 0;
            for (int type = 0; type < kTriangleTypeCount; ++type)
            {
                if (total[type] > 0 && walkable[type] == 0)
                {
                    out.carvedSlots[type * kTrianglesPerType + cell] = true;
                    ++result.carvedTriangles;
                }
                partial = partial || (walkable[type] > 0 && walkable[type] < total[type]) || partlyCoveredSlots[type * kTrianglesPerType + cell];
            }
            if (!partial)
            {
                continue;
            }
            SampleMask mask{};
            SampleMask own{}; // The samples a triangle's own node may hold.
            SampleMask major{};
            for (int sample = 0; sample < kCellSamples; ++sample)
            {
                if (groundWalk[columnOf(cell, sample)] && occupiedSlots[sampleTriangle[sample] * kTrianglesPerType + cell])
                {
                    SetMaskBit(mask, sample);
                    if (onCoveringFloor(cell, sample) || (out.IsCornerSample(cell, sample) && seamOnly.count(columnOf(cell, sample)) == 0))
                    {
                        --walkable[sampleTriangle[sample]];
                    }
                    else
                    {
                        SetMaskBit(own, sample);
                    }
                }
            }
            for (int type = 0; type < kTriangleTypeCount; ++type)
            {
                std::array<int, kCellSamples> piece{};
                piece.fill(-1);
                // On the stack: a cell holds at most kCellSamples pieces, and each sample is pushed once, so no flood allocates.
                std::array<int, kCellSamples> sizes;
                std::array<bool, kCellSamples> usable; // Whether the piece holds more than a corner sample.
                int pieceCount = 0;
                std::array<int, kCellSamples> stack;
                for (int start = 0; start < kCellSamples; ++start)
                {
                    if (sampleTriangle[start] != type || !MaskBit(own, start) || piece[start] >= 0)
                    {
                        continue;
                    }
                    const int number = pieceCount++;
                    sizes[number] = 0;
                    usable[number] = false;
                    int stackSize = 0;
                    stack[stackSize++] = start;
                    piece[start] = number;
                    while (stackSize > 0)
                    {
                        const int sample = stack[--stackSize];
                        ++sizes[number];
                        usable[number] = usable[number] || !out.IsCornerSample(cell, sample);
                        for (int side = 0; side < 4; ++side)
                        {
                            const int x = sample % kRasterPerCell + kSideX[side];
                            const int z = sample / kRasterPerCell + kSideZ[side];
                            const int next = z * kRasterPerCell + x;
                            if (x >= 0 && x < kRasterPerCell && z >= 0 && z < kRasterPerCell && sampleTriangle[next] == type
                                && MaskBit(own, next) && piece[next] < 0)
                            {
                                piece[next] = number;
                                stack[stackSize++] = next;
                            }
                        }
                    }
                }
                if (pieceCount == 0)
                {
                    continue;
                }
                int largest = 0;
                for (int number = 1; number < pieceCount; ++number)
                {
                    largest = usable[number] && (!usable[largest] || sizes[number] > sizes[largest]) ? number : largest;
                }
                if (pieceCount > 1)
                {
                    ++result.splitTriangles;
                    result.minorSamples += static_cast<std::size_t>(walkable[type] - sizes[largest]);
                }
                for (int sample = 0; sample < kCellSamples; ++sample)
                {
                    // A corner sample touches one other of its triangle at most, so the piece stays whole without it.
                    if (piece[sample] == largest && !out.IsCornerSample(cell, sample))
                    {
                        SetMaskBit(major, sample);
                    }
                }
            }
            // A corner sample still opens its triangle's side toward an absent one: only slides cross there, and those ignore nodes.
            const auto opens = [&](int sample, int other)
            {
                return MaskBit(major, sample) || (out.IsCornerSample(cell, sample) && triangleAbsent(cell, sampleTriangle[other]));
            };
            std::uint8_t open = 0;
            for (int sample = 0; sample < kCellSamples; ++sample)
            {
                const int x = sample % kRasterPerCell;
                const int z = sample / kRasterPerCell;
                for (int side = 0; side < 2; ++side)
                {
                    const int next = sample + (side == 0 ? 1 : kRasterPerCell);
                    if ((side == 0 ? x + 1 : z + 1) >= kRasterPerCell || !opens(sample, next) || !opens(next, sample))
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
        pieceOfSpan.assign(spans.size(), -1);
        std::array<std::vector<SurfaceFloor>, kCellSamples> cellFloors;
        std::vector<std::pair<int, int>> entries; // Sample and floor index of each floor away from terrain level.
        std::vector<int> entryParent;
        std::vector<std::int32_t> pieceOfRoot; // Indexed by entry: a map per layered cell cost several allocations per cell.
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
            pieceOfRoot.assign(entries.size(), -1);
            for (std::size_t index = 0; index < entries.size(); ++index)
            {
                const int sample = entries[index].first;
                const SurfaceFloor& floor = cellFloors[sample][entries[index].second];
                std::int32_t& number = pieceOfRoot[entryRoot(static_cast<int>(index))];
                if (number < 0)
                {
                    number = static_cast<std::int32_t>(out.pieces.size());
                    LayerPiece added;
                    added.cell = cell;
                    added.low = floor.height;
                    added.component = componentNumber[findRoot(floor.id)];
                    out.pieces.push_back(added);
                }
                LayerPiece& piece = out.pieces[number];
                SetMaskBit(piece.mask, sample);
                piece.low = std::min(piece.low, floor.height);
                ++piece.samples;
                piece.swimSamples += (spans[floor.id - static_cast<std::int32_t>(columnCount)].flags & kSpanSwimTop) != 0 ? 1 : 0;
                pieceOfSpan[floor.id - static_cast<std::int32_t>(columnCount)] = number;
            }
        }
        for (LayerPiece& piece : out.pieces)
        {
            piece.moveClass = piece.swimSamples * 2 >= piece.samples ? 1 : 0;
            result.swimPieces += piece.moveClass;
        }

        // The ground outside its triangle's largest piece becomes layer pieces too, so that no connection through it is lost: joined
        // where neighboring samples of the cell connect, among triangles of one movement class. Nobody stands on an absent triangle,
        // but for the floor covering part of it.
        result.groundPieces = 0;
        std::array<SurfaceFloor, kCellSamples> groundFloors{};
        for (int cell = 0; cell < kTrianglesPerType; ++cell)
        {
            const std::int32_t masked = out.groundMaskOf[cell];
            if (masked < 0 || out.groundMasks[masked] == out.majorMasks[masked])
            {
                continue;
            }
            std::array<std::int32_t, kCellSamples> pieceAt;
            pieceAt.fill(-1);
            std::array<std::uint8_t, kCellSamples> loose{};
            bool any = false;
            for (int sample = 0; sample < kCellSamples; ++sample)
            {
                if (!MaskBit(out.groundMasks[masked], sample) || MaskBit(out.majorMasks[masked], sample)
                    || (groundAbsent(cell, sample) && !onCoveringFloor(cell, sample)))
                {
                    continue;
                }
                const std::size_t column = columnOf(cell, sample);
                floorsOf(column, here);
                for (const SurfaceFloor& floor : here)
                {
                    if (atTerrainLevel(column, floor.height))
                    {
                        groundFloors[sample] = floor;
                        loose[sample] = 1;
                        any = true;
                    }
                }
            }
            if (!any)
            {
                continue;
            }
            std::array<int, kCellSamples> stack;
            for (int start = 0; start < kCellSamples; ++start)
            {
                if (!loose[start] || pieceAt[start] >= 0)
                {
                    continue;
                }
                const auto number = static_cast<std::int32_t>(out.pieces.size());
                LayerPiece piece;
                piece.cell = cell;
                piece.low = groundFloors[start].height;
                piece.component = componentNumber[findRoot(groundFloors[start].id)];
                piece.moveClass = out.moveClasses[sampleTriangle[start] * kTrianglesPerType + cell];
                int stackSize = 0;
                stack[stackSize++] = start;
                pieceAt[start] = number;
                while (stackSize > 0)
                {
                    const int sample = stack[--stackSize];
                    SetMaskBit(piece.mask, sample);
                    ClearMaskBit(out.groundMasks[masked], sample);
                    piece.low = std::min(piece.low, groundFloors[sample].height);
                    ++piece.samples;
                    for (int side = 0; side < 4; ++side)
                    {
                        const int x = sample % kRasterPerCell + kSideX[side];
                        const int z = sample / kRasterPerCell + kSideZ[side];
                        const int next = z * kRasterPerCell + x;
                        if (x >= 0 && x < kRasterPerCell && z >= 0 && z < kRasterPerCell && loose[next] && pieceAt[next] < 0
                            && std::abs(groundFloors[next].height - groundFloors[sample].height) <= step
                            && out.moveClasses[sampleTriangle[next] * kTrianglesPerType + cell] == piece.moveClass)
                        {
                            pieceAt[next] = number;
                            stack[stackSize++] = next;
                        }
                    }
                }
                out.pieces.push_back(piece);
                ++result.groundPieces;
            }
            groundPiecesOf[cell] = static_cast<std::int32_t>(groundPieceSamples.size());
            groundPieceSamples.push_back(pieceAt);
        }
        result.pieces = out.pieces.size();

        // Links: neighboring samples whose floors connect, unless both are on ground triangles, between different nodes. Those that
        // cross outside their ground triangle come last, so that two nodes keep one only where no other crossing joins them.
        std::vector<LayerLink> outsideLinks;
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
                    const int neighborX = sampleX + kSideX[side];
                    const int neighborZ = sampleZ + kSideZ[side];
                    const int neighborCell = neighborZ / kRasterPerCell * kCellsPerAxis + neighborX / kRasterPerCell;
                    // Links between two ground triangles are implicit.
                    if (!layered[column] && !layered[neighbor] && groundPiecesOf[cell] < 0 && groundPiecesOf[neighborCell] < 0)
                    {
                        continue;
                    }
                    floorsOf(column, here);
                    floorsOf(neighbor, there);
                    for (const SurfaceFloor& floor : here)
                    {
                        const int match = matchFloor(there, floor.height);
                        if (match < 0)
                        {
                            continue;
                        }
                        const std::uint32_t source = nodeOf(column, floor);
                        const std::uint32_t target = nodeOf(neighbor, there[match]);
                        if (source == kNoSurfaceNode || target == kNoSurfaceNode || (cell == neighborCell && source == target)
                            || (source < static_cast<std::uint32_t>(kLayerNodeBase) && target < static_cast<std::uint32_t>(kLayerNodeBase)))
                        {
                            continue;
                        }
                        const auto sampleOf = [](int x, int z)
                        {
                            return z % kRasterPerCell * kRasterPerCell + x % kRasterPerCell;
                        };
                        if ((source < static_cast<std::uint32_t>(kLayerNodeBase) && groundAbsent(cell, sampleOf(sampleX, sampleZ)))
                            || (target < static_cast<std::uint32_t>(kLayerNodeBase) && groundAbsent(neighborCell, sampleOf(neighborX, neighborZ))))
                        {
                            ++result.unreachableLinks;
                            continue;
                        }
                        const auto direction = static_cast<std::uint8_t>(cell == neighborCell ? 0 : side + 1);
                        const auto reverse = static_cast<std::uint8_t>(cell == neighborCell ? 0 : side + 3);
                        const auto sample = static_cast<std::uint8_t>(sampleZ % kRasterPerCell * kRasterPerCell + sampleX % kRasterPerCell);
                        const auto neighborSample = static_cast<std::uint8_t>(neighborZ % kRasterPerCell * kRasterPerCell + neighborX % kRasterPerCell);
                        const std::uint32_t sourceCrossing = LinkCrossingTriangle(source, sample, kSideX[side] * 0.5, kSideZ[side] * 0.5);
                        const std::uint32_t targetCrossing = LinkCrossingTriangle(target, neighborSample, -kSideX[side] * 0.5, -kSideZ[side] * 0.5);
                        if ((sourceCrossing != source && triangleAbsent(cell, sourceCrossing))
                            || (targetCrossing != target && triangleAbsent(neighborCell, targetCrossing)))
                        {
                            ++result.unreachableLinks;
                            continue;
                        }
                        std::vector<LayerLink>& links = sourceCrossing == source && targetCrossing == target ? out.links : outsideLinks;
                        links.push_back({cell, source, direction, false, target, sample});
                        links.push_back({neighborCell, target, reverse, false, source, neighborSample});
                    }
                }
            }
        }
        out.links.insert(out.links.end(), outsideLinks.begin(), outsideLinks.end());
        const auto linkKey = [](const LayerLink& link)
        {
            return std::make_tuple(link.cell, link.source, link.direction, link.target);
        };
        std::stable_sort(out.links.begin(), out.links.end(), [&](const LayerLink& a, const LayerLink& b) { return linkKey(a) < linkKey(b); });
        out.links.erase(std::unique(out.links.begin(), out.links.end(),
            [&](const LayerLink& a, const LayerLink& b) { return linkKey(a) == linkKey(b); }), out.links.end());
    };

    // Find the link gaps, once the pieces and links are final.
    const auto findLinkGaps = [&]()
    {
        // Linked nodes touch wherever they hold neighboring samples, except where the step between their floors is too high.
        const auto heldNode = [&](std::size_t column, const SurfaceFloor& floor)
        {
            const std::uint32_t node = nodeOf(column, floor);
            const std::size_t sample = column / kRasterSide % kRasterPerCell * kRasterPerCell + column % kRasterPerCell;
            return node == kNoSurfaceNode ? static_cast<std::uint32_t>(sampleTriangle[sample]) : node;
        };
        // Each cell's run of the sorted links. A gap needs the link between its nodes, so each floor looks up its node's few links
        // once, instead of searching all the tile's links for every pair of floors: hundreds of millions of searches on stacked tiles.
        std::vector<std::size_t> linkStart(kTrianglesPerType + 1, 0);
        for (const LayerLink& link : out.links)
        {
            ++linkStart[link.cell + 1];
        }
        for (int cell = 0; cell < kTrianglesPerType; ++cell)
        {
            linkStart[cell + 1] += linkStart[cell];
        }
        // The links of a cell from a node in a direction, as a range of out.links.
        const auto linksFrom = [&](int cell, std::uint32_t source, std::uint8_t direction)
        {
            const auto begin = out.links.begin() + static_cast<std::ptrdiff_t>(linkStart[cell]);
            const auto end = out.links.begin() + static_cast<std::ptrdiff_t>(linkStart[cell + 1]);
            const LayerLink probe{cell, source, direction};
            const auto range = std::equal_range(begin, end, probe,
                [](const LayerLink& a, const LayerLink& b) { return std::tie(a.source, a.direction) < std::tie(b.source, b.direction); });
            return std::make_pair(static_cast<std::size_t>(range.first - out.links.begin()), static_cast<std::size_t>(range.second - out.links.begin()));
        };
        const auto linksTo = [&](const std::pair<std::size_t, std::size_t>& range, std::uint32_t target)
        {
            for (std::size_t index = range.first; index < range.second; ++index)
            {
                if (out.links[index].target == target)
                {
                    return true;
                }
            }
            return false;
        };
        std::vector<std::uint32_t> heldHere;
        std::vector<std::uint32_t> heldThere;
        std::vector<std::pair<std::size_t, std::size_t>> linksHere;
        std::vector<std::pair<std::size_t, std::size_t>> linksThere;
        for (std::size_t column = 0; column < columnCount; ++column)
        {
            for (int side = 0; side < 2; ++side)
            {
                if (side == 0 ? column % kRasterSide + 1 >= kRasterSide : column + kRasterSide >= columnCount)
                {
                    continue;
                }
                const std::size_t neighbor = side == 0 ? column + 1 : column + kRasterSide;
                const int cell = static_cast<int>(cellOf(column));
                const int neighborCell = static_cast<int>(cellOf(neighbor));
                if (!layered[column] && !layered[neighbor] && groundPiecesOf[cell] < 0 && groundPiecesOf[neighborCell] < 0)
                {
                    continue;
                }
                floorsOf(column, here);
                floorsOf(neighbor, there);
                const auto forward = static_cast<std::uint8_t>(cell == neighborCell ? 0 : side + 1);
                const auto backward = static_cast<std::uint8_t>(cell == neighborCell ? 0 : side + 3);
                const auto sample = static_cast<std::uint8_t>(column / kRasterSide % kRasterPerCell * kRasterPerCell + column % kRasterPerCell);
                const auto neighborSample = static_cast<std::uint8_t>(neighbor / kRasterSide % kRasterPerCell * kRasterPerCell + neighbor % kRasterPerCell);
                heldHere.clear();
                linksHere.clear();
                bool linked = false; // Without a link from either side, no pair of floors can make a gap: skip comparing them.
                for (const SurfaceFloor& floor : here)
                {
                    heldHere.push_back(heldNode(column, floor));
                    linksHere.push_back(linksFrom(cell, heldHere.back(), forward));
                    linked = linked || linksHere.back().first < linksHere.back().second;
                }
                heldThere.clear();
                linksThere.clear();
                for (const SurfaceFloor& other : there)
                {
                    heldThere.push_back(heldNode(neighbor, other));
                    linksThere.push_back(linksFrom(neighborCell, heldThere.back(), backward));
                    linked = linked || linksThere.back().first < linksThere.back().second;
                }
                if (!linked)
                {
                    continue;
                }
                for (std::size_t floor = 0; floor < here.size(); ++floor)
                {
                    for (std::size_t other = 0; other < there.size(); ++other)
                    {
                        if (std::abs(here[floor].height - there[other].height) <= step)
                        {
                            continue;
                        }
                        if (linksTo(linksHere[floor], heldThere[other]))
                        {
                            out.linkGaps.push_back({cell, heldHere[floor], static_cast<std::uint8_t>(side + 1), false, heldThere[other], sample});
                        }
                        if (linksTo(linksThere[other], heldHere[floor]))
                        {
                            out.linkGaps.push_back({neighborCell, heldThere[other], static_cast<std::uint8_t>(side + 3), false, heldHere[floor], neighborSample});
                        }
                    }
                }
            }
        }
        out.links.shrink_to_fit();
    };

    // The encoding is coarser than the samples: ground triangles open no side through the corner of a cell. So a narrow floor that
    // connects its surroundings sample by sample may not do so once encoded. Encode the tile without the clearance and with it,
    // compare which triangles and pieces connect, and return their floors to the cells where it broke.
    struct NodeGraph
    {
        std::vector<std::uint8_t> present;
        std::vector<std::int32_t> first;
        std::vector<std::int32_t> targets;
    };
    // The walking connections between a tile's ground triangles, as slots, and its pieces, numbered after them.
    const auto connect = [&]()
    {
        NodeGraph graph;
        graph.present.assign(kTriangleSlotCount + out.pieces.size(), 1);
        for (int slot = 0; slot < kTriangleSlotCount; ++slot)
        {
            graph.present[slot] = occupiedSlots[slot] && !out.carvedSlots[slot]
                && (!steep[slot] || out.coveredSlots[slot] || out.moveClasses[slot] > 0) ? 1 : 0;
        }
        std::vector<std::pair<std::int32_t, std::int32_t>> edges;
        const auto add = [&](std::int32_t from, std::int32_t to)
        {
            if (graph.present[from] && graph.present[to])
            {
                edges.emplace_back(from, to);
            }
        };
        for (int cell = 0; cell < kTrianglesPerType; ++cell)
        {
            const std::int32_t masked = out.groundMaskOf[cell];
            for (int type = 0; type < kTriangleTypeCount; ++type)
            {
                const int slot = type * kTrianglesPerType + cell;
                const int next = (type + 1) % kTriangleTypeCount * kTrianglesPerType + cell;
                if (masked < 0 || ((out.openSides[masked] >> (4 + type)) & 1) != 0)
                {
                    add(slot, next);
                    add(next, slot);
                }
                const int x = cell % kCellsPerAxis + kSideX[type];
                const int z = cell / kCellsPerAxis + kSideZ[type];
                if (x >= 0 && x < kCellsPerAxis && z >= 0 && z < kCellsPerAxis)
                {
                    const int neighbor = z * kCellsPerAxis + x;
                    const int facing = (type + 2) % kTriangleTypeCount;
                    const std::int32_t other = out.groundMaskOf[neighbor];
                    if (masked >= 0 ? ((out.openSides[masked] >> type) & 1) != 0 : other < 0 || ((out.openSides[other] >> facing) & 1) != 0)
                    {
                        add(slot, facing * kTrianglesPerType + neighbor);
                    }
                }
            }
        }
        for (const LayerLink& link : out.links)
        {
            const int cell = link.direction == 0 ? link.cell
                : link.cell + kSideZ[link.direction - 1] * kCellsPerAxis + kSideX[link.direction - 1];
            const auto node = [&](std::uint32_t number, int where)
            {
                return number < static_cast<std::uint32_t>(kLayerNodeBase) ? static_cast<std::int32_t>(number) * kTrianglesPerType + where
                    : static_cast<std::int32_t>(number) - kLayerNodeBase + kTriangleSlotCount;
            };
            add(node(link.source, link.cell), node(link.target, cell));
        }
        graph.first.assign(graph.present.size() + 1, 0);
        for (const auto& edge : edges)
        {
            ++graph.first[edge.first + 1];
        }
        for (std::size_t node = 0; node < graph.present.size(); ++node)
        {
            graph.first[node + 1] += graph.first[node];
        }
        std::vector<std::int32_t> next(graph.first.begin(), graph.first.end() - 1);
        graph.targets.resize(edges.size());
        for (const auto& edge : edges)
        {
            graph.targets[next[edge.first]++] = edge.second;
        }
        return graph;
    };
    encode();
    if (std::any_of(margin.begin(), margin.end(), [](const MarginFloor& floor) { return !floor.kept; }))
    {
        const NodeGraph wide = connect(); // The graph without the clearance.
        const std::vector<std::int32_t> widePieceOfSpan = pieceOfSpan;
        const std::vector<std::int32_t> wideGroundPiecesOf = groundPiecesOf;
        const std::vector<std::array<std::int32_t, kCellSamples>> wideGroundPieceSamples = groundPieceSamples;
        const std::vector<std::int32_t> wideGroundMaskOf = out.groundMaskOf;
        const std::vector<SampleMask> wideMajorMasks = out.majorMasks;
        std::vector<int> cellOfNode(wide.present.size());
        for (std::size_t node = 0; node < cellOfNode.size(); ++node)
        {
            cellOfNode[node] = node < static_cast<std::size_t>(kTriangleSlotCount) ? static_cast<int>(node) % kTrianglesPerType
                : out.pieces[node - kTriangleSlotCount].cell;
        }
        // The border samples on a node of the ground, which must stay on one for the tile to join its neighbors the same.
        std::vector<std::pair<int, int>> borderNodes;
        const auto isGroundNode = [&](int cell, int sample)
        {
            return groundWalk[columnOf(cell, sample)] && (groundNode(cell, sample) || groundPieceAt(cell, sample) >= 0);
        };
        for (int side = 0; side < 4; ++side)
        {
            for (int k = 0; k < kRasterSide; ++k)
            {
                const int along = k / kRasterPerCell;
                const int cell = side == 0 ? along * kCellsPerAxis + kCellsPerAxis - 1 : side == 1 ? (kCellsPerAxis - 1) * kCellsPerAxis + along
                    : side == 2 ? along * kCellsPerAxis : along;
                const int sample = EdgeSample(side, k % kRasterPerCell);
                if (isGroundNode(cell, sample))
                {
                    borderNodes.emplace_back(cell, sample);
                }
            }
        }
        std::vector<std::uint8_t> restoredCells(kTrianglesPerType, 0);
        std::vector<int> hops;
        std::vector<std::uint32_t> remainFirst;
        std::vector<std::pair<std::int32_t, std::int32_t>> remainItems;
        std::vector<std::uint8_t> seen;
        while (true)
        {
            dropMargin(true);
            encode();
            const NodeGraph narrow = connect();

            // Where each node of the wide graph remains: the nodes that hold what is left of its samples. Flat, as pairs of a wide node
            // and a narrow one, those of wide node n from remainItems[remainFirst[n]] up to remainFirst[n + 1]: a list per node cost
            // an allocation per node on every pass.
            remainItems.clear();
            seen.assign(out.pieces.size(), 0);
            for (std::size_t span = 0; span < pieceOfSpan.size(); ++span)
            {
                if (pieceOfSpan[span] >= 0 && !seen[pieceOfSpan[span]])
                {
                    seen[pieceOfSpan[span]] = 1;
                    remainItems.emplace_back(kTriangleSlotCount + widePieceOfSpan[span], kTriangleSlotCount + pieceOfSpan[span]);
                }
            }
            for (int cell = 0; cell < kTrianglesPerType; ++cell)
            {
                const std::int32_t masked = out.groundMaskOf[cell];
                if (masked < 0)
                {
                    for (int type = 0; type < kTriangleTypeCount; ++type)
                    {
                        const int slot = type * kTrianglesPerType + cell;
                        if (narrow.present[slot])
                        {
                            remainItems.emplace_back(slot, slot);
                        }
                    }
                    continue;
                }
                const std::int32_t wideMasked = wideGroundMaskOf[cell];
                const std::int32_t widePieces = wideGroundPiecesOf[cell];
                const std::size_t firstItem = remainItems.size();
                for (int sample = 0; sample < kCellSamples; ++sample)
                {
                    const int slot = sampleTriangle[sample] * kTrianglesPerType + cell;
                    const std::int32_t piece = groundPieceAt(cell, sample);
                    const std::int32_t widePiece = widePieces < 0 ? -1 : wideGroundPieceSamples[widePieces][sample];
                    const std::int32_t to = piece >= 0 ? kTriangleSlotCount + piece
                        : MaskBit(out.majorMasks[masked], sample) && narrow.present[slot] ? slot : -1;
                    const std::int32_t from = widePiece >= 0 ? kTriangleSlotCount + widePiece
                        : (wideMasked < 0 || MaskBit(wideMajorMasks[wideMasked], sample)) && wide.present[slot] ? slot : -1;
                    const std::pair<std::int32_t, std::int32_t> item(from, to);
                    if (from >= 0 && to >= 0
                        && std::find(remainItems.begin() + static_cast<std::ptrdiff_t>(firstItem), remainItems.end(), item) == remainItems.end())
                    {
                        remainItems.push_back(item);
                    }
                }
            }
            std::sort(remainItems.begin(), remainItems.end());
            remainFirst.assign(wide.present.size() + 1, 0);
            for (const auto& item : remainItems)
            {
                ++remainFirst[item.first + 1];
            }
            for (std::size_t node = 1; node < remainFirst.size(); ++node)
            {
                remainFirst[node] += remainFirst[node - 1];
            }
            const auto remainOf = [&](std::int32_t node)
            {
                return remainFirst[node] == remainFirst[node + 1] ? std::int32_t{-1} : remainItems[remainFirst[node]].second;
            };

            // Every node of the wide graph that is gone belongs to the nearest one that remains.
            std::vector<std::int32_t> owner(wide.present.size(), -1);
            std::vector<std::int32_t> previous(wide.present.size(), -1);
            std::vector<int> depth(wide.present.size(), 0);
            std::vector<std::int32_t> order;
            for (std::size_t node = 0; node < wide.present.size(); ++node)
            {
                if (wide.present[node])
                {
                    owner[node] = remainOf(static_cast<std::int32_t>(node));
                    if (owner[node] >= 0)
                    {
                        order.push_back(static_cast<std::int32_t>(node));
                    }
                }
            }
            for (std::size_t item = 0; item < order.size(); ++item)
            {
                const std::int32_t node = order[item];
                for (std::int32_t edge = wide.first[node]; edge < wide.first[node + 1]; ++edge)
                {
                    const std::int32_t next = wide.targets[edge];
                    if (owner[next] < 0)
                    {
                        owner[next] = owner[node];
                        previous[next] = node;
                        depth[next] = depth[node] + 1;
                        order.push_back(next);
                    }
                }
            }
            std::vector<std::int32_t> search;
            hops.assign(narrow.present.size(), -1);
            const auto isNear = [&](std::int32_t from, std::int32_t to, int limit)
            {
                bool found = from == to;
                search.assign(1, from);
                hops[from] = 0;
                for (std::size_t item = 0; item < search.size() && !found; ++item)
                {
                    const std::int32_t node = search[item];
                    for (std::int32_t edge = narrow.first[node]; edge < narrow.first[node + 1] && !found && hops[node] < limit; ++edge)
                    {
                        const std::int32_t next = narrow.targets[edge];
                        found = next == to;
                        if (hops[next] < 0)
                        {
                            hops[next] = hops[node] + 1;
                            search.push_back(next);
                        }
                    }
                }
                for (const std::int32_t node : search)
                {
                    hops[node] = -1;
                }
                return found;
            };
            std::vector<std::uint8_t> broken(kTrianglesPerType, 0);
            for (std::int32_t node = 0; node < static_cast<std::int32_t>(wide.present.size()); ++node)
            {
                if (owner[node] < 0)
                {
                    continue;
                }
                for (std::uint32_t index = remainFirst[node] + 1; index < remainFirst[node + 1]; ++index)
                {
                    broken[cellOfNode[node]] |= isNear(remainItems[remainFirst[node]].second, remainItems[index].second, kClearanceDetour) ? 0 : 1;
                }
                for (std::int32_t edge = wide.first[node]; edge < wide.first[node + 1]; ++edge)
                {
                    const std::int32_t next = wide.targets[edge];
                    if (next < node || isNear(owner[node], owner[next], depth[node] + depth[next] + 1 + kClearanceDetour))
                    {
                        continue;
                    }
                    for (const std::int32_t end : {node, next})
                    {
                        for (std::int32_t at = end; at >= 0; at = previous[at])
                        {
                            broken[cellOfNode[at]] = 1;
                        }
                    }
                }
            }
            for (const auto& [cell, sample] : borderNodes)
            {
                broken[cell] |= isGroundNode(cell, sample) ? 0 : 1;
            }
            bool changed = false;
            for (MarginFloor& floor : margin)
            {
                const std::size_t cell = cellOf(floor.column);
                if (broken[cell] && !floor.kept)
                {
                    floor.kept = true;
                    changed = true;
                    restoredCells[cell] = 1;
                }
            }
            if (!changed)
            {
                break;
            }
        }
        result.restoredCells = static_cast<std::size_t>(std::count(restoredCells.begin(), restoredCells.end(), std::uint8_t{1}));
    }
    for (const MarginFloor& floor : margin)
    {
        ++(floor.kept ? result.narrowFloors : result.marginFloors);
    }

    // Most ground pieces are scraps that lead nowhere or double another way, and each one costs data and search time. Drop those
    // whose neighbors all connect without them within kClearanceDetour more steps, smallest first, and return their samples to the
    // ground mask: walkable, but no place of their own.
    const auto dropUnneededPieces = [&]()
    {
        const auto firstPiece = static_cast<std::int32_t>(out.pieces.size() - result.groundPieces);
        const NodeGraph graph = connect();
        std::vector<std::uint8_t> dropped(graph.present.size(), 0);
        std::vector<std::int32_t> candidates;
        for (auto piece = firstPiece; piece < static_cast<std::int32_t>(out.pieces.size()); ++piece)
        {
            // A piece on the tile's border may lead into the next tile, which is not known here.
            const int cellX = out.pieces[piece].cell % kCellsPerAxis;
            const int cellZ = out.pieces[piece].cell / kCellsPerAxis;
            bool border = false;
            for (int k = 0; k < kRasterPerCell; ++k)
            {
                border = border || (cellX == kCellsPerAxis - 1 && MaskBit(out.pieces[piece].mask, EdgeSample(0, k)))
                    || (cellZ == kCellsPerAxis - 1 && MaskBit(out.pieces[piece].mask, EdgeSample(1, k)))
                    || (cellX == 0 && MaskBit(out.pieces[piece].mask, EdgeSample(2, k))) || (cellZ == 0 && MaskBit(out.pieces[piece].mask, EdgeSample(3, k)));
            }
            if (!border)
            {
                candidates.push_back(piece);
            }
        }
        std::stable_sort(candidates.begin(), candidates.end(),
            [&](std::int32_t a, std::int32_t b) { return out.pieces[a].samples < out.pieces[b].samples; });

        std::vector<std::int32_t> neighbors;
        std::vector<std::int32_t> search;
        std::vector<int> hops(graph.present.size(), -1);
        const auto isNeeded = [&](std::int32_t node)
        {
            neighbors.clear();
            for (std::int32_t edge = graph.first[node]; edge < graph.first[node + 1]; ++edge)
            {
                const std::int32_t next = graph.targets[edge];
                if (!dropped[next] && std::find(neighbors.begin(), neighbors.end(), next) == neighbors.end())
                {
                    neighbors.push_back(next);
                }
            }
            bool needed = false;
            for (std::size_t from = 0; from + 1 < neighbors.size() && !needed; ++from)
            {
                search.assign(1, neighbors[from]);
                hops[neighbors[from]] = 0;
                for (std::size_t item = 0; item < search.size() && hops[search[item]] < 2 + kClearanceDetour; ++item)
                {
                    for (std::int32_t edge = graph.first[search[item]]; edge < graph.first[search[item] + 1]; ++edge)
                    {
                        const std::int32_t next = graph.targets[edge];
                        if (next != node && !dropped[next] && hops[next] < 0)
                        {
                            hops[next] = hops[search[item]] + 1;
                            search.push_back(next);
                        }
                    }
                }
                for (std::size_t to = from + 1; to < neighbors.size(); ++to)
                {
                    needed = needed || hops[neighbors[to]] < 0;
                }
                for (const std::int32_t reachedNode : search)
                {
                    hops[reachedNode] = -1;
                }
            }
            return needed;
        };
        // Return a piece's samples to its cell's ground mask, unless that would change the piece a triangle's own node holds. Those on
        // an absent triangle stay out of it: a floor covering part of a steep triangle blocks slides.
        const auto returnSamples = [&](const LayerPiece& piece)
        {
            const std::int32_t masked = out.groundMaskOf[piece.cell];
            SampleMask mask = out.groundMasks[masked];
            std::array<bool, kTriangleTypeCount> changed{};
            for (int sample = 0; sample < kCellSamples; ++sample)
            {
                if (MaskBit(piece.mask, sample) && !triangleAbsent(piece.cell, sampleTriangle[sample]))
                {
                    SetMaskBit(mask, sample);
                    changed[sampleTriangle[sample]] = true;
                }
            }
            for (int type = 0; type < kTriangleTypeCount; ++type)
            {
                if (!changed[type])
                {
                    continue;
                }
                const SampleMask largest = LargestMaskPiece(mask.data(), type);
                bool held = false;
                for (int sample = 0; sample < kCellSamples; ++sample)
                {
                    if (sampleTriangle[sample] == type && MaskBit(out.majorMasks[masked], sample))
                    {
                        held = MaskBit(largest, sample); // The own piece is connected, so one sample tells for all.
                        break;
                    }
                }
                if (!held)
                {
                    return false;
                }
            }
            out.groundMasks[masked] = mask;
            return true;
        };
        // Dropping a piece can leave the next one leading nowhere, so go on until none is dropped.
        for (bool changed = true; changed;)
        {
            changed = false;
            for (const std::int32_t piece : candidates)
            {
                if (!dropped[kTriangleSlotCount + piece] && !isNeeded(kTriangleSlotCount + piece) && returnSamples(out.pieces[piece]))
                {
                    dropped[kTriangleSlotCount + piece] = 1;
                    changed = true;
                }
            }
        }

        std::vector<std::int32_t> number(out.pieces.size(), -1);
        std::int32_t kept = 0;
        for (std::size_t piece = 0; piece < out.pieces.size(); ++piece)
        {
            if (!dropped[kTriangleSlotCount + piece])
            {
                number[piece] = kept;
                out.pieces[kept++] = out.pieces[piece];
            }
        }
        result.droppedPieces = out.pieces.size() - static_cast<std::size_t>(kept);
        result.groundPieces -= result.droppedPieces;
        out.pieces.resize(kept);
        result.pieces = out.pieces.size();
        const auto renumber = [&](std::uint32_t& node)
        {
            const std::int32_t to = IsPieceNode(node) ? number[node - kLayerNodeBase] : 0;
            node = IsPieceNode(node) && to >= 0 ? static_cast<std::uint32_t>(kLayerNodeBase + to) : node;
            return to >= 0;
        };
        out.links.erase(std::remove_if(out.links.begin(), out.links.end(),
            [&](LayerLink& link) { return !renumber(link.source) || !renumber(link.target); }), out.links.end());
        for (std::array<std::int32_t, kCellSamples>& samples : groundPieceSamples)
        {
            for (std::int32_t& piece : samples)
            {
                piece = piece < 0 ? piece : number[piece];
            }
        }
    };
    dropUnneededPieces();
    findLinkGaps();

    // A flight point is reached on the node nearest to it on its floor: its own sample may have been peeled off or have no node. A
    // transport is boarded from the nearest floor about level with its deck, never from the water around it.
    for (const FlightSeed& seed : seeds)
    {
        const double pointX = (seed.worldY - originX) / kRasterStep - 0.5;
        const double pointZ = (seed.worldX - originZ) / kRasterStep - 0.5;
        const int reach = static_cast<int>((seed.dock ? kDockReach : kFlightPointReach) / kRasterStep);
        const int middleX = static_cast<int>(std::lround(pointX));
        const int middleZ = static_cast<int>(std::lround(pointZ));
        double nearest = std::numeric_limits<double>::infinity();
        FlightFloor place;
        for (int sampleZ = std::max(0, middleZ - reach); sampleZ <= std::min(kRasterSide - 1, middleZ + reach); ++sampleZ)
        {
            for (int sampleX = std::max(0, middleX - reach); sampleX <= std::min(kRasterSide - 1, middleX + reach); ++sampleX)
            {
                const double apart = std::hypot(sampleX - pointX, sampleZ - pointZ);
                if (apart > reach || apart >= nearest)
                {
                    continue;
                }
                const std::size_t column = static_cast<std::size_t>(sampleZ) * kRasterSide + sampleX;
                const int cell = sampleZ / kRasterPerCell * kCellsPerAxis + sampleX / kRasterPerCell;
                const int sample = sampleZ % kRasterPerCell * kRasterPerCell + sampleX % kRasterPerCell;
                // The runtime may put a ground sample on a cell's diagonal in either triangle.
                const bool diagonal = sampleX % kRasterPerCell == sampleZ % kRasterPerCell
                    || sampleX % kRasterPerCell + sampleZ % kRasterPerCell == kRasterPerCell - 1;
                floorsOf(column, here);
                for (const SurfaceFloor& floor : here)
                {
                    const double above = floor.height - seed.height;
                    const bool level = seed.dock ? above >= -kDockBelow && above <= kDockAbove && !(state.IsSwum(column) && atTerrainLevel(column, floor.height))
                        : std::abs(above) <= kStepHeight;
                    if (!level || isSlide(column, floor.height))
                    {
                        continue;
                    }
                    const std::uint32_t node = nodeOf(column, floor);
                    if (node == kNoSurfaceNode || (node < static_cast<std::uint32_t>(kLayerNodeBase) && (diagonal || groundAbsent(cell, sample))))
                    {
                        continue;
                    }
                    nearest = apart;
                    place = {seed.id, cell, sample, node, apart};
                }
            }
        }
        if (nearest < std::numeric_limits<double>::infinity())
        {
            out.flightFloors.push_back(place);
        }
    }

    // The component of each sample's walkable terrain-level floor, where slides start and land.
    out.cellComponents.assign(kTrianglesPerType, -1);
    out.sampleComponents.clear();
    std::array<std::int32_t, kCellSamples> cellSamples{};
    for (int cell = 0; cell < kTrianglesPerType; ++cell)
    {
        bool mixed = false;
        std::int32_t shared = -1;
        for (int sample = 0; sample < kCellSamples; ++sample)
        {
            const std::size_t column = columnOf(cell, sample);
            cellSamples[sample] = -1;
            if (!groundWalk[column])
            {
                continue;
            }
            floorsOf(column, here);
            for (const SurfaceFloor& floor : here)
            {
                if (atTerrainLevel(column, floor.height) && !isSlide(column, floor.height))
                {
                    cellSamples[sample] = componentNumber[findRoot(floor.id)];
                    break;
                }
            }
            if (cellSamples[sample] >= 0)
            {
                mixed = mixed || (shared >= 0 && shared != cellSamples[sample]);
                shared = shared < 0 ? cellSamples[sample] : shared;
            }
        }
        // A cell with samples of no component is mixed too, unless none has one.
        for (int sample = 0; sample < kCellSamples && shared >= 0 && !mixed; ++sample)
        {
            mixed = cellSamples[sample] < 0;
        }
        if (mixed)
        {
            out.cellComponents[cell] = -2 - static_cast<std::int32_t>(out.sampleComponents.size());
            out.sampleComponents.push_back(cellSamples);
        }
        else
        {
            out.cellComponents[cell] = shared;
        }
    }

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
            const int seamCell = sampleZ / kRasterPerCell * kCellsPerAxis + sampleX / kRasterPerCell;
            const int seamSample = sampleZ % kRasterPerCell * kRasterPerCell + sampleX % kRasterPerCell;
            for (const SurfaceFloor& floor : here)
            {
                const bool level = atTerrainLevel(column, floor.height);
                seam.floors.push_back({floor.height, componentNumber[findRoot(floor.id)], nodeOf(column, floor), level,
                    isSwum(column) && level, level && groundAbsent(seamCell, seamSample), triangleAbsent(seamCell, static_cast<std::uint32_t>(side))});
            }
        }
        seam.first[kRasterSide] = static_cast<std::uint32_t>(seam.floors.size());
    }

    timer.Mark(kStageEncoding);
    const std::string suffix = std::to_string(tileY) + "_" + std::to_string(tileX);
    if (result.blockedSamples > 0 && !obstacles.debugDirectory.empty())
    {
        WriteRasterBitmap(obstacles.debugDirectory / ("blocked_" + suffix + ".bin"), originX, originZ, bits);
    }
    if (!obstacles.debugFloors || obstacles.debugDirectory.empty())
    {
        return result;
    }

    // Floor dump for probing: a text header line, then per column, row-major by Z then X, a float32 ground height (NaN over a
    // terrain hole), a uint8 floor count, a uint8 LiquidClass, and per floor, bottom up, a float32 height and a uint32 component number.
    std::unordered_map<std::int32_t, std::uint32_t> componentNumbers;
    std::ofstream dump(obstacles.debugDirectory / ("surfaces_" + suffix + ".bin"), std::ios::binary);
    dump << "LNMSURFACES 2 " << FormatNumber(originX) << ' ' << FormatNumber(originZ) << ' ' << FormatNumber(kRasterStep) << ' '
        << kRasterSide << '\n';
    for (std::size_t column = 0; column < columnCount; ++column)
    {
        floorsOf(column, here);
        const auto count = static_cast<std::uint8_t>(std::min<std::size_t>(here.size(), 255));
        const std::uint8_t kind = liquidClass(column);
        dump.write(reinterpret_cast<const char*>(&ground[column]), sizeof(float));
        dump.write(reinterpret_cast<const char*>(&count), 1);
        dump.write(reinterpret_cast<const char*>(&kind), 1);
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
    std::ofstream mesh(obstacles.debugDirectory / ("surfaces_" + suffix + ".obj"));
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
// Terrain liquids.
//
// Each tile's liquid_<Y>_<X>.json holds the client's liquid layers: per terrain chunk, instances with a LiquidType ID, the
// 8x8 cells they cover and a surface height. A liquid cell is exactly a fine cell. Every raster sample under a surface is
// classed by its liquid type and depth.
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

/// Liquid types of the version.
struct LiquidRules
{
    std::unordered_map<long long, LiquidType> types;
};

/// Liquid use of one tile.
struct TileLiquids
{
    std::map<long long, std::size_t> typeCells; // Covered liquid cells by LiquidType ID.
    std::array<std::size_t, kLiquidClassCount> samples{}; // Raster samples under a surface, by class.
    std::size_t noGroundSamples = 0; // Samples covered by liquid where the terrain is absent.
};

// Read the liquid types. A type is a hazard when its name contains Magma or Lava or it applies a spell; no other column
// separates lava from the harmless fel and tar liquids (see docs/WORLD_FEATURES.md#inputs-found).
LiquidRules LoadLiquidRules(const fs::path& versionRoot)
{
    const CsvTable table = ReadCsv(versionRoot / "LiquidType-enUS.csv");
    const std::size_t id = table.Column("ID");
    const std::size_t name = table.Column("Name");
    const std::size_t spell = table.Column("SpellID");
    LiquidRules rules;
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

// Class every raster sample of a tile that lies under a liquid surface into columns.
TileLiquids ClassifyLiquids(const fs::path& terrainPath, int tileY, int tileX, const LiquidRules& rules, const std::vector<bool>& occupiedSlots,
    const std::vector<std::uint8_t>& heightBytes, double heightMinimum, double heightScale, LiquidColumns& columns)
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
    columns.classes.assign(static_cast<std::size_t>(kRasterSide) * kRasterSide, kLiquidNone);
    columns.surfaces.assign(columns.classes.size(), 0.0f);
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
                const LiquidClass kind = cell.hazard ? kLiquidHazard : depth < kSwimDepth ? kLiquidShallow : cell.deep ? kLiquidDeep : kLiquidSwim;
                ++result.samples[kind];
                const std::size_t column = static_cast<std::size_t>(cellZ * kRasterPerCell + sample / kRasterPerCell) * kRasterSide
                    + cellX * kRasterPerCell + sample % kRasterPerCell;
                columns.classes[column] = static_cast<std::uint8_t>(kind);
                columns.surfaces[column] = static_cast<float>(surface);
            }
        }
    }
    return result;
}

// Read the liquid files of the placed WMOs and bucket their groups by the tiles they cover. Each group is classed by its
// LiquidType like terrain liquid; a WMO's water has no deep mask, so it is never deep.
void LoadWmoLiquids(ObstacleSet& obstacles, const LiquidRules& rules)
{
    using Kind = JsonValue::Kind;
    std::map<long long, std::size_t> typeTiles;
    std::size_t wetTiles = 0;
    for (const WmoLiquidFile& file : obstacles.liquidFiles)
    {
        std::ifstream input(file.path, std::ios::binary);
        if (!input)
        {
            Fail("unable to open " + file.path.string());
        }
        const std::string text((std::istreambuf_iterator<char>(input)), std::istreambuf_iterator<char>());
        try
        {
            const JsonValue root = JsonParser(text).Parse();
            const double tileSize = root.Member("tileSize", Kind::Number).number;
            if (!(tileSize > 0.0))
            {
                Fail("non-positive liquid tile size");
            }
            for (const JsonValue& group : root.Member("groups", Kind::Array).items)
            {
                PlacedLiquid liquid;
                liquid.toTerrain = file.toTerrain;
                liquid.offset = file.offset;
                liquid.toNative = MatInverse(file.toTerrain);
                liquid.tileSize = tileSize;
                liquid.tilesX = static_cast<int>(group.Member("tilesX", Kind::Number).number);
                liquid.tilesY = static_cast<int>(group.Member("tilesY", Kind::Number).number);
                const std::vector<JsonValue>& corner = group.Member("corner", Kind::Array).items;
                const std::vector<JsonValue>& heights = group.Member("heights", Kind::Array).items;
                const std::vector<JsonValue>& tiles = group.Member("tiles", Kind::Array).items;
                if (liquid.tilesX <= 0 || liquid.tilesY <= 0 || corner.size() != 3
                    || heights.size() != static_cast<std::size_t>(liquid.tilesX + 1) * (liquid.tilesY + 1)
                    || tiles.size() != static_cast<std::size_t>(liquid.tilesX) * liquid.tilesY)
                {
                    Fail("liquid group " + group.Member("name", Kind::String).text + " has an inconsistent grid");
                }
                liquid.cornerX = corner[0].number;
                liquid.cornerY = corner[1].number;
                liquid.type = static_cast<long long>(group.Member("liquidType", Kind::Number).number);
                const auto type = rules.types.find(liquid.type);
                if (type == rules.types.end())
                {
                    Fail("liquid type " + std::to_string(liquid.type) + " missing from LiquidType-enUS.csv");
                }
                liquid.hazard = type->second.hazard;
                for (const JsonValue& height : heights)
                {
                    liquid.heights.push_back(static_cast<float>(height.number));
                }
                std::size_t wet = 0;
                for (const JsonValue& tile : tiles)
                {
                    const bool present = (static_cast<unsigned int>(tile.number) & kWmoLiquidTileEmpty) != kWmoLiquidTileEmpty;
                    liquid.wet.push_back(present ? 1 : 0);
                    wet += present ? 1 : 0;
                }
                if (wet == 0)
                {
                    continue;
                }
                typeTiles[liquid.type] += wet;
                wetTiles += wet;

                // The tiles whose raster the group's grid reaches.
                double minX = std::numeric_limits<double>::infinity();
                double maxX = -minX;
                double minZ = minX;
                double maxZ = -minX;
                const float low = *std::min_element(liquid.heights.begin(), liquid.heights.end());
                const float high = *std::max_element(liquid.heights.begin(), liquid.heights.end());
                for (int index = 0; index < 8; ++index)
                {
                    const Vec3 native{liquid.cornerX + (index & 1) * liquid.tilesX * tileSize, liquid.cornerY + (index >> 1 & 1) * liquid.tilesY * tileSize,
                        (index & 4) != 0 ? high : low};
                    const Vec3 point = MatApply(liquid.toTerrain, native);
                    minX = std::min(minX, point.x + liquid.offset.x);
                    maxX = std::max(maxX, point.x + liquid.offset.x);
                    minZ = std::min(minZ, point.z + liquid.offset.z);
                    maxZ = std::max(maxZ, point.z + liquid.offset.z);
                }
                const auto index = static_cast<std::uint32_t>(obstacles.liquids.size());
                obstacles.liquids.push_back(std::move(liquid));
                const int firstTileY = std::max(0, 31 - static_cast<int>(std::floor((maxX + kRasterStep) / kTileSize)));
                const int lastTileY = std::min(63, 31 - static_cast<int>(std::floor((minX - kRasterStep) / kTileSize)));
                const int firstTileX = std::max(0, 31 - static_cast<int>(std::floor((maxZ + kRasterStep) / kTileSize)));
                const int lastTileX = std::min(63, 31 - static_cast<int>(std::floor((minZ - kRasterStep) / kTileSize)));
                for (int tileY = firstTileY; tileY <= lastTileY; ++tileY)
                {
                    for (int tileX = firstTileX; tileX <= lastTileX; ++tileX)
                    {
                        obstacles.tileLiquids[tileY * 64 + tileX].push_back(index);
                    }
                }
            }
        }
        catch (const std::exception& exception)
        {
            Fail(file.path.string() + ": " + exception.what());
        }
    }
    std::cout << "WMO liquids: " << obstacles.liquids.size() << " groups, " << wetTiles << " wet tiles\n";
    for (const auto& [type, tiles] : typeTiles)
    {
        const LiquidType& row = rules.types.at(type);
        std::cout << "  " << type << " " << row.name << ": " << (row.hazard ? "hazard" : "water") << ", " << tiles << " tiles\n";
    }
}

// Find the WMO liquid surfaces over every raster sample of a tile. A sample lies under a wet tile of a group when its
// center does, in the group's native frame; its surface interpolates the tile's corner heights.
void SampleWmoLiquids(const ObstacleSet& obstacles, int tileY, int tileX, double originX, double originZ, LiquidColumns& columns)
{
    columns.wmoFirst.clear();
    columns.wmoSurfaces.clear();
    const auto found = obstacles.tileLiquids.find(tileY * 64 + tileX);
    if (found == obstacles.tileLiquids.end())
    {
        return;
    }
    std::vector<std::pair<std::uint32_t, WmoSurface>> hits;
    for (const std::uint32_t index : found->second)
    {
        const PlacedLiquid& liquid = obstacles.liquids[index];
        const auto heightAt = [&](int x, int y)
        {
            return static_cast<double>(liquid.heights[static_cast<std::size_t>(y) * (liquid.tilesX + 1) + x]);
        };
        for (int y = 0; y < liquid.tilesY; ++y)
        {
            for (int x = 0; x < liquid.tilesX; ++x)
            {
                if (liquid.wet[static_cast<std::size_t>(y) * liquid.tilesX + x] == 0)
                {
                    continue;
                }
                const double left = liquid.cornerX + x * liquid.tileSize;
                const double bottom = liquid.cornerY + y * liquid.tileSize;
                const double middle = (heightAt(x, y) + heightAt(x + 1, y) + heightAt(x, y + 1) + heightAt(x + 1, y + 1)) / 4.0;
                double minX = std::numeric_limits<double>::infinity();
                double maxX = -minX;
                double minZ = minX;
                double maxZ = -minX;
                for (int corner = 0; corner < 4; ++corner)
                {
                    const Vec3 point = MatApply(liquid.toTerrain, {left + (corner & 1) * liquid.tileSize, bottom + (corner >> 1) * liquid.tileSize, middle});
                    minX = std::min(minX, point.x + liquid.offset.x);
                    maxX = std::max(maxX, point.x + liquid.offset.x);
                    minZ = std::min(minZ, point.z + liquid.offset.z);
                    maxZ = std::max(maxZ, point.z + liquid.offset.z);
                }
                const double level = MatApply(liquid.toTerrain, {left, bottom, middle}).y + liquid.offset.y; // Height used to invert the placement.
                const int firstX = std::max(0, static_cast<int>(std::ceil((minX - originX) / kRasterStep - 0.5)));
                const int lastX = std::min(kRasterSide - 1, static_cast<int>(std::floor((maxX - originX) / kRasterStep - 0.5)));
                const int firstZ = std::max(0, static_cast<int>(std::ceil((minZ - originZ) / kRasterStep - 0.5)));
                const int lastZ = std::min(kRasterSide - 1, static_cast<int>(std::floor((maxZ - originZ) / kRasterStep - 0.5)));
                for (int sampleZ = firstZ; sampleZ <= lastZ; ++sampleZ)
                {
                    for (int sampleX = firstX; sampleX <= lastX; ++sampleX)
                    {
                        const Vec3 terrain{originX + (sampleX + 0.5) * kRasterStep - liquid.offset.x, level - liquid.offset.y,
                            originZ + (sampleZ + 0.5) * kRasterStep - liquid.offset.z};
                        const Vec3 native = MatApply(liquid.toNative, terrain);
                        const double u = (native.x - left) / liquid.tileSize;
                        const double v = (native.y - bottom) / liquid.tileSize;
                        if (u < 0.0 || u >= 1.0 || v < 0.0 || v >= 1.0)
                        {
                            continue;
                        }
                        const double surface = (heightAt(x, y) * (1.0 - u) + heightAt(x + 1, y) * u) * (1.0 - v)
                            + (heightAt(x, y + 1) * (1.0 - u) + heightAt(x + 1, y + 1) * u) * v;
                        const double height = MatApply(liquid.toTerrain, {native.x, native.y, surface}).y + liquid.offset.y;
                        hits.push_back({static_cast<std::uint32_t>(sampleZ * kRasterSide + sampleX), {static_cast<float>(height), liquid.hazard}});
                    }
                }
            }
        }
    }
    if (hits.empty())
    {
        return;
    }
    std::sort(hits.begin(), hits.end(), [](const auto& first, const auto& second)
    {
        return first.first != second.first ? first.first < second.first : first.second.height < second.second.height;
    });
    const std::size_t columnCount = static_cast<std::size_t>(kRasterSide) * kRasterSide;
    columns.wmoFirst.assign(columnCount + 1, 0);
    for (const auto& hit : hits)
    {
        ++columns.wmoFirst[hit.first + 1];
        columns.wmoSurfaces.push_back(hit.second);
    }
    for (std::size_t column = 0; column < columnCount; ++column)
    {
        columns.wmoFirst[column + 1] += columns.wmoFirst[column];
    }
}

/// A way down steep ground. Samples are numbered from the tile's origin; a landing on a neighboring tile lies outside 0 to kRasterSide - 1.
struct Slide
{
    int mouthX;
    int mouthZ;
    int landingX;
    int landingZ;
    int drop; // In 1 / kSlideDropScale yards.
};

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
    bool report = false; // Whether to gather the statistics nothing in the data needs.
    std::vector<int> carvedTriangles; // Slots of the carved triangles, gathered for the report.
    TileLiquids liquids; // Liquid statistics.
    TileSurfaces surfaces; // Walkable-surfaces statistics.
    TileSurfaces cullPointSurfaces; // The statistics at the cull point, where ResumeTile starts.
    std::vector<std::uint8_t> levels; // Adaptive level of every cell, row-major.
    std::vector<std::uint8_t> fineCodes; // Code of every canonical triangle slot of a fine cell; unused under merged leaves.
    std::vector<std::uint8_t> moveClasses; // The movement class of every triangle slot.
    std::vector<std::uint8_t> cellMap;
    std::vector<std::uint8_t> fineTriangles;
    std::vector<std::uint8_t> clusterGraph;
    std::vector<std::uint8_t> clusterPaths;
    std::vector<std::uint8_t> landmarkTimes;
    std::vector<FlightFloor> flightFloors; // Where walks to the tile's flight points end.

    // The surface encoding, the terrain inputs kept until tiles are joined, and the packed fields.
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
    std::vector<std::uint8_t> linkGaps;
    std::vector<Slide> slides; // Every slide that starts on the tile, until the graph keeps the useful ones.
    std::vector<std::uint8_t> slideData;

    int MoveClass(int triangle) const
    {
        return moveClasses[triangle];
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
    const std::vector<bool>& extendedCells, std::vector<int>& extendedGroups, const std::vector<bool>& coveredSlots)
{
    // Same expression and evaluation order as the runtime's former tan(rad(50)) ^ 2.
    const double maxGradientSquared = std::pow(std::tan(kWalkableSlopeDegrees * (std::numbers::pi / 180.0)), 2.0);
    tile.fineCodes.assign(kTriangleSlotCount, kTriangleAbsent);
    tile.cellMap.assign(kGroupCount * 2, 0);
    tile.fineTriangles.clear();
    const auto extendedGroup = [&](int group)
    {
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
                std::array<std::uint8_t, kFineRecordBytes> record{};
                bool anyPresent = false;
                for (int quadrant = 0; quadrant < 4; ++quadrant)
                {
                    const int x = cellX + quadrant % 2;
                    const int z = cellZ + quadrant / 2;
                    for (int type = 0; type < kTriangleTypeCount; ++type)
                    {
                        const int triangle = type * kTrianglesPerType + z * kCellsPerAxis + x;
                        std::uint8_t code = kTriangleAbsent;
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
                        else if (carvedSlots[triangle])
                        {
                            ++tile.carvedCount;
                            if (tile.report) // Only the snap report reads them: millions of slots on a large map.
                            {
                                tile.carvedTriangles.push_back(triangle);
                            }
                        }
                        else if (tile.MoveClass(triangle) > 0)
                        {
                            code = static_cast<std::uint8_t>(kTriangleWalkable + tile.MoveClass(triangle));
                            ++tile.walkableCount;
                        }
                        else if (gradientX * gradientX + gradientZ * gradientZ >= maxGradientSquared && !coveredSlots[triangle])
                        {
                            code = kTriangleSteep;
                            ++tile.steepCount;
                        }
                        else
                        {
                            code = kTriangleWalkable;
                            ++tile.walkableCount;
                        }
                        tile.fineCodes[triangle] = code;
                        if (code != kTriangleAbsent && code != kTriangleSteep)
                        {
                            record[quadrant] = static_cast<std::uint8_t>(record[quadrant] | code << (2 * type));
                            anyPresent = true;
                        }
                    }
                }
                value = kCellMapEmpty;
                if (extended)
                {
                    extendedGroups.push_back(group);
                }
                if (anyPresent || extended)
                {
                    value = kCellMapFineBase + static_cast<unsigned int>(tile.fineTriangles.size() / kFineRecordBytes);
                    tile.fineTriangles.insert(tile.fineTriangles.end(), record.begin(), record.end());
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
        "    originZ = ").append(FormatNumber(tile.originZ)).append(",\n"
        "    encoding = ").append(LuaQuote(kByteEncoding)).append(",\n");
    WriteByteString(output, "cellMap", tile.cellMap);
    WriteByteString(output, "fineTriangles", tile.fineTriangles);
    if (!tile.clusterGraph.empty())
    {
        WriteByteString(output, "clusterGraph", tile.clusterGraph);
    }
    if (!tile.clusterPaths.empty())
    {
        WriteByteString(output, "clusterPaths", tile.clusterPaths);
    }
    if (!tile.landmarkTimes.empty())
    {
        WriteByteString(output, "landmarkTimes", tile.landmarkTimes);
    }
    const std::array<std::pair<const char*, const std::vector<std::uint8_t>*>, 8> surfaceFields = {{
        {"groupExtras", &tile.groupExtras},
        {"groundMasks", &tile.groundMasks},
        {"layerCells", &tile.layerCells},
        {"layerPieces", &tile.layerPieces},
        {"layerMasks", &tile.layerMasks},
        {"layerLinks", &tile.layerLinks},
        {"linkGaps", &tile.linkGaps},
        {"slides", &tile.slideData},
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

/// A map's travel links as they are written (see docs/NAVMESH_COMPILER.md#travel-links).
struct TravelLinkData
{
    struct Point
    {
        int id = 0;
        double worldX = 0.0;
        double worldY = 0.0;
        std::int64_t floor = 0; // Leaf key of the layer piece it is on, or 0 on the ground.
    };
    std::vector<Point> points; // In order of their IDs, so the docks come last.
    std::vector<Flight> flights;
    int timeUnit = 0; // Milliseconds per unit of the times.
    std::vector<std::uint8_t> landmarkTimes;
    std::vector<std::uint8_t> walkTimes;
};

// Write a map's travel links, if it has any.
void WriteTravelLinks(const Options& options, const TravelLinkData& data, const std::vector<TransportStop>& stops)
{
    if (data.points.empty())
    {
        return;
    }
    std::string output;
    output.append("-- Generated by navmesh_compile. Do not edit by hand.\n"
        "local LibNavMesh = LibStub(\"LibNavMesh\")\n"
        "local success, errorCode, errorMessage = LibNavMesh.RegisterTravelLinks({\n"
        "    schemaVersion = ").append(std::to_string(kSchemaVersion)).append(",\n"
        "    sourceProduct = ").append(LuaQuote(options.sourceProduct)).append(",\n"
        "    sourceBuild = ").append(LuaQuote(options.sourceBuild)).append(",\n"
        "    mapID = ").append(std::to_string(options.mapID)).append(",\n"
        "    encoding = ").append(LuaQuote(kByteEncoding)).append(",\n"
        "    flightPoints = {\n");
    const std::size_t docks = static_cast<std::size_t>(std::count_if(data.points.begin(), data.points.end(),
        [](const TravelLinkData::Point& point) { return point.id >= kDockIdBase; }));
    const auto firstDock = data.points.end() - static_cast<std::ptrdiff_t>(docks);
    for (auto entry = data.points.begin(); entry != firstDock; ++entry)
    {
        const TravelLinkData::Point& point = *entry;
        output.append("        ").append(std::to_string(point.id)).append(", ").append(FormatNumber(point.worldX)).append(", ")
            .append(FormatNumber(point.worldY)).append(", ").append(std::to_string(point.floor)).append(",\n");
    }
    output.append("    },\n    flights = {\n");
    for (const Flight& flight : data.flights)
    {
        output.append("        ").append(std::to_string(flight.from)).append(", ").append(std::to_string(flight.to)).append(", ")
            .append(std::to_string(std::lround(flight.yards))).append(",\n");
    }
    output.append("    },\n    transportStops = {\n");
    for (auto entry = firstDock; entry != data.points.end(); ++entry)
    {
        const TransportStop& stop = stops[static_cast<std::size_t>(entry->id - kDockIdBase)];
        output.append("        ").append(std::to_string(stop.path)).append(", ").append(std::to_string(stop.number)).append(", ")
            .append(std::to_string(stop.count)).append(", ").append(FormatNumber(entry->worldX)).append(", ").append(FormatNumber(entry->worldY)).append(", ")
            .append(std::to_string(entry->floor)).append(", ").append(std::to_string(std::lround(stop.yards))).append(", ")
            .append(std::to_string(std::lround(stop.delay))).append(",\n");
    }
    output.append("    },\n    timeUnit = ").append(std::to_string(data.timeUnit)).append(",\n");
    WriteByteString(output, "landmarkTimes", data.landmarkTimes);
    WriteByteString(output, "walkTimes", data.walkTimes);
    output += "})\n"
        "if not success then\n"
        "    error(\"LibNavMesh travel link registration failed: \" .. tostring(errorCode) .. \": \" .. tostring(errorMessage))\n"
        "end\n";

    const fs::path outputPath = options.mapOutput / "travel_links.lua";
    const fs::path temporary = outputPath.string() + ".tmp";
    std::ofstream file(temporary, std::ios::binary);
    file.write(output.data(), static_cast<std::streamsize>(output.size()));
    file.close();
    if (!file)
    {
        Fail("error writing output Lua file: " + outputPath.string());
    }
    fs::rename(temporary, outputPath);
    std::cout << "Output: " << outputPath.string() << '\n' << std::flush;
}

void PutUnsigned(std::vector<std::uint8_t>& bytes, std::uint32_t value, int count)
{
    for (int index = 0; index < count; ++index)
    {
        bytes.push_back(static_cast<std::uint8_t>((value >> (8 * index)) & 0xFF));
    }
}

// The seed bits that seed reachability on a map: flight points where any tile holds one, else open ground, as on maps without
// flight masters.
std::uint8_t MapSeedMask(const std::vector<CompiledTile>& tiles)
{
    for (const CompiledTile& tile : tiles)
    {
        for (const std::uint8_t seed : tile.surfaceData.seeded)
        {
            if ((seed & kSeedFlight) != 0)
            {
                return kSeedFlight;
            }
        }
    }
    return kSeedOpen;
}

// Join the tiles' surfaces across their seams: open the outer sides of masked border cells and link nodes across seams. Then keep
// the components reached says, per tile, the map pass reaches. Without it, the join is for tracing slides, which read only the
// ground: it keeps no layer pieces, which unculled tiles can hold more of than the format does. A join can run again, after
// tiles were culled: it starts over from the tiles' unjoined state.
void JoinSurfaceTiles(std::vector<CompiledTile>& tiles, const std::vector<std::vector<std::uint8_t>>* reached)
{
    std::unordered_map<int, std::size_t> byTile;
    for (std::size_t index = 0; index < tiles.size(); ++index)
    {
        byTile[tiles[index].tileY * 64 + tiles[index].tileX] = index;
        SurfaceEncoding& encoding = tiles[index].surfaceData;
        if (!encoding.joined)
        {
            encoding.joined = true;
            encoding.unjoinedLinks = encoding.links.size();
            encoding.unjoinedLinkGaps = encoding.linkGaps.size();
            encoding.unjoinedOpenSides = encoding.openSides;
        }
        else
        {
            encoding.links.resize(encoding.unjoinedLinks);
            encoding.linkGaps.resize(encoding.unjoinedLinkGaps);
            encoding.openSides = encoding.unjoinedOpenSides;
        }
        tiles[index].surfaces.cutSeamPairs = 0;
    }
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
            std::vector<std::pair<LayerLink, LayerLink>> outsideLinks; // Those that cross outside their ground triangle, as in BuildSurfaces.
            std::set<std::tuple<int, std::uint32_t, std::uint32_t>> linked; // Cell of a, then the nodes of a and b that links join.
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
                    // Two floors on ground triangles open the side between them, and the triangles say whether the slope is walkable.
                    if (fa.level && fb->level && !IsPieceNode(fa.node) && !IsPieceNode(fb->node))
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
                    if (fa.node == kNoSurfaceNode || fb->node == kNoSurfaceNode || fa.absent || fb->absent
                        || std::abs(fa.height - fb->height) > kStepHeight)
                    {
                        continue;
                    }
                    const int sampleA = EdgeSample(side, position);
                    const int sampleB = EdgeSample(side + 2, position);
                    const bool outsideA = LinkCrossingTriangle(fa.node, sampleA, kSideX[side] * 0.5, kSideZ[side] * 0.5) != fa.node;
                    const bool outsideB = LinkCrossingTriangle(fb->node, sampleB, -kSideX[side] * 0.5, -kSideZ[side] * 0.5) != fb->node;
                    if ((outsideA && fa.outerAbsent) || (outsideB && fb->outerAbsent))
                    {
                        continue;
                    }
                    const LayerLink forward{cellA, fa.node, static_cast<std::uint8_t>(side + 1), true, fb->node, static_cast<std::uint8_t>(sampleA)};
                    const LayerLink backward{cellB, fb->node, static_cast<std::uint8_t>(side + 3), true, fa.node, static_cast<std::uint8_t>(sampleB)};
                    linked.insert({cellA, fa.node, fb->node});
                    if (outsideA || outsideB)
                    {
                        outsideLinks.emplace_back(forward, backward);
                        continue;
                    }
                    a.links.push_back(forward);
                    b.links.push_back(backward);
                }
            }
            for (const auto& [forward, backward] : outsideLinks)
            {
                a.links.push_back(forward);
                b.links.push_back(backward);
            }

            // Where the step between linked nodes is too high, as BuildSurfaces finds it within the tile.
            for (int k = 0; k < kRasterSide; ++k)
            {
                const int cellA = side == 0 ? k / kRasterPerCell * kCellsPerAxis + kCellsPerAxis - 1
                                            : (kCellsPerAxis - 1) * kCellsPerAxis + k / kRasterPerCell;
                const int cellB = side == 0 ? k / kRasterPerCell * kCellsPerAxis : k / kRasterPerCell;
                const int sampleA = EdgeSample(side, k % kRasterPerCell);
                const int sampleB = EdgeSample(side + 2, k % kRasterPerCell);
                for (std::uint32_t floorA = seamA.first[k]; floorA < seamA.first[k + 1]; ++floorA)
                {
                    const SeamFloor& fa = seamA.floors[floorA];
                    const std::uint32_t nodeA = fa.level && !IsPieceNode(fa.node) ? SampleTriangles()[sampleA] : fa.node;
                    for (std::uint32_t floorB = seamB.first[k]; floorB < seamB.first[k + 1]; ++floorB)
                    {
                        const SeamFloor& fb = seamB.floors[floorB];
                        const std::uint32_t nodeB = fb.level && !IsPieceNode(fb.node) ? SampleTriangles()[sampleB] : fb.node;
                        if (std::abs(fb.height - fa.height) > kStepHeight && linked.count({cellA, nodeA, nodeB}) > 0)
                        {
                            a.linkGaps.push_back({cellA, nodeA, static_cast<std::uint8_t>(side + 1), true, nodeB, static_cast<std::uint8_t>(sampleA)});
                            b.linkGaps.push_back({cellB, nodeB, static_cast<std::uint8_t>(side + 3), true, nodeA, static_cast<std::uint8_t>(sampleB)});
                        }
                    }
                }
            }
        }
    }
    for (std::size_t index = 0; index < tiles.size(); ++index)
    {
        SurfaceEncoding& encoding = tiles[index].surfaceData;
        if (reached != nullptr)
        {
            encoding.kept = (*reached)[index];
        }
        else
        {
            encoding.kept.assign(encoding.seeded.size(), 0);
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

// Finish a tile once tiles are joined: code its triangles, keeping cells with surface data fine,
// and pack the surface fields (see docs/NAVMESH_COMPILER.md#surface-fields). Neighbors are by side, or null.
void FinishSurfaceTile(CompiledTile& tile, const std::array<const SurfaceEncoding*, 4>& neighbors)
{
    SurfaceEncoding& encoding = tile.surfaceData;
    TileSurfaces& stats = tile.surfaces;
    const std::string name = std::to_string(tile.tileY) + "_" + std::to_string(tile.tileX);
    // A tile is finished again once the map pass culled it or its neighbors: start over.
    tile.linkGaps.clear();
    tile.groundMasks.clear();
    tile.layerMasks.clear();
    tile.layerCells.clear();
    tile.layerPieces.clear();
    tile.layerLinks.clear();
    tile.groupExtras.clear();
    tile.carvedTriangles.clear();
    tile.walkableCount = 0;
    tile.steepCount = 0;
    tile.incompleteCount = 0;
    tile.carvedCount = 0;

    // Links between kept nodes, by cell, source, direction and target.
    struct PackedLink
    {
        int cell;
        int source;
        int direction;
        int target;
        int sample;
    };
    const auto packLinks = [&](const std::vector<LayerLink>& all)
    {
        std::vector<PackedLink> packed;
        for (const LayerLink& link : all)
        {
            const SurfaceEncoding* targetTile = link.crossTile ? neighbors[link.direction - 1] : &encoding;
            const int source = link.source < kLayerNodeBase ? static_cast<int>(link.source) : encoding.pieceNode[link.source - kLayerNodeBase];
            const int target = targetTile == nullptr ? -1
                : link.target < kLayerNodeBase ? static_cast<int>(link.target) : targetTile->pieceNode[link.target - kLayerNodeBase];
            if (source >= 0 && target >= 0)
            {
                packed.push_back({link.cell, source, link.direction, target, link.sample});
            }
        }
        return packed;
    };
    std::vector<PackedLink> links = packLinks(encoding.links);
    const auto key = [](const PackedLink& link)
    {
        return std::make_tuple(link.cell, link.source, link.direction, link.target);
    };
    std::stable_sort(links.begin(), links.end(), [&](const PackedLink& a, const PackedLink& b) { return key(a) < key(b); });
    links.erase(std::unique(links.begin(), links.end(), [&](const PackedLink& a, const PackedLink& b) { return key(a) == key(b); }),
        links.end());
    stats.keptLinks = links.size();

    // Link gaps by cell, for the runtime to find a cell's by bisection.
    std::vector<PackedLink> gaps = packLinks(encoding.linkGaps);
    const auto gapKey = [](const PackedLink& gap)
    {
        return std::make_tuple(gap.cell, gap.sample, gap.source, gap.direction, gap.target);
    };
    std::sort(gaps.begin(), gaps.end(), [&](const PackedLink& a, const PackedLink& b) { return gapKey(a) < gapKey(b); });
    for (const PackedLink& gap : gaps)
    {
        PutUnsigned(tile.linkGaps, static_cast<std::uint32_t>(gap.cell), 2);
        PutUnsigned(tile.linkGaps, static_cast<std::uint32_t>(gap.sample), 1);
        PutUnsigned(tile.linkGaps, static_cast<std::uint32_t>(gap.source), 1);
        PutUnsigned(tile.linkGaps, static_cast<std::uint32_t>(gap.direction | gap.target << 3), 2);
    }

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

    tile.moveClasses = encoding.moveClasses;
    std::vector<std::uint8_t> cellClasses;
    for (int cell = 0; cell < kTrianglesPerType; ++cell)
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
        groups, encoding.coveredSlots);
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
                PutUnsigned(tile.layerPieces, maskNumber | static_cast<std::uint32_t>(piece.moveClass) << kPieceClassShift, 2);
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
    if (groundIndex.size() > 0xFFFF || layerCellCount > 0xFFFF || pieceCount > 0xFFFF || layerMaskIndex.size() > kPieceMaskLimit)
    {
        Fail("tile " + name + " has more surface records than its format holds: " + std::to_string(groundIndex.size()) + " ground masks, "
            + std::to_string(layerCellCount) + " layer cells, " + std::to_string(pieceCount) + " pieces, " + std::to_string(layerMaskIndex.size())
            + " piece masks");
    }
    stats.layerCells = layerCellCount;
    stats.groundMaskRecords = groundIndex.size();
    stats.layerMaskRecords = layerMaskIndex.size();
}

// The component, numbered map-wide from base, of a raster sample's walkable terrain-level floor in a tile, which may lie across
// its border; -1 for none.
std::int64_t MapComponentAt(const std::vector<CompiledTile>& tiles, const std::unordered_map<int, std::size_t>& byTile,
    const std::vector<std::size_t>& base, std::size_t index, int sampleX, int sampleZ)
{
    // Terrain +X is the tile with the next lower tileY, and terrain +Z the one with the next lower tileX.
    const int acrossX = sampleX < 0 ? -1 : sampleX >= kRasterSide ? 1 : 0;
    const int acrossZ = sampleZ < 0 ? -1 : sampleZ >= kRasterSide ? 1 : 0;
    const auto found = byTile.find((tiles[index].tileY - acrossX) * 64 + tiles[index].tileX - acrossZ);
    if (found == byTile.end())
    {
        return -1;
    }
    const int localX = sampleX - acrossX * kRasterSide;
    const int localZ = sampleZ - acrossZ * kRasterSide;
    const int cell = localZ / kRasterPerCell * kCellsPerAxis + localX / kRasterPerCell;
    const int sample = localZ % kRasterPerCell * kRasterPerCell + localX % kRasterPerCell;
    const SurfaceEncoding& encoding = tiles[found->second].surfaceData;
    std::int32_t component = encoding.cellComponents[cell];
    if (component <= -2)
    {
        component = encoding.sampleComponents[static_cast<std::size_t>(-2 - component)][sample];
    }
    return component < 0 ? -1 : static_cast<std::int64_t>(base[found->second] + component);
}

// Flood reachability over a map from its seeds (see MapSeedMask): walking within step height both ways, within tiles and across
// their seams, and down slides one way. Returns per tile whether each component is reached.
std::vector<std::vector<std::uint8_t>> FloodMap(const std::vector<CompiledTile>& tiles)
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
                            // Bare steep terrain (component -1) joins nothing.
                            if (fa.component >= 0 && fb.component >= 0)
                            {
                                parent[findRoot(base[index] + fa.component)] = findRoot(base[other] + fb.component);
                            }
                            break;
                        }
                    }
                }
            }
        }
    }

    // Slides lead one way, from the group at their mouth to the group where they land.
    std::vector<std::pair<std::size_t, std::size_t>> edges;
    std::size_t slides = 0;
    for (std::size_t index = 0; index < tiles.size(); ++index)
    {
        for (const Slide& slide : tiles[index].slides)
        {
            const std::int64_t mouth = MapComponentAt(tiles, byTile, base, index, slide.mouthX, slide.mouthZ);
            const std::int64_t landing = MapComponentAt(tiles, byTile, base, index, slide.landingX, slide.landingZ);
            ++slides;
            if (mouth >= 0 && landing >= 0)
            {
                const std::size_t from = findRoot(static_cast<std::size_t>(mouth));
                const std::size_t to = findRoot(static_cast<std::size_t>(landing));
                if (from != to)
                {
                    edges.emplace_back(from, to);
                }
            }
        }
    }
    std::sort(edges.begin(), edges.end());
    edges.erase(std::unique(edges.begin(), edges.end()), edges.end());
    std::vector<std::size_t> firstEdge(parent.size() + 1, 0);
    for (const auto& edge : edges)
    {
        ++firstEdge[edge.first + 1];
    }
    for (std::size_t root = 0; root < parent.size(); ++root)
    {
        firstEdge[root + 1] += firstEdge[root];
    }

    const std::uint8_t seedMask = MapSeedMask(tiles);
    std::vector<std::uint8_t> rootReached(parent.size(), 0);
    std::vector<std::size_t> queue;
    std::size_t seededComponents = 0;
    std::vector<int> skipped;
    for (std::size_t index = 0; index < tiles.size(); ++index)
    {
        const std::vector<std::uint8_t>& seeded = tiles[index].surfaceData.seeded;
        for (std::size_t component = 0; component < seeded.size(); ++component)
        {
            const std::size_t root = findRoot(base[index] + component);
            if ((seeded[component] & seedMask) != 0)
            {
                ++seededComponents;
                if (!rootReached[root])
                {
                    rootReached[root] = 1;
                    queue.push_back(root);
                }
            }
        }
        skipped.insert(skipped.end(), tiles[index].surfaceData.skippedSeeds.begin(), tiles[index].surfaceData.skippedSeeds.end());
    }
    for (std::size_t next = 0; next < queue.size(); ++next)
    {
        for (std::size_t edge = firstEdge[queue[next]]; edge < firstEdge[queue[next] + 1]; ++edge)
        {
            const std::size_t target = edges[edge].second;
            if (!rootReached[target])
            {
                rootReached[target] = 1;
                queue.push_back(target);
            }
        }
    }

    std::vector<std::vector<std::uint8_t>> reached(tiles.size());
    std::size_t reachedComponents = 0;
    for (std::size_t index = 0; index < tiles.size(); ++index)
    {
        reached[index].resize(tiles[index].surfaceData.seeded.size());
        for (std::size_t component = 0; component < reached[index].size(); ++component)
        {
            reached[index][component] = rootReached[findRoot(base[index] + component)];
            reachedComponents += reached[index][component];
        }
    }
    std::sort(skipped.begin(), skipped.end());
    std::cout << "Reachability: " << seededComponents << " components seeded by " << (seedMask == kSeedFlight ? "flight points" : "open ground")
        << "; " << edges.size() << " one-way slide edges between groups from " << slides << " slides; " << reachedComponents << " of "
        << base.back() << " components reached\n";
    if (seedMask == kSeedFlight && !skipped.empty())
    {
        std::cout << "  Flight points without a walkable floor within step height:";
        for (const int id : skipped)
        {
            std::cout << ' ' << id;
        }
        std::cout << '\n';
    }
    return reached;
}

// Drop the slides whose mouth the map pass left unreached, or whose mouth or landing culling removed.
void DropUnreachedSlides(std::vector<CompiledTile>& tiles, const std::vector<std::vector<std::uint8_t>>& reached)
{
    std::unordered_map<int, std::size_t> byTile;
    std::vector<std::size_t> base(tiles.size() + 1, 0);
    for (std::size_t index = 0; index < tiles.size(); ++index)
    {
        byTile[tiles[index].tileY * 64 + tiles[index].tileX] = index;
        base[index + 1] = base[index] + reached[index].size();
    }
    const auto isReached = [&](std::int64_t component)
    {
        const std::size_t tile = static_cast<std::size_t>(std::upper_bound(base.begin(), base.end(), static_cast<std::size_t>(component)) - base.begin()) - 1;
        return reached[tile][static_cast<std::size_t>(component) - base[tile]] != 0;
    };
    std::size_t unreachedMouths = 0;
    std::size_t culledMouths = 0;
    std::size_t culledLandings = 0;
    std::size_t unreachedLandings = 0;
    for (std::size_t index = 0; index < tiles.size(); ++index)
    {
        std::vector<Slide>& slides = tiles[index].slides;
        const auto end = std::remove_if(slides.begin(), slides.end(), [&](const Slide& slide)
        {
            const std::int64_t mouth = MapComponentAt(tiles, byTile, base, index, slide.mouthX, slide.mouthZ);
            const std::int64_t landing = MapComponentAt(tiles, byTile, base, index, slide.landingX, slide.landingZ);
            if (mouth < 0)
            {
                ++culledMouths;
                return true;
            }
            if (!isReached(mouth))
            {
                ++unreachedMouths;
                return true;
            }
            if (landing < 0)
            {
                ++culledLandings;
                return true;
            }
            if (!isReached(landing))
            {
                ++unreachedLandings;
                return true;
            }
            return false;
        });
        slides.erase(end, slides.end());
    }
    std::cout << "Slides: dropped " << unreachedMouths << " whose mouth is unreached, " << culledMouths << " whose mouth and "
        << culledLandings << " whose landing culling removed, " << unreachedLandings << " landing unreached from a reached mouth\n";
}

/// A ground sample FindSeamContacts chose.
struct SeamContact
{
    /// A component of a tile.
    struct Rival
    {
        std::size_t tile = 0;
        std::int32_t component = 0;
    };

    std::uint32_t column = 0;
    std::int32_t component = 0;
    std::vector<Rival> rivals; // If any, the contact only matters once one of these is culled.
};

// Find where ground touches across the tiles' borders only at the corner of a cell, as FindCornerContacts does within a tile, in
// tiles joined and finished but not culled. Returns per tile the samples that must become layer pieces, and marks them in the
// tiles' surface data, so that no slide starts or lands on them. Ground on a layer piece connects through a corner already, but
// where culling takes the larger piece of its triangle, it can become the triangle's node instead: such a contact names that piece's
// component as its rival.
std::vector<std::vector<SeamContact>> FindSeamContacts(std::vector<CompiledTile>& tiles)
{
    std::unordered_map<int, std::size_t> byTile;
    for (std::size_t index = 0; index < tiles.size(); ++index)
    {
        byTile[tiles[index].tileY * 64 + tiles[index].tileX] = index;
    }
    // Each tile's links by cell, sorted when first needed: joining appended those across its borders.
    std::vector<std::vector<LayerLink>> sortedLinks(tiles.size());
    std::vector<std::vector<std::size_t>> linkStart(tiles.size());
    const auto sortLinks = [&](std::size_t index)
    {
        if (!linkStart[index].empty())
        {
            return;
        }
        std::vector<LayerLink>& links = sortedLinks[index];
        links = tiles[index].surfaceData.links;
        std::stable_sort(links.begin(), links.end(), [](const LayerLink& a, const LayerLink& b) { return a.cell < b.cell; });
        linkStart[index].assign(kTrianglesPerType + 1, 0);
        for (const LayerLink& link : links)
        {
            ++linkStart[index][link.cell + 1];
        }
        for (int cell = 0; cell < kTrianglesPerType; ++cell)
        {
            linkStart[index][cell + 1] += linkStart[index][cell];
        }
    };
    const auto isWalked = [&](std::size_t index, int cell, int type)
    {
        const CompiledTile& tile = tiles[index];
        const std::uint8_t code = tile.levels[cell] > 0 ? kTriangleWalkable : tile.fineCodes[type * kTrianglesPerType + cell];
        return code != kTriangleAbsent && code != kTriangleSteep;
    };
    const auto isOpen = [&](std::size_t index, int cell, int bit)
    {
        const SurfaceEncoding& encoding = tiles[index].surfaceData;
        return encoding.groundMaskOf[cell] < 0 || ((encoding.openSides[encoding.groundMaskOf[cell]] >> bit) & 1) != 0;
    };

    /// A node of a cell near a contact.
    struct NearNode
    {
        std::size_t tile = 0;
        int cell = 0;
        std::uint32_t node = 0;
        int offsetX = 0; // Cells from the contact's.
        int offsetZ = 0;
    };
    std::vector<NearNode> flood;
    // Whether two nodes on the two sides of a border connect once encoded, over cells beside the first, without the link between them
    // at the given sample of the first, or with any for -1.
    const auto connects = [&](const NearNode& from, const NearNode& to, int withoutSample)
    {
        flood.assign(1, from);
        for (std::size_t item = 0; item < flood.size(); ++item)
        {
            const NearNode at = flood[item];
            if (at.node == to.node && at.offsetX == to.offsetX && at.offsetZ == to.offsetZ)
            {
                return true;
            }
            // Go to a node of the same cell, or of the one across a side.
            const auto go = [&](int side, std::uint32_t node, bool ground)
            {
                NearNode next = at;
                next.node = node;
                if (side >= 0)
                {
                    int x = at.cell % kCellsPerAxis + kSideX[side];
                    int z = at.cell / kCellsPerAxis + kSideZ[side];
                    if (x < 0 || x >= kCellsPerAxis || z < 0 || z >= kCellsPerAxis)
                    {
                        const auto found = byTile.find((tiles[at.tile].tileY - kSideX[side]) * 64 + tiles[at.tile].tileX - kSideZ[side]);
                        if (found == byTile.end())
                        {
                            return;
                        }
                        next.tile = found->second;
                        x = (x + kCellsPerAxis) % kCellsPerAxis;
                        z = (z + kCellsPerAxis) % kCellsPerAxis;
                    }
                    next.cell = z * kCellsPerAxis + x;
                    next.offsetX += kSideX[side];
                    next.offsetZ += kSideZ[side];
                }
                if (std::abs(next.offsetX) > 1 || std::abs(next.offsetZ) > 1
                    || (ground && (!isWalked(next.tile, next.cell, static_cast<int>(node)) || (side >= 0 && !isOpen(next.tile, next.cell, static_cast<int>(node)))))
                    || std::any_of(flood.begin(), flood.end(), [&](const NearNode& seen)
                        { return seen.node == next.node && seen.offsetX == next.offsetX && seen.offsetZ == next.offsetZ; }))
                {
                    return;
                }
                flood.push_back(next);
            };
            if (at.node < static_cast<std::uint32_t>(kLayerNodeBase))
            {
                const int type = static_cast<int>(at.node);
                const int before = (type + kTriangleTypeCount - 1) % kTriangleTypeCount;
                if (isOpen(at.tile, at.cell, 4 + type))
                {
                    go(-1, static_cast<std::uint32_t>((type + 1) % kTriangleTypeCount), true);
                }
                if (isOpen(at.tile, at.cell, 4 + before))
                {
                    go(-1, static_cast<std::uint32_t>(before), true);
                }
                if (isOpen(at.tile, at.cell, type))
                {
                    go(type, static_cast<std::uint32_t>((type + 2) % kTriangleTypeCount), true);
                }
            }
            sortLinks(at.tile);
            for (std::size_t index = linkStart[at.tile][at.cell]; index < linkStart[at.tile][at.cell + 1]; ++index)
            {
                const LayerLink& link = sortedLinks[at.tile][index];
                if (link.source == at.node && !(item == 0 && withoutSample == link.sample && link.crossTile && link.target == to.node))
                {
                    go(link.direction - 1, link.target, false);
                }
            }
        }
        return false;
    };

    // The component of the largest piece of the triangle under a ground sample on another piece, or -1 where the sample can never be on
    // the triangle's node.
    const auto rivalOf = [&](std::size_t index, int cell, int sample, const SeamFloor& floor)
    {
        const SurfaceEncoding& encoding = tiles[index].surfaceData;
        const int type = SampleTriangles()[sample];
        const std::int32_t masked = encoding.groundMaskOf[cell];
        const std::int32_t components = encoding.cellComponents[cell];
        for (int other = 0; floor.level && IsPieceNode(floor.node) && masked >= 0 && isWalked(index, cell, type) && other < kCellSamples; ++other)
        {
            if (SampleTriangles()[other] == type && MaskBit(encoding.majorMasks[masked], other))
            {
                return components > -2 ? components : encoding.sampleComponents[static_cast<std::size_t>(-2 - components)][other];
            }
        }
        return std::int32_t{-1};
    };

    std::vector<std::vector<SeamContact>> contacts(tiles.size());
    std::size_t count = 0;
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
            const SurfaceSeam& seamA = tiles[index].surfaceData.seams[side];
            const SurfaceSeam& seamB = tiles[other].surfaceData.seams[side + 2];
            for (int k = 0; k < kRasterSide; ++k)
            {
                const int position = k % kRasterPerCell;
                if (position != 0 && position + 1 != kRasterPerCell)
                {
                    continue; // A side opens anywhere else along a cell.
                }
                const int along = k / kRasterPerCell;
                const int cellA = side == 0 ? along * kCellsPerAxis + kCellsPerAxis - 1 : (kCellsPerAxis - 1) * kCellsPerAxis + along;
                const int cellB = side == 0 ? along * kCellsPerAxis : along;
                const int sampleA = EdgeSample(side, position);
                const int sampleB = EdgeSample(side + 2, position);
                for (std::uint32_t floorA = seamA.first[k]; floorA < seamA.first[k + 1]; ++floorA)
                {
                    const SeamFloor& fa = seamA.floors[floorA];
                    for (std::uint32_t floorB = seamB.first[k]; floorB < seamB.first[k + 1]; ++floorB)
                    {
                        const SeamFloor& fb = seamB.floors[floorB];
                        if (std::abs(fa.height - fb.height) > kStepHeight || fa.component < 0 || fb.component < 0 || fa.node == kNoSurfaceNode
                            || fb.node == kNoSurfaceNode || fa.absent || fb.absent)
                        {
                            continue;
                        }
                        // A piece of its rival's own component is culled with it, so it cannot take the node.
                        const std::int32_t rivalA = rivalOf(index, cellA, sampleA, fa);
                        const std::int32_t rivalB = rivalOf(other, cellB, sampleB, fb);
                        const bool promotableA = rivalA >= 0 && rivalA != fa.component;
                        const bool promotableB = rivalB >= 0 && rivalB != fb.component;
                        const bool promotable = promotableA || promotableB;
                        if (connects({index, cellA, fa.node, 0, 0}, {other, cellB, fb.node, kSideX[side], kSideZ[side]}, promotable ? sampleA : -1))
                        {
                            continue;
                        }
                        std::vector<SeamContact::Rival> rivals;
                        if (promotableA)
                        {
                            rivals.push_back({index, rivalA});
                        }
                        if (promotableB)
                        {
                            rivals.push_back({other, rivalB});
                        }
                        // One of the two is enough, unless a link would leave the other's triangle to cross (see LinkCrossingTriangle).
                        const std::uint32_t nodeA = promotableA ? SampleTriangles()[sampleA] : fa.node;
                        const std::uint32_t nodeB = promotableB ? SampleTriangles()[sampleB] : fb.node;
                        const bool looseB = LinkCrossingTriangle(nodeB, sampleB, -kSideX[side] * 0.5, -kSideZ[side] * 0.5) != nodeB;
                        const bool looseA = LinkCrossingTriangle(nodeA, sampleA, kSideX[side] * 0.5, kSideZ[side] * 0.5) != nodeA
                            || (!looseB && !IsPieceNode(nodeA) && !IsPieceNode(nodeB));
                        const auto add = [&](std::size_t tile, int cell, int sample, std::int32_t component)
                        {
                            const std::size_t column = static_cast<std::size_t>(cell / kCellsPerAxis * kRasterPerCell + sample / kRasterPerCell) * kRasterSide
                                + static_cast<std::size_t>(cell % kCellsPerAxis * kRasterPerCell + sample % kRasterPerCell);
                            contacts[tile].push_back({static_cast<std::uint32_t>(column), component, rivals});
                            count += rivals.empty() ? 1 : 0;
                        };
                        if (looseA)
                        {
                            add(index, cellA, sampleA, fa.component);
                        }
                        if (looseB)
                        {
                            add(other, cellB, sampleB, fb.component);
                        }
                    }
                }
            }
        }
    }
    for (std::size_t index = 0; index < tiles.size(); ++index)
    {
        for (const SeamContact& contact : contacts[index])
        {
            tiles[index].surfaceData.AddCornerSample(static_cast<int>(SurfaceState::CellOf(contact.column)),
                static_cast<int>(contact.column / kRasterSide % kRasterPerCell * kRasterPerCell + contact.column % kRasterSide % kRasterPerCell));
        }
    }
    std::cout << "Surfaces: " << count << " samples touch ground across a tile border only at the corner of a cell\n";
    return contacts;
}

/// Traces the slides of a map. A player on steep ground follows the steepest line down, without control, until the ground is
/// under kWalkableSlopeDegrees again, and the whole way down counts as one fall (see docs/PLAYER_MOVEMENT.md#sliding).
class SlideTracer
{
public:
    explicit SlideTracer(std::vector<CompiledTile>& tiles)
        : tiles_(tiles)
    {
        slots_.fill(-1);
        for (std::size_t index = 0; index < tiles.size(); ++index)
        {
            slots_[tiles[index].tileY * 64 + tiles[index].tileX] = static_cast<int>(index);
        }
    }

    // Trace a slide from every edge where gentle ground meets steep ground that falls away from it.
    void TraceAll()
    {
        std::vector<Counts> counts(tiles_.size());
        Progress progress("Tracing slides", tiles_.size());
        ParallelFor(tiles_.size(), [&](std::size_t index)
        {
            TraceTile(tiles_[index], counts[index]);
            progress.Advance();
        });
        progress.Finish();
        Counts total;
        for (const Counts& count : counts)
        {
            total.edges += count.edges;
            total.spread += count.spread;
            total.placing += count.placing;
            for (std::size_t result = 0; result < total.results.size(); ++result)
            {
                total.results[result] += count.results[result];
            }
        }
        std::cout << "Slides: " << total.edges << " edges lead down steep ground; " << total.results[kLanded] << " slides land, "
            << total.results[kTooDeep] << " drop " << kFallTiers.back() << " yd or more, " << total.results[kNoGround] << " reach no ground, "
            << total.results[kObstacle] << " hit an obstacle, " << total.results[kStuck] << " get stuck, " << total.spread
            << " land too far apart, " << total.placing << " have nowhere to start or land\n";
    }

private:
    enum Result
    {
        kLanded,
        kTooDeep,
        kNoGround,
        kObstacle,
        kStuck,
        kResultCount,
    };

    struct Counts
    {
        std::size_t edges = 0;
        std::size_t spread = 0;
        std::size_t placing = 0;
        std::array<std::size_t, kResultCount> results{};
    };

    /// A fine triangle and its plane.
    struct Triangle
    {
        const CompiledTile* tile = nullptr;
        int cell = -1;
        int type = -1;
        double centerX = 0.0; // Terrain position of its cell's center.
        double centerZ = 0.0;
        double height = 0.0; // Height of the plane at the center.
        double gradientX = 0.0;
        double gradientZ = 0.0;
        bool sloped = false; // Whether the plane is known.
        const std::uint8_t* mask = nullptr; // Its cell's ground mask, or null.
    };

    struct Trace
    {
        Result result;
        double x;
        double z;
        double drop;
    };

    std::vector<CompiledTile>& tiles_;
    std::array<int, 4096> slots_{};

    const CompiledTile* TileAt(int tileY, int tileX) const
    {
        const int slot = tileY < 0 || tileY >= 64 || tileX < 0 || tileX >= 64 ? -1 : slots_[tileY * 64 + tileX];
        return slot < 0 ? nullptr : &tiles_[slot];
    }

    static int CodeOf(const CompiledTile& tile, int cell, int type)
    {
        const int triangle = type * kTrianglesPerType + cell;
        return tile.levels[cell] > 0 ? kTriangleWalkable + tile.MoveClass(triangle) : tile.fineCodes[triangle];
    }

    static bool IsGentle(int code)
    {
        return code != kTriangleAbsent && code != kTriangleSteep;
    }

    static const std::uint8_t* MaskOf(const CompiledTile& tile, int cell)
    {
        const auto read = [](const std::vector<std::uint8_t>& bytes, std::size_t offset)
        {
            return bytes[offset] | bytes[offset + 1] << 8;
        };
        const int cellX = cell % kCellsPerAxis;
        const int cellZ = cell / kCellsPerAxis;
        const int record = read(tile.cellMap, static_cast<std::size_t>((cellZ / 2 * kGroupsPerAxis + cellX / 2) * 2)) - static_cast<int>(kCellMapFineBase);
        if (record < 0 || static_cast<std::size_t>(record) * kGroupExtraBytes >= tile.groupExtras.size())
        {
            return nullptr;
        }
        const int mask = read(tile.groupExtras, static_cast<std::size_t>(record) * kGroupExtraBytes + static_cast<std::size_t>(cellZ % 2 * 2 + cellX % 2) * 2);
        return mask == 0 ? nullptr : &tile.groundMasks[static_cast<std::size_t>(mask - 1) * kGroundMaskBytes];
    }

    // Whether a ground mask holds a sample in the triangle's largest walkable piece, the one the search reaches.
    static bool MajorPieceHolds(const std::uint8_t* mask, int type, int wanted)
    {
        return mask == nullptr || MaskBit(LargestMaskPiece(mask, type), wanted);
    }

    static Triangle MakeTriangle(const CompiledTile& tile, int cell, int type)
    {
        Triangle triangle;
        triangle.tile = &tile;
        triangle.cell = cell;
        triangle.type = type;
        const int cellX = cell % kCellsPerAxis;
        const int cellZ = cell / kCellsPerAxis;
        triangle.centerX = tile.originX + (cellX * 2 + 1) * kGridStep;
        triangle.centerZ = tile.originZ + (cellZ * 2 + 1) * kGridStep;
        triangle.sloped = TriangleGradient(tile.heightBytes, tile.heightMinimum, tile.heightScale, cellX, cellZ, 1, type,
            triangle.gradientX, triangle.gradientZ);
        if (triangle.sloped)
        {
            const std::size_t offset = HeightSampleIndex(cellX * 2 + 1, cellZ * 2 + 1) * 2;
            triangle.height = tile.heightMinimum + (tile.heightBytes[offset] + tile.heightBytes[offset + 1] * 256) * tile.heightScale;
        }
        triangle.mask = MaskOf(tile, cell);
        return triangle;
    }

    // Move to the triangle under a terrain position; false off the compiled map.
    bool Locate(double x, double z, Triangle& triangle) const
    {
        const CompiledTile* tile = TileAt(static_cast<int>(std::floor(32.0 - x / kTileSize)), static_cast<int>(std::floor(32.0 - z / kTileSize)));
        if (tile == nullptr)
        {
            return false;
        }
        const int cellX = std::clamp(static_cast<int>(std::floor((x - tile->originX) / (kGridStep * 2.0))), 0, kCellsPerAxis - 1);
        const int cellZ = std::clamp(static_cast<int>(std::floor((z - tile->originZ) / (kGridStep * 2.0))), 0, kCellsPerAxis - 1);
        const double offsetX = x - tile->originX - (cellX * 2 + 1) * kGridStep;
        const double offsetZ = z - tile->originZ - (cellZ * 2 + 1) * kGridStep;
        const int type = std::abs(offsetX) >= std::abs(offsetZ) ? (offsetX >= 0.0 ? 0 : 2) : (offsetZ >= 0.0 ? 1 : 3);
        const int cell = cellZ * kCellsPerAxis + cellX;
        if (triangle.tile != tile || triangle.cell != cell || triangle.type != type)
        {
            triangle = MakeTriangle(*tile, cell, type);
        }
        return true;
    }

    // Follow the steepest line down from a point just inside steep ground to the first gentle ground.
    Trace Follow(double x, double z, double startHeight) const
    {
        Triangle triangle;
        double lowest = std::numeric_limits<double>::infinity();
        int stale = 0;
        for (int step = 0; step < kSlideMaxSteps; ++step)
        {
            if (!Locate(x, z, triangle))
            {
                return {kNoGround, x, z, 0.0};
            }
            const int code = CodeOf(*triangle.tile, triangle.cell, triangle.type);
            if (code == kTriangleAbsent)
            {
                return {kNoGround, x, z, 0.0};
            }
            const double offsetX = x - triangle.centerX;
            const double offsetZ = z - triangle.centerZ;
            if (triangle.mask != nullptr)
            {
                const int sampleX = std::clamp(static_cast<int>(std::floor((offsetX + kGridStep) / kRasterStep)), 0, kRasterPerCell - 1);
                const int sampleZ = std::clamp(static_cast<int>(std::floor((offsetZ + kGridStep) / kRasterStep)), 0, kRasterPerCell - 1);
                const int sample = sampleZ * kRasterPerCell + sampleX;
                // The mask lacks ground on layer pieces; a corner sample is ground all the same.
                if ((triangle.mask[sample >> 3] >> (sample & 7) & 1) == 0 && !triangle.tile->surfaceData.IsCornerSample(triangle.cell, sample))
                {
                    return {kObstacle, x, z, 0.0};
                }
            }
            const double height = triangle.sloped ? triangle.height + triangle.gradientX * offsetX + triangle.gradientZ * offsetZ : lowest;
            const double drop = startHeight - height;
            if (IsGentle(code))
            {
                return {drop < kFallTiers.back() ? kLanded : kTooDeep, x, z, drop};
            }
            if (!(drop < kFallTiers.back()))
            {
                return {kTooDeep, x, z, drop};
            }
            if (height < lowest - kSlideLowerTolerance)
            {
                lowest = height;
                stale = 0;
            }
            else if (++stale >= kSlideStaleSteps)
            {
                break;
            }
            const double slope = std::hypot(triangle.gradientX, triangle.gradientZ);
            x -= kSlideStep * triangle.gradientX / slope;
            z -= kSlideStep * triangle.gradientZ / slope;
        }
        return {kStuck, x, z, 0.0};
    }

    // Find the sample nearest to a terrain position that a player can stand on and the search reaches, in a tile's samples.
    // Within reach samples of the position's own one; only within distance yards of it, and on one triangle when given.
    bool FindSample(const CompiledTile& base, double x, double z, int reach, double distance, const CompiledTile* onTile, int onTriangle,
        int& foundX, int& foundZ) const
    {
        const int centerX = static_cast<int>(std::floor((x - base.originX) / kRasterStep));
        const int centerZ = static_cast<int>(std::floor((z - base.originZ) / kRasterStep));
        double best = distance;
        bool found = false;
        for (int sampleZ = centerZ - reach; sampleZ <= centerZ + reach; ++sampleZ)
        {
            for (int sampleX = centerX - reach; sampleX <= centerX + reach; ++sampleX)
            {
                const double apart = std::hypot(base.originX + (sampleX + 0.5) * kRasterStep - x, base.originZ + (sampleZ + 0.5) * kRasterStep - z);
                if (apart >= best)
                {
                    continue;
                }
                // Terrain +X is the tile with the next lower tileY, and terrain +Z the one with the next lower tileX.
                const int acrossX = sampleX < 0 ? -1 : sampleX >= kRasterSide ? 1 : 0;
                const int acrossZ = sampleZ < 0 ? -1 : sampleZ >= kRasterSide ? 1 : 0;
                const CompiledTile* tile = TileAt(base.tileY - acrossX, base.tileX - acrossZ);
                if (tile == nullptr)
                {
                    continue;
                }
                const int localX = sampleX - acrossX * kRasterSide;
                const int localZ = sampleZ - acrossZ * kRasterSide;
                const int cell = localZ / kRasterPerCell * kCellsPerAxis + localX / kRasterPerCell;
                const int sample = localZ % kRasterPerCell * kRasterPerCell + localX % kRasterPerCell;
                const int type = SampleTriangles()[sample];
                if ((onTile != nullptr && (tile != onTile || type * kTrianglesPerType + cell != onTriangle)) || !IsGentle(CodeOf(*tile, cell, type))
                    || tile->surfaceData.IsCornerSample(cell, sample) || !MajorPieceHolds(MaskOf(*tile, cell), type, sample))
                {
                    continue;
                }
                best = apart;
                foundX = sampleX;
                foundZ = sampleZ;
                found = true;
            }
        }
        return found;
    }

    void TraceTile(CompiledTile& tile, Counts& counts) const
    {
        for (int triangle = 0; triangle < kTriangleSlotCount; ++triangle)
        {
            const int cell = triangle % kTrianglesPerType;
            const int type = triangle / kTrianglesPerType;
            if (tile.levels[cell] > 0 || tile.fineCodes[triangle] != kTriangleSteep)
            {
                continue;
            }
            const Triangle steep = MakeTriangle(tile, cell, type);
            for (int side = 0; side < 3; ++side)
            {
                TraceEdge(tile, steep, side, counts);
            }
        }
    }

    // Trace the slide over one side of a steep triangle, in from the gentle triangle beyond it.
    void TraceEdge(CompiledTile& tile, const Triangle& steep, int side, Counts& counts) const
    {
        const int* entry = kNeighbors[steep.type][side];
        const bool external = entry[1] != 0 || entry[2] != 0;
        int cellX = steep.cell % kCellsPerAxis + entry[1];
        int cellZ = steep.cell / kCellsPerAxis + entry[2];
        const CompiledTile* gentleTile = &tile;
        if (cellX < 0 || cellX >= kCellsPerAxis || cellZ < 0 || cellZ >= kCellsPerAxis)
        {
            gentleTile = TileAt(tile.tileY - entry[1], tile.tileX - entry[2]);
            cellX = (cellX + kCellsPerAxis) % kCellsPerAxis;
            cellZ = (cellZ + kCellsPerAxis) % kCellsPerAxis;
        }
        const int gentleCell = cellZ * kCellsPerAxis + cellX;
        if (gentleTile == nullptr || !IsGentle(CodeOf(*gentleTile, gentleCell, entry[0])))
        {
            return;
        }
        const std::uint8_t* gentleMask = MaskOf(*gentleTile, gentleCell);
        const int bit = external ? steep.type : entry[0] == (steep.type + 1) % kTriangleTypeCount ? 4 + steep.type : 4 + entry[0];
        const int gentleBit = external ? entry[0] : bit;
        if ((steep.mask != nullptr && (steep.mask[kSampleMaskBytes] >> bit & 1) == 0)
            || (gentleMask != nullptr && (gentleMask[kSampleMaskBytes] >> gentleBit & 1) == 0))
        {
            return;
        }

        // The edge's middle and direction, and the direction across it into the steep triangle.
        const double middleX = steep.centerX + (entry[3] - 2) * kGridStep / 2.0;
        const double middleZ = steep.centerZ + (entry[4] - 2) * kGridStep / 2.0;
        double alongX = middleX - steep.centerX;
        double alongZ = middleZ - steep.centerZ;
        double half = std::hypot(alongX, alongZ);
        if (external)
        {
            std::swap(alongX, alongZ);
            half = kGridStep;
        }
        const double alongLength = std::hypot(alongX, alongZ);
        alongX /= alongLength;
        alongZ /= alongLength;
        double acrossX = -alongZ;
        double acrossZ = alongX;
        const double towardX = steep.centerX + kSideX[steep.type] * kGridStep * 2.0 / 3.0 - middleX;
        const double towardZ = steep.centerZ + kSideZ[steep.type] * kGridStep * 2.0 / 3.0 - middleZ;
        if (acrossX * towardX + acrossZ * towardZ < 0.0)
        {
            acrossX = -acrossX;
            acrossZ = -acrossZ;
        }
        const double descent = -(steep.gradientX * acrossX + steep.gradientZ * acrossZ) / std::hypot(steep.gradientX, steep.gradientZ);
        if (descent < kSlideMinDescent)
        {
            return;
        }

        // Trace from several places along the edge, the middle first, since a player does not leave it at an exact point.
        ++counts.edges;
        Trace middle{};
        double drop = 0.0;
        for (std::size_t index = 0; index < kSlideStarts.size(); ++index)
        {
            const double x = middleX + alongX * half * kSlideStarts[index] + acrossX * kSlideStartInset;
            const double z = middleZ + alongZ * half * kSlideStarts[index] + acrossZ * kSlideStartInset;
            const Trace trace = Follow(x, z, steep.height + steep.gradientX * (x - steep.centerX) + steep.gradientZ * (z - steep.centerZ));
            if (trace.result != kLanded)
            {
                ++counts.results[trace.result];
                return;
            }
            if (index == 0)
            {
                middle = trace;
            }
            else if (std::hypot(trace.x - middle.x, trace.z - middle.z) > kSlideLandingSpread)
            {
                ++counts.spread;
                return;
            }
            drop = std::max(drop, trace.drop);
        }

        Slide slide{};
        if (!FindSample(*gentleTile, middleX, middleZ, static_cast<int>(kSlideMouthReach / kRasterStep) + 1, kSlideMouthReach, gentleTile,
                entry[0] * kTrianglesPerType + gentleCell, slide.mouthX, slide.mouthZ)
            || !FindSample(*gentleTile, middle.x, middle.z, kSlideLandingReach, std::numeric_limits<double>::infinity(), nullptr, 0, slide.landingX, slide.landingZ)
            || std::abs(slide.landingX - slide.mouthX) > kSlideMaxOffset || std::abs(slide.landingZ - slide.mouthZ) > kSlideMaxOffset)
        {
            ++counts.placing;
            return;
        }
        slide.drop = std::max(0, static_cast<int>(std::ceil(drop * kSlideDropScale)));
        if (!(slide.drop / kSlideDropScale < kFallTiers.back()))
        {
            ++counts.results[kTooDeep];
            return;
        }
        ++counts.results[kLanded];
        const std::lock_guard<std::mutex> lock(mutex_);
        const_cast<CompiledTile*>(gentleTile)->slides.push_back(slide);
    }

    mutable std::mutex mutex_; // Guards the tiles' slides: an edge on a seam belongs to the tile of its gentle side.
};

// Finish the joined tiles that which marks, or all of them without it, on all cores.
void FinishJoinedTiles(std::vector<CompiledTile>& tiles, const std::vector<std::uint8_t>* which)
{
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
            if (which != nullptr && !(*which)[index])
            {
                continue;
            }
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
}

// Keep where walks to the flight points end, by the final numbers of the layer pieces, once the tiles are joined for the last time.
void KeepFlightFloors(std::vector<CompiledTile>& tiles)
{
    for (CompiledTile& tile : tiles)
    {
        for (FlightFloor floor : tile.surfaceData.flightFloors)
        {
            if (floor.node >= static_cast<std::uint32_t>(kLayerNodeBase))
            {
                const std::int32_t node = tile.surfaceData.pieceNode[floor.node - kLayerNodeBase];
                if (node < 0)
                {
                    continue; // Unreached, so it was dropped; reported as a flight point without a place.
                }
                floor.node = static_cast<std::uint32_t>(node);
            }
            tile.flightFloors.push_back(floor);
        }
    }
}

// Free what the tiles held only to be joined and finished.
void ReleaseSurfaceData(std::vector<CompiledTile>& tiles)
{
    for (CompiledTile& tile : tiles)
    {
        tile.surfaceData = {};
        tile.occupiedSlots = {};
        tile.heightBytes = {};
    }
}

// The flight points of a map on one tile, and the transport stops whose dock may be on it.
std::vector<FlightSeed> TileSeeds(const std::vector<FlightSeed>& seeds, int tileY, int tileX)
{
    std::vector<FlightSeed> found;
    for (const FlightSeed& seed : seeds)
    {
        const double aside = std::max(std::abs((31.5 - tileY) * kTileSize - seed.worldY), std::abs((31.5 - tileX) * kTileSize - seed.worldX));
        if (seed.dock ? aside <= kTileSize / 2.0 + kDockReach : seed.tileY == tileY && seed.tileX == tileX)
        {
            found.push_back(seed);
        }
    }
    return found;
}

// Compile a tile, culling nothing yet; with cacheFile, write its surfaces at the cull point there for ResumeTile. seeds are
// the map's flight points.
CompiledTile CompileTile(const fs::path& inputPath, const ObstacleSet& obstacles, const LiquidRules& liquids,
    const std::vector<FlightSeed>& seeds, const fs::path* cacheFile = nullptr)
{
    CompiledTile tile;
    tile.report = obstacles.report;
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
    // The tile index gives the exact origin; exported vertices are rounded, and tiles missing terrain chunks span less than a tile.
    const double originX = (31 - tile.tileY) * kTileSize;
    const double originZ = (31 - tile.tileX) * kTileSize;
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
        const double gridXValue = (vertex.x - originX) / kGridStep;
        const double gridZValue = (vertex.z - originZ) / kGridStep;
        const int gridX = static_cast<int>(std::llround(gridXValue));
        const int gridZ = static_cast<int>(std::llround(gridZValue));
        if (gridX < 0 || gridX >= kGridSide || gridZ < 0 || gridZ >= kGridSide)
        {
            Fail("terrain vertex falls outside the expected 257 by 257 lattice");
        }
        maximumGridError = std::max({
            maximumGridError,
            std::abs(vertex.x - (originX + gridX * kGridStep)),
            std::abs(vertex.z - (originZ + gridZ * kGridStep)),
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

    LiquidColumns liquidColumns;
    timer.Mark(kStageTopology);
    tile.liquids = ClassifyLiquids(inputPath, tile.tileY, tile.tileX, liquids, occupiedSlots, heightBytes, minimumHeight, heightScale,
        liquidColumns);
    SampleWmoLiquids(obstacles, tile.tileY, tile.tileX, originX, originZ, liquidColumns);
    timer.Mark(kStageLiquids);
    SurfaceState state(obstacles.player.height);
    tile.cullPointSurfaces = BuildSurfaces(obstacles, tile.tileY, tile.tileX, originX, originZ, occupiedSlots, heightBytes,
        minimumHeight, heightScale, state, liquidColumns);
    if (cacheFile != nullptr)
    {
        StageTimer cacheTimer;
        state.Write(*cacheFile);
        cacheTimer.Mark(kStageCache);
    }
    tile.surfaces = CullSurfaces(state, tile.cullPointSurfaces, obstacles, tile.tileY, tile.tileX, originX, originZ, occupiedSlots,
        heightBytes, minimumHeight, heightScale, tile.surfaceData, nullptr, {}, TileSeeds(seeds, tile.tileY, tile.tileX));
    // The triangles are coded once the tiles are joined (see FinishSurfaceTile).
    tile.occupiedSlots = std::move(occupiedSlots);
    tile.heightBytes = std::move(heightBytes);
    tile.heightMinimum = minimumHeight;
    tile.heightScale = heightScale;
    tile.originX = originX;
    tile.originZ = originZ;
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

// Cull and encode a compiled tile's surfaces again from its cached state at the cull point, culling the components cull
// names and moving the samples of seamCorners to layer pieces, as a compile of the tile with them would.
void ResumeTile(CompiledTile& tile, const ObstacleSet& obstacles, const fs::path& cacheFile, const std::vector<std::int32_t>& cull,
    const std::vector<std::uint32_t>& seamCorners, const std::vector<FlightSeed>& seeds)
{
    StageTimer timer;
    SurfaceState state(obstacles.player.height);
    state.ground = RasterGround(tile.occupiedSlots, tile.heightBytes, tile.heightMinimum, tile.heightScale);
    state.steep = SteepSlots(tile.heightBytes, tile.heightMinimum, tile.heightScale);
    state.Read(cacheFile);
    timer.Mark(kStageCache);
    tile.surfaceData = SurfaceEncoding{};
    tile.surfaces = CullSurfaces(state, tile.cullPointSurfaces, obstacles, tile.tileY, tile.tileX, tile.originX, tile.originZ,
        tile.occupiedSlots, tile.heightBytes, tile.heightMinimum, tile.heightScale, tile.surfaceData, &cull,
        seamCorners, TileSeeds(seeds, tile.tileY, tile.tileX));
}

void PrintTileReport(const CompiledTile& tile)
{
    std::cout << "Tile: adt_" << tile.tileY << "_" << tile.tileX << '\n'
        << "Vertices: " << tile.vertexCount << " (height samples: " << tile.sampleCount << '/' << kHeightSampleCount << ")\n"
        << "Triangles: " << tile.faceCount << " (missing slots: " << kTriangleSlotCount - tile.faceCount << ")\n"
        << "Fine triangles: " << tile.walkableCount << " walkable, " << tile.steepCount << " steep, "
            << tile.incompleteCount << " absent for a missing height, " << tile.carvedCount << " carved\n"
        << "Maximum height quantization error: " << tile.maximumHeightError << '\n'
        << "Maximum horizontal grid reconstruction error: " << tile.maximumGridError << '\n'
        << "Packed payload bytes: " << tile.cellMap.size() + tile.fineTriangles.size() << " (cell map " << tile.cellMap.size()
            << ", fine triangles " << tile.fineTriangles.size() << ")\n";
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

struct GraphLeaf
{
    int tile;
    int triangle; // Canonical triangle ID, or -1 for a layer piece.
    int type;
    int leafX;
    int leafZ;
    int size;
    int cluster;
    int moveClass = 0;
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
    int direction = -1; // A link's direction (0 within a cell, else the side plus one), or -1 for another portal.
    int slide = -1; // Index of the slide, or -1. A slide leads one way, from leafA to leafB, and its position is its landing.
    int sampleA = -1; // A link's or slide's sample of leafA's cell next to its crossing or at its mouth, or -1.
    int sampleB = -1; // Its sample of leafB's cell next to its crossing or at its landing, or -1.
};

/// Where a route crosses a portal, and the samples of its two leaves' cells next to the crossing, or -1 where it is the midpoint.
struct PortalPlace
{
    double worldX;
    double worldY;
    int sampleA = -1;
    int sampleB = -1;
};

/// A slide as the graph sees it.
struct GraphSlide
{
    int tile;
    Slide data;
    int leafA; // The leaf it starts on.
    int leafB; // The leaf it lands on.
    double mouthX; // World position of its start.
    double mouthY;
    double landingX;
    double landingY;
    double length;
    int tier; // Index in kFallTiers of the lowest fall limit that allows it.
};

struct LeafPortal
{
    int portal;
    int side;
};

/// A hash map from int keys to values, open addressed, that keeps its memory when cleared: a std::unordered_map allocates a node per
/// key, and the searches that use this one insert millions of keys. Clearing visits only the slots in use.
template <typename Value>
class FlatIntMap
{
public:
    void Clear()
    {
        for (const std::uint32_t slot : used_)
        {
            filled_[slot] = 0;
        }
        used_.clear();
    }

    Value* Find(int key)
    {
        if (used_.empty())
        {
            return nullptr;
        }
        for (std::uint32_t slot = Home(key);; slot = (slot + 1) & mask_)
        {
            if (!filled_[slot])
            {
                return nullptr;
            }
            if (keys_[slot] == key)
            {
                return &values_[slot];
            }
        }
    }

    const Value* Find(int key) const
    {
        return const_cast<FlatIntMap*>(this)->Find(key);
    }

    // The value of a key and whether it was inserted, as std::unordered_map::emplace; the pointer lasts until the next insertion.
    std::pair<Value*, bool> Emplace(int key, const Value& value)
    {
        if ((used_.size() + 1) * 2 > keys_.size())
        {
            Grow();
        }
        for (std::uint32_t slot = Home(key);; slot = (slot + 1) & mask_)
        {
            if (!filled_[slot])
            {
                filled_[slot] = 1;
                keys_[slot] = key;
                values_[slot] = value;
                used_.push_back(slot);
                return {&values_[slot], true};
            }
            if (keys_[slot] == key)
            {
                return {&values_[slot], false};
            }
        }
    }

private:
    std::uint32_t Home(int key) const
    {
        return static_cast<std::uint32_t>((static_cast<std::uint64_t>(static_cast<std::uint32_t>(key)) * 0x9E3779B97F4A7C15ull) >> 32) & mask_;
    }

    void Grow()
    {
        std::vector<int> keys = std::move(keys_);
        std::vector<Value> values = std::move(values_);
        std::vector<std::uint32_t> used = std::move(used_);
        const std::size_t size = std::max<std::size_t>(64, keys.size() * 2);
        keys_.assign(size, 0);
        values_.assign(size, Value{});
        filled_.assign(size, 0);
        used_.clear();
        mask_ = static_cast<std::uint32_t>(size - 1);
        for (const std::uint32_t slot : used)
        {
            Emplace(keys[slot], values[slot]);
        }
    }

    std::vector<int> keys_;
    std::vector<Value> values_;
    std::vector<std::uint8_t> filled_;
    std::vector<std::uint32_t> used_;
    std::uint32_t mask_ = 0;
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

// Run one step of the compile, reporting how long it took.
template <typename Step>
void RunTimedStep(const char* name, Step step)
{
    const auto start = std::chrono::steady_clock::now();
    std::cout << name << "...\n" << std::flush;
    step();
    std::cout << "  " << name << ": done in "
        << FormatDuration(std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count()) << '\n' << std::flush;
}

using MoveLengths = std::array<double, kMoveClassCount>; // Yards moved in each movement class.

/// A point of a path between two entrances while it is straightened, with the layer pieces on its two sides, or -1 for the ground.
struct PathPoint
{
    double worldX;
    double worldY;
    int inPiece;
    int outPiece;
    bool joins = false; // A link crossing within the path, which lies on both; the path's ends count only on the surface it has there.
    bool mouth = false; // The start of a slide, whose landing is the next point.
    bool landing = false; // The end of a slide.
};

/// An edge between two entrances of a cluster: the target's index, the stored length in each class, in eighths of a yard, and the
/// straightened path from the source's crossing to the target's.
struct GraphEdge
{
    int target;
    std::array<std::uint16_t, kMoveClassCount> lengths;
    int tier; // Index in kFallTiers of the lowest fall limit that allows it.
    std::vector<PathPoint> points;
};

/// The cluster graph's edges in one direction, as seconds between numbered entrances. Flat, as every landmark search scans all of it.
struct LandmarkGraph
{
    struct Arc
    {
        int node;
        float seconds;
    };
    std::vector<std::size_t> start; // First arc of each entrance, and the end.
    std::vector<Arc> arcs;
};

/// A route landmark candidates are judged on.
struct TrainingRoute
{
    std::vector<std::uint32_t> savers; // For each entrance the search expands and no chosen landmark saves yet, the candidates that would.
    std::size_t expanded = 0; // Entrances it expands without landmarks.
};

/// A path kept between two entrances: its length in each class, its tier and its straightened points.
struct EdgeVariant
{
    MoveLengths lengths;
    int tier;
    std::vector<PathPoint> points;
};

/// A move between two portals of a cluster, across one leaf.
struct GraphArc
{
    int target; // Index of the portal among the cluster's.
    int moveClass;
    double length;
    int leaf;
    int slide = -1; // The slide it ends with, or -1; length is then the walk to its mouth.
};

constexpr int kGroundSurface = -1;
constexpr int kNoSurface = -2;
constexpr double kGroundLookBack = 1.5; // Samples before the end of the ground from which a segment is followed onto a layer piece.
constexpr int kGroundLookAhead = 40; // Samples after that within which it must reach one.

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

    // Build the search graph, and the flights between the flight points given.
    TravelLinkData Build(const std::vector<FlightSeed>& seeds, const std::vector<Flight>& flights)
    {
        TravelLinkData travelLinkData;
        RunTimedStep("Collecting leaves", [&]() { CollectLeaves(); });
        RunTimedStep("Collecting portals", [&]() { CollectPortals(); });
        RunTimedStep("Choosing slides", [&]() { ChooseSlides(); });
        RunTimedStep("Grouping cluster entrances", [&]() { CollectEntrances(); });
        RunTimedStep("Computing intra-cluster costs", [&]() { ComputeIntraClusterCosts(); });
        RunTimedStep("Computing hub reachability", [&]() { ComputeHubReachability(); });
        RunTimedStep("Choosing landmarks", [&]() { ChooseLandmarks(seeds, flights, travelLinkData); });
        RunTimedStep("Encoding cluster graphs", [&]() { EncodeTiles(); });
        return travelLinkData;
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
    // Each leaf's portals, as leaf and portal in the order found, until they are packed into leafPortals_. Flat: a list per leaf cost an
    // allocation or more for each of millions of leaves.
    std::vector<std::pair<int, LeafPortal>> portalEntries_;
    std::vector<GraphSlide> slides_;
    // Entrance portal: hubs it reaches and hubs reaching it, for each fall tier.
    std::unordered_map<int, std::array<std::pair<std::uint16_t, std::uint16_t>, kFallTierCount>> hubMasks_;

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
                        const std::uint8_t code = level > 0 ? kTriangleWalkable : view.tile->fineCodes[triangle];
                        if (code == kTriangleAbsent || code == kTriangleSteep)
                        {
                            continue;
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
                        leaf.moveClass = view.tile->MoveClass(triangle);
                        view.leafIndex[triangle] = static_cast<int>(leaves_.size());
                        clusterLeaves_[leaf.cluster].push_back(static_cast<int>(leaves_.size()));
                        leaves_.push_back(leaf);
                    }
                }
            }

            // Layer pieces: one leaf each, in the cluster of its cell, never steep, walked or swum by their class.
            for (int cell = 0; cell < kTrianglesPerType; ++cell)
            {
                const std::int32_t record = view.layerCell[cell];
                if (record < 0)
                {
                    continue;
                }
                const int count = view.tile->layerCells[static_cast<std::size_t>(record) + 4];
                const std::size_t firstPiece = ReadU16(view.tile->layerCells, static_cast<std::size_t>(record) + 2);
                for (int piece = 0; piece < count; ++piece)
                {
                    GraphLeaf leaf{};
                    leaf.moveClass = ReadU16(view.tile->layerPieces, (firstPiece + piece) * kLayerPieceBytes) >> kPieceClassShift;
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
        portalEntries_.clear();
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
                    portal.worldX = view.tile->originZ + (leaf.leafZ * 4 + entry[4] * leaf.size) * kRuntimeGridStep / 2;
                    portal.worldY = view.tile->originX + (leaf.leafX * 4 + entry[3] * leaf.size) * kRuntimeGridStep / 2;
                    const int portalIndex = static_cast<int>(portals_.size());
                    portals_.push_back(portal);
                    portalEntries_.push_back({index, {portalIndex, side}});
                    portalEntries_.push_back({neighborIndex, {portalIndex, neighborSide}});
                });
            }
        }
        CollectLinkPortals();
        PackPortalLists();
    }

    // Group portalEntries_ by leaf, keeping each leaf's portals in the order found.
    void PackPortalLists()
    {
        leafPortalStart_.assign(leaves_.size() + 1, 0);
        for (const auto& [leaf, portal] : portalEntries_)
        {
            ++leafPortalStart_[leaf + 1];
        }
        for (std::size_t index = 0; index < leaves_.size(); ++index)
        {
            leafPortalStart_[index + 1] += leafPortalStart_[index];
        }
        leafPortals_.resize(portalEntries_.size());
        std::vector<std::size_t> next(leafPortalStart_.begin(), leafPortalStart_.end() - 1);
        for (const auto& [leaf, portal] : portalEntries_)
        {
            leafPortals_[next[leaf]++] = portal;
        }
    }

    // Add a portal for every link, from the record its owner holds, located between the two samples where it crosses, as
    // the runtime's GetLinkPortal does.
    void CollectLinkPortals()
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
                        // Steep ground is no leaf, so a link to it leads nowhere.
                        missing += sourceLeaf < 0 || targetView == nullptr || target >= kLayerNodeBase
                            || targetView->tile->fineCodes[target * kTrianglesPerType + targetCell] != kTriangleSteep ? 1 : 0;
                        continue;
                    }
                    if (target >= kLayerNodeBase && KeyOf(leaves_[targetLeaf]) < KeyOf(leaves_[sourceLeaf]))
                    {
                        continue;
                    }

                    // Between the centers of the two samples, in samples from the tile origin.
                    double sampleX = cell % kCellsPerAxis * kRasterPerCell + sample % kRasterPerCell + 0.5;
                    double sampleZ = cell / kCellsPerAxis * kRasterPerCell + sample / kRasterPerCell + 0.5;
                    int targetSample = sample;
                    if (direction > 0)
                    {
                        sampleX += kSideX[direction - 1] * 0.5;
                        sampleZ += kSideZ[direction - 1] * 0.5;
                        targetSample = (sample / kRasterPerCell + kSideZ[direction - 1] + kRasterPerCell) % kRasterPerCell * kRasterPerCell
                            + (sample % kRasterPerCell + kSideX[direction - 1] + kRasterPerCell) % kRasterPerCell;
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
                                targetSample = otherSample;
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
                    portal.worldX = tile.originZ + sampleZ * kRuntimeRasterStep;
                    portal.worldY = tile.originX + sampleX * kRuntimeRasterStep;
                    portal.sampleA = sample;
                    portal.sampleB = targetSample;
                    portal.direction = direction;
                    const int portalIndex = static_cast<int>(portals_.size());
                    portals_.push_back(portal);
                    portalEntries_.push_back({sourceLeaf, {portalIndex, kLinkPortalSide}});
                    portalEntries_.push_back({targetLeaf, {portalIndex, kLinkPortalSide}});
                }
            }
        }
        if (missing > 0)
        {
            std::cout << "Warning: " << missing << " links name a node that is not a leaf\n";
        }
    }

    // Where a move across a leaf starts after a portal: a slide ends at its landing, which is its position.
    // Where it ends before one: at a slide's mouth.
    double WalkLength(const GraphPortal& from, const GraphPortal& to) const
    {
        const double endX = to.slide >= 0 ? slides_[to.slide].mouthX : to.worldX;
        const double endY = to.slide >= 0 ? slides_[to.slide].mouthY : to.worldY;
        return std::hypot(endX - from.worldX, endY - from.worldY);
    }

    double SlideLength(const GraphPortal& portal) const
    {
        return portal.slide >= 0 ? slides_[portal.slide].length : 0.0;
    }

    int SlideTier(const GraphPortal& portal) const
    {
        return portal.slide >= 0 ? slides_[portal.slide].tier : 0;
    }

    // The ground leaf holding a sample, numbered from a tile's origin and possibly on a neighboring tile; -1 without one.
    int LeafAtSample(const GraphTileView& base, int sampleX, int sampleZ) const
    {
        const int acrossX = sampleX < 0 ? -1 : sampleX >= kRasterSide ? 1 : 0;
        const int acrossZ = sampleZ < 0 ? -1 : sampleZ >= kRasterSide ? 1 : 0;
        const GraphTileView* view = View(base.tile->tileY - acrossX, base.tile->tileX - acrossZ);
        if (view == nullptr)
        {
            return -1;
        }
        sampleX -= acrossX * kRasterSide;
        sampleZ -= acrossZ * kRasterSide;
        int level = 0;
        int leafX = 0;
        int leafZ = 0;
        int size = 1;
        AdaptiveCell(*view, sampleX / kRasterPerCell, sampleZ / kRasterPerCell, level, leafX, leafZ, size);
        // As SampleTriangles: a sample on a diagonal belongs to the lower type.
        const double x = sampleX + 0.5 - (leafX + size / 2.0) * kRasterPerCell;
        const double z = sampleZ + 0.5 - (leafZ + size / 2.0) * kRasterPerCell;
        const int type = x >= std::abs(z) ? 0 : z >= std::abs(x) ? 1 : -x >= std::abs(z) ? 2 : 3;
        return view->leafIndex[type * kTrianglesPerType + leafZ * kCellsPerAxis + leafX];
    }

    // The shortest way from a slide's mouth to its landing without it, over ground and the slides already kept, if it is at most
    // limit yards; infinity otherwise. keptFrom lists the kept slides by the leaf they start on.
    /// The slides kept so far in a cluster, by the leaf of their mouth, each leaf's in the order kept; and the buffers of DetourLength.
    /// Reused from slide to slide and cluster to cluster.
    struct DetourScratch
    {
        using QueueEntry = std::pair<double, int>;
        FlatIntMap<std::pair<int, int>> keptFrom; // Leaf to its first and last entry in keptSlide.
        std::vector<int> keptSlide;
        std::vector<int> keptNext; // The next entry of the same leaf, or -1.
        FlatIntMap<double> distance;
        std::vector<QueueEntry> queue; // A heap, as std::priority_queue keeps it.
        std::vector<int> order;
    };

    double DetourLength(const GraphSlide& slide, double limit, DetourScratch& scratch) const
    {
        using QueueEntry = DetourScratch::QueueEntry;
        std::vector<QueueEntry>& queue = scratch.queue;
        FlatIntMap<double>& distance = scratch.distance;
        const auto push = [&](double cost, int node)
        {
            queue.push_back({cost, node});
            std::push_heap(queue.begin(), queue.end(), std::greater<QueueEntry>());
        };
        queue.clear();
        distance.Clear();
        double best = std::numeric_limits<double>::infinity();
        const auto enter = [&](auto& self, int leafIndex, int enteredSide, double worldX, double worldY, double cost) -> void
        {
            if (leafIndex == slide.leafB)
            {
                best = std::min(best, cost + std::hypot(slide.landingX - worldX, slide.landingY - worldY));
            }
            for (std::size_t entry = leafPortalStart_[leafIndex]; entry < leafPortalStart_[leafIndex + 1]; ++entry)
            {
                const LeafPortal& next = leafPortals_[entry];
                if (next.side == enteredSide)
                {
                    continue;
                }
                const GraphPortal& target = portals_[next.portal];
                const double candidate = cost + std::hypot(target.worldX - worldX, target.worldY - worldY);
                if (candidate + std::hypot(slide.landingX - target.worldX, slide.landingY - target.worldY) > limit)
                {
                    continue;
                }
                const auto [known, inserted] = distance.Emplace(next.portal, candidate);
                if (inserted || candidate < *known)
                {
                    *known = candidate;
                    push(candidate, next.portal);
                }
            }
            const std::pair<int, int>* found = scratch.keptFrom.Find(leafIndex);
            for (int entry = found == nullptr ? -1 : found->first; entry >= 0; entry = scratch.keptNext[entry])
            {
                const int kept = scratch.keptSlide[entry];
                const GraphSlide& other = slides_[kept];
                const double candidate = cost + std::hypot(other.mouthX - worldX, other.mouthY - worldY) + other.length;
                if (candidate + std::hypot(slide.landingX - other.landingX, slide.landingY - other.landingY) > limit)
                {
                    continue;
                }
                const int node = -1 - kept;
                const auto [known, inserted] = distance.Emplace(node, candidate);
                if (inserted || candidate < *known)
                {
                    *known = candidate;
                    self(self, other.leafB, kSlideInSide, other.landingX, other.landingY, candidate);
                }
            }
        };
        enter(enter, slide.leafA, kSlideInSide, slide.mouthX, slide.mouthY, 0.0);
        while (!queue.empty())
        {
            std::pop_heap(queue.begin(), queue.end(), std::greater<QueueEntry>());
            const auto [cost, current] = queue.back();
            queue.pop_back();
            if (cost >= best)
            {
                break;
            }
            if (cost > *distance.Find(current))
            {
                continue;
            }
            const GraphPortal& portal = portals_[current];
            enter(enter, portal.leafA, portal.sideA, portal.worldX, portal.worldY, cost);
            enter(enter, portal.leafB, portal.sideB, portal.worldX, portal.worldY, cost);
        }
        return best <= limit ? best : std::numeric_limits<double>::infinity();
    }

    // Keep the slides that save a detour, make them portals, and encode each tile's slides field: per cluster a uint16 index of its
    // first slide, then per slide two uint24: 9 bits each of its mouth sample within the cluster along X and Z and the low 6 bits of
    // its drop, then 9 bits each of the landing's offset plus 256 and the high 6 bits of the drop.
    void ChooseSlides()
    {
        constexpr int kClusterSamples = kClusterCells * kRasterPerCell;
        std::map<int, std::vector<int>> byCluster;
        std::size_t unplaced = 0;
        for (int slot = 0; slot < static_cast<int>(views_.size()); ++slot)
        {
            const GraphTileView& view = views_[slot];
            CompiledTile& tile = *view.tile;
            std::vector<Slide>& found = tile.slides;
            // Threads found them in any order.
            std::sort(found.begin(), found.end(), [](const Slide& a, const Slide& b)
            {
                return std::tie(a.mouthZ, a.mouthX, a.landingZ, a.landingX, a.drop) < std::tie(b.mouthZ, b.mouthX, b.landingZ, b.landingX, b.drop);
            });
            for (const Slide& data : found)
            {
                GraphSlide slide{};
                slide.tile = slot;
                slide.data = data;
                slide.leafA = LeafAtSample(view, data.mouthX, data.mouthZ);
                slide.leafB = LeafAtSample(view, data.landingX, data.landingZ);
                if (slide.leafA < 0 || slide.leafB < 0)
                {
                    ++unplaced;
                    continue;
                }
                slide.mouthX = tile.originZ + (data.mouthZ + 0.5) * kRuntimeRasterStep;
                slide.mouthY = tile.originX + (data.mouthX + 0.5) * kRuntimeRasterStep;
                slide.landingX = tile.originZ + (data.landingZ + 0.5) * kRuntimeRasterStep;
                slide.landingY = tile.originX + (data.landingX + 0.5) * kRuntimeRasterStep;
                slide.length = std::hypot(slide.landingX - slide.mouthX, slide.landingY - slide.mouthY);
                while (!(data.drop / kSlideDropScale < kFallTiers[slide.tier]))
                {
                    ++slide.tier;
                }
                const int cluster = (tile.tileY * 64 + tile.tileX) * kClustersPerTile + data.mouthZ / kClusterSamples * kClustersPerAxis
                    + data.mouthX / kClusterSamples;
                byCluster[cluster].push_back(static_cast<int>(slides_.size()));
                slides_.push_back(slide);
            }
            found = {};
        }
        if (unplaced > 0)
        {
            Fail(std::to_string(unplaced) + " slides start or land on no leaf");
        }

        // Within a cluster, the lowest falls come first, so that a slide is never dropped for a way that needs a higher fall.
        std::vector<std::pair<int, std::vector<int>*>> clusters;
        for (auto& [cluster, members] : byCluster)
        {
            clusters.push_back({cluster, &members});
        }
        std::vector<char> keep(slides_.size(), 0);
        ParallelFor(clusters.size(), [&](std::size_t index)
        {
            thread_local DetourScratch scratch; // Reused by each thread: a map has thousands of clusters and hundreds of thousands of slides.
            std::vector<int>& order = scratch.order;
            order.assign(clusters[index].second->begin(), clusters[index].second->end());
            std::stable_sort(order.begin(), order.end(), [&](int a, int b)
            {
                return std::tie(slides_[a].tier, slides_[a].length) < std::tie(slides_[b].tier, slides_[b].length);
            });
            scratch.keptFrom.Clear();
            scratch.keptSlide.clear();
            scratch.keptNext.clear();
            for (const int member : order)
            {
                const GraphSlide& slide = slides_[member];
                const double limit = slide.length * kSlideDetourFactor + kSlideDetourAllowance;
                if (DetourLength(slide, limit, scratch) > limit)
                {
                    keep[member] = 1;
                    const int entry = static_cast<int>(scratch.keptSlide.size());
                    scratch.keptSlide.push_back(member);
                    scratch.keptNext.push_back(-1);
                    const auto [ends, inserted] = scratch.keptFrom.Emplace(slide.leafA, {entry, entry});
                    if (!inserted)
                    {
                        scratch.keptNext[ends->second] = entry;
                        ends->second = entry;
                    }
                }
            }
        });

        std::array<std::size_t, kFallTierCount> traced{};
        std::array<std::size_t, kFallTierCount> kept{};
        std::size_t byteCount = 0;
        for (std::size_t index = 0; index < slides_.size(); ++index)
        {
            ++traced[slides_[index].tier];
            kept[slides_[index].tier] += keep[index] ? 1 : 0;
        }
        for (GraphTileView& view : views_)
        {
            std::vector<std::uint8_t> header;
            std::vector<std::uint8_t> records;
            const int tileIndex = view.tile->tileY * 64 + view.tile->tileX;
            for (int local = 0; local < kClustersPerTile; ++local)
            {
                PutU16(header, static_cast<unsigned int>(records.size() / kSlideBytes));
                const auto members = byCluster.find(tileIndex * kClustersPerTile + local);
                std::uint32_t count = 0;
                for (std::size_t member = 0; members != byCluster.end() && member < members->second.size(); ++member)
                {
                    const int index = members->second[member];
                    if (!keep[index])
                    {
                        continue;
                    }
                    const GraphSlide& slide = slides_[index];
                    const Slide& data = slide.data;
                    const auto drop = static_cast<std::uint32_t>(data.drop);
                    PutUnsigned(records, static_cast<std::uint32_t>(data.mouthX % kClusterSamples) | static_cast<std::uint32_t>(data.mouthZ % kClusterSamples) << 9
                        | (drop & 63U) << 18, 3);
                    PutUnsigned(records, static_cast<std::uint32_t>(data.landingX - data.mouthX + 256) | static_cast<std::uint32_t>(data.landingZ - data.mouthZ + 256) << 9
                        | drop >> 6 << 18, 3);
                    if (count >= kSlideClusterSlots || records.size() / kSlideBytes > 0xFFFF)
                    {
                        Fail(DescribeCluster(tileIndex * kClustersPerTile + local) + " has more slides than the format holds");
                    }
                    GraphPortal portal{};
                    portal.key = kSlidePortalBase + static_cast<std::uint32_t>(tileIndex) * kSlideTileSlots
                        + static_cast<std::uint32_t>(local) * kSlideClusterSlots + count++;
                    portal.leafA = slide.leafA;
                    portal.leafB = slide.leafB;
                    portal.sideA = kSlideOutSide;
                    portal.sideB = kSlideInSide;
                    portal.worldX = slide.landingX;
                    portal.worldY = slide.landingY;
                    const auto cellSample = [](int sampleX, int sampleZ)
                    {
                        return (sampleZ % kRasterPerCell + kRasterPerCell) % kRasterPerCell * kRasterPerCell + (sampleX % kRasterPerCell + kRasterPerCell) % kRasterPerCell;
                    };
                    portal.sampleA = cellSample(data.mouthX, data.mouthZ);
                    portal.sampleB = cellSample(data.landingX, data.landingZ);
                    portal.slide = index;
                    const int portalIndex = static_cast<int>(portals_.size());
                    portals_.push_back(portal);
                    portalEntries_.push_back({slide.leafA, {portalIndex, kSlideOutSide}});
                    portalEntries_.push_back({slide.leafB, {portalIndex, kSlideInSide}});
                }
            }
            if (!records.empty())
            {
                header.insert(header.end(), records.begin(), records.end());
                byteCount += header.size();
                view.tile->slideData = std::move(header);
            }
        }
        PackPortalLists();
        portalEntries_ = {};
        std::cout << "Slides by fall:";
        for (int tier = 0; tier < kFallTierCount; ++tier)
        {
            std::cout << ' ' << kept[tier] << " of " << traced[tier] << " kept under " << kFallTiers[tier] << " yd" << (tier + 1 < kFallTierCount ? "," : "");
        }
        std::cout << "; " << byteCount << " bytes\n";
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
                if (leaf.cluster != cluster || (portal.slide >= 0 && which != (reverse ? 0 : 1)))
                {
                    continue;
                }
                for (std::size_t link = leafPortalStart_[leafIndex]; link < leafPortalStart_[leafIndex + 1]; ++link)
                {
                    const LeafPortal& next = leafPortals_[link];
                    const GraphPortal& target = portals_[next.portal];
                    const GraphPortal& start = reverse ? target : portal;
                    const GraphPortal& end = reverse ? portal : target;
                    if (next.side == enteredSide || next.side == (reverse ? kSlideOutSide : kSlideInSide)
                        || std::max(SlideTier(start), SlideTier(end)) > 0)
                    {
                        continue; // Everyone must be able to take the entrance, so only slides of the lowest tier count.
                    }
                    const double candidate = cost + WalkLength(start, end) * (leaf.moveClass == moveClass ? 1.0 : kOtherClassWeight)
                        + SlideLength(end);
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
        std::vector<int> slideEntrances;
        for (int index = 0; index < static_cast<int>(portals_.size()); ++index)
        {
            const GraphPortal& portal = portals_[index];
            const GraphLeaf& a = leaves_[portal.leafA];
            const GraphLeaf& b = leaves_[portal.leafB];
            if (a.cluster == b.cluster)
            {
                continue;
            }
            if (portal.slide >= 0)
            {
                slideEntrances.push_back(index); // No portal beside it leads the same way, so it stands for itself.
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
        for (const int portal : slideEntrances)
        {
            clusterEntrances_[leaves_[portals_[portal].leafA].cluster].push_back(portal);
            clusterEntrances_[leaves_[portals_[portal].leafB].cluster].push_back(portal);
        }
        progress.Finish();
        std::cout << "Entrances: " << represented << " border portals represented by another entrance; " << slideEntrances.size()
            << " slides between clusters\n";
    }

    static GraphEdge EncodeEdge(int cluster, int target, const MoveLengths& lengths, int tier, std::vector<PathPoint> points)
    {
        GraphEdge edge{target, {}, tier, std::move(points)}; // Moved: the path was built for this edge alone.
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
        const int mask = ReadU16(tile.layerPieces, index * kLayerPieceBytes) & static_cast<int>(kPieceMaskLimit);
        return mask == 0
            || (tile.layerMasks[static_cast<std::size_t>(mask - 1) * kSampleMaskBytes + static_cast<std::size_t>(sample >> 3)] >> (sample & 7) & 1) != 0;
    }

    /// The ends of a path segment whose sample walks must pass whichever way an exact tie breaks. Where a segment between points of a
    /// tile's raster runs exactly through a sample corner or along a sample line, rounding alone picks the side sample a walk checks,
    /// and the runtime's rounding may differ from the compiler's; anywhere else such a segment clears a corner by far more than rounding.
    struct SampleTies
    {
        double startX;
        double startY;
        double endX;
        double endY;
        int side = 0; // 0 steps X first at a corner and takes the higher sample on a line; 1 steps Z first and takes the lower.
        bool met = false; // Whether a walk met a tie.
    };

    /// A segment in 1/kPathUnitsPerSample samples from a tile's corner, where both its ends lie on that grid.
    struct TieLine
    {
        bool exact = false;
        std::int64_t x0 = 0;
        std::int64_t z0 = 0;
        std::int64_t dx = 0;
        std::int64_t dz = 0;
        SampleTies* ties = nullptr;

        // Whether the segment runs exactly through the corner before sample (cornerX, cornerZ) of the tile's raster.
        bool AtCorner(std::int64_t cornerX, std::int64_t cornerZ) const
        {
            return exact && dx != 0 && dz != 0 && (cornerX * kPathUnitsPerSample - x0) * dz == (cornerZ * kPathUnitsPerSample - z0) * dx;
        }

        // The sample line the segment runs along on one axis, or false when it runs along none.
        static bool AlongLine(std::int64_t start, std::int64_t delta, std::int64_t& line)
        {
            if (delta != 0 || start % kPathUnitsPerSample != 0)
            {
                return false;
            }
            line = start / kPathUnitsPerSample;
            return true;
        }
    };

    // The tie line of a segment on a tile's raster; not exact when there are no ties or an end lies off the grid.
    static TieLine TieLineOn(const CompiledTile& tile, SampleTies* ties)
    {
        TieLine line;
        if (ties == nullptr)
        {
            return line;
        }
        const auto units = [](double fromOrigin, std::int64_t& value)
        {
            const double scaled = fromOrigin / kRasterStep * kPathUnitsPerSample;
            const double nearest = std::round(scaled);
            value = static_cast<std::int64_t>(nearest);
            return std::abs(scaled - nearest) <= kTieGridTolerance;
        };
        std::int64_t x1 = 0;
        std::int64_t z1 = 0;
        line.exact = units(ties->startY - tile.originX, line.x0) && units(ties->startX - tile.originZ, line.z0) && units(ties->endY - tile.originX, x1)
            && units(ties->endX - tile.originZ, z1);
        line.dx = x1 - line.x0;
        line.dz = z1 - line.z0;
        line.ties = ties;
        return line;
    }

    // Visit the raster samples a segment passes, in order, with positions in samples and the fractions from and to; stop and
    // return false when the visitor does. The visitor gets the sample, the side it was entered through, or -1 for the first, and the
    // fraction at which it was entered. An exact tie line, in the same samples, breaks ties as its side says.
    template <typename Visitor>
    static bool WalkSamples(double x, double z, double slopeX, double slopeZ, double from, double to, const TieLine& tie, Visitor visit)
    {
        constexpr double kNever = std::numeric_limits<double>::infinity();
        x += from * slopeX;
        z += from * slopeZ;
        int sampleX = static_cast<int>(std::floor(x));
        int sampleZ = static_cast<int>(std::floor(z));
        std::int64_t line = 0;
        if (tie.exact && TieLine::AlongLine(tie.x0, tie.dx, line))
        {
            sampleX = static_cast<int>(tie.ties->side == 0 ? line : line - 1);
            slopeX = 0.0;
            tie.ties->met = true;
        }
        if (tie.exact && TieLine::AlongLine(tie.z0, tie.dz, line))
        {
            sampleZ = static_cast<int>(tie.ties->side == 0 ? line : line - 1);
            slopeZ = 0.0;
            tie.ties->met = true;
        }
        double nextX = slopeX > 0 ? from + (sampleX + 1 - x) / slopeX : slopeX < 0 ? from + (sampleX - x) / slopeX : kNever;
        double nextZ = slopeZ > 0 ? from + (sampleZ + 1 - z) / slopeZ : slopeZ < 0 ? from + (sampleZ - z) / slopeZ : kNever;
        int side = -1;
        while (visit(sampleX, sampleZ, side, from))
        {
            if (nextX >= to && nextZ >= to)
            {
                return true;
            }
            bool alongX = nextX <= nextZ;
            if (tie.exact && tie.AtCorner(sampleX + (slopeX > 0 ? 1 : 0), sampleZ + (slopeZ > 0 ? 1 : 0)))
            {
                alongX = tie.ties->side == 0;
                tie.ties->met = true;
            }
            if (alongX)
            {
                sampleX += slopeX > 0 ? 1 : -1;
                from = nextX;
                nextX += 1.0 / std::abs(slopeX);
                side = slopeX > 0 ? 0 : 2;
            }
            else
            {
                sampleZ += slopeZ > 0 ? 1 : -1;
                from = nextZ;
                nextZ += 1.0 / std::abs(slopeZ);
                side = slopeZ > 0 ? 1 : 3;
            }
        }
        return false;
    }

    // The tile view holding a world position as the runtime's GetTileAtWorldPosition finds it, or null off the compiled map.
    const GraphTileView* RuntimeViewAt(double worldX, double worldY) const
    {
        return View(static_cast<int>(std::floor(32.0 - worldY / kRuntimeTileSize)), static_cast<int>(std::floor(32.0 - worldX / kRuntimeTileSize)));
    }

    // Whether a straight segment on the ground is walkable, as the runtime's IsSegmentInteriorWalkable tests it, adding its length
    // in each movement class to lengths. blockedAt gets the fraction at which the leaf that blocks it begins. The arithmetic follows
    // the runtime's step by step, so the two agree on segments that graze a sample line, a diagonal or a leaf boundary.
    // Collinear ties break exact ties in its masked cells' sample walks.
    bool IsGroundLineWalkable(double startX, double startY, double endX, double endY, MoveLengths& lengths, double* blockedAt = nullptr,
        SampleTies* ties = nullptr) const
    {
        const CompiledTile* tieTile = nullptr;
        TieLine tie;
        const double deltaX = endX - startX;
        const double deltaY = endY - startY;
        const double length = std::sqrt(deltaX * deltaX + deltaY * deltaY);
        if (length < kWalkProbe)
        {
            return true;
        }
        const double probeStep = kWalkProbe / length;
        const double crossingTolerance = kWalkCrossingTolerance / length;
        const double gridDeltaX = deltaY / kRuntimeGridStep; // Grid steps along exported X over the whole segment.
        const double gridDeltaZ = deltaX / kRuntimeGridStep;
        const GraphTileView* view = nullptr;
        double progress = 0.0;
        const auto refuse = [&]()
        {
            if (blockedAt != nullptr)
            {
                *blockedAt = progress;
            }
            return false;
        };
        while (progress < 1.0 - crossingTolerance)
        {
            double probe = std::min(1.0, progress + probeStep);
            double worldX = startX + probe * deltaX;
            double worldY = startY + probe * deltaY;
            double gridX = 0.0;
            double gridZ = 0.0;
            if (view != nullptr)
            {
                gridX = (worldY - view->tile->originX) / kRuntimeGridStep;
                gridZ = (worldX - view->tile->originZ) / kRuntimeGridStep;
            }
            if (view == nullptr || gridX < 0.0 || gridX >= kRuntimeGridLast || gridZ < 0.0 || gridZ >= kRuntimeGridLast)
            {
                view = RuntimeViewAt(worldX, worldY);
                if (view == nullptr)
                {
                    // Off the compiled map; allowed only for a vanishing remainder at the segment's end.
                    if (blockedAt != nullptr)
                    {
                        *blockedAt = progress;
                    }
                    return (1.0 - progress) * length < kWalkEdgeTolerance;
                }
                gridX = (worldY - view->tile->originX) / kRuntimeGridStep;
                gridZ = (worldX - view->tile->originZ) / kRuntimeGridStep;

                // A probe in the gap past a tile's edge belongs to the tile the segment is heading into, not the one behind it.
                int neighborY = view->tile->tileY;
                int neighborX = view->tile->tileX;
                if (gridX >= kRuntimeGridLast && deltaY > 0.0)
                {
                    --neighborY;
                }
                else if (gridX < 0.0 && deltaY < 0.0)
                {
                    ++neighborY;
                }
                if (gridZ >= kRuntimeGridLast && deltaX > 0.0)
                {
                    --neighborX;
                }
                else if (gridZ < 0.0 && deltaX < 0.0)
                {
                    ++neighborX;
                }
                if (neighborY != view->tile->tileY || neighborX != view->tile->tileX)
                {
                    if (const GraphTileView* neighbor = View(neighborY, neighborX); neighbor != nullptr)
                    {
                        view = neighbor;
                        gridX = (worldY - view->tile->originX) / kRuntimeGridStep;
                        gridZ = (worldX - view->tile->originZ) / kRuntimeGridStep;
                    }
                }

                // Rounding can leave a gap between neighboring tile grids, which only touches the seam: resume where the segment enters this grid.
                double enter = progress;
                if (gridX < 0.0 && gridDeltaX > 0.0)
                {
                    enter = std::max(enter, probe - gridX / gridDeltaX);
                }
                else if (gridX >= kRuntimeGridLast && gridDeltaX < 0.0)
                {
                    enter = std::max(enter, probe + (kRuntimeGridLast - gridX) / gridDeltaX);
                }
                if (gridZ < 0.0 && gridDeltaZ > 0.0)
                {
                    enter = std::max(enter, probe - gridZ / gridDeltaZ);
                }
                else if (gridZ >= kRuntimeGridLast && gridDeltaZ < 0.0)
                {
                    enter = std::max(enter, probe + (kRuntimeGridLast - gridZ) / gridDeltaZ);
                }
                if (enter > progress && (std::min(enter, 1.0) - progress) * length <= kWalkSeamTolerance * kRuntimeGridStep)
                {
                    if (enter >= 1.0 - crossingTolerance)
                    {
                        return true;
                    }
                    progress = enter;
                    probe = std::min(1.0, progress + probeStep);
                    worldX = startX + probe * deltaX;
                    worldY = startY + probe * deltaY;
                    gridX = (worldY - view->tile->originX) / kRuntimeGridStep;
                    gridZ = (worldX - view->tile->originZ) / kRuntimeGridStep;
                }

                // Rounding can put a seam point just outside the tile that owns it.
                if (gridX < 0.0 && gridX > -kWalkSeamTolerance)
                {
                    gridX = 0.0;
                }
                else if (gridX >= kRuntimeGridLast && gridX < kRuntimeGridLast + kWalkSeamTolerance)
                {
                    gridX = kRuntimeGridLast - kWalkTieTolerance;
                }
                if (gridZ < 0.0 && gridZ > -kWalkSeamTolerance)
                {
                    gridZ = 0.0;
                }
                else if (gridZ >= kRuntimeGridLast && gridZ < kRuntimeGridLast + kWalkSeamTolerance)
                {
                    gridZ = kRuntimeGridLast - kWalkTieTolerance;
                }
                if (gridX < 0.0 || gridX >= kRuntimeGridLast || gridZ < 0.0 || gridZ >= kRuntimeGridLast)
                {
                    return refuse();
                }
            }

            int level = 0;
            int leafX = 0;
            int leafZ = 0;
            int size = 1;
            AdaptiveCell(*view, static_cast<int>(gridX / 2), static_cast<int>(gridZ / 2), level, leafX, leafZ, size);

            // Segment fraction from the probe to where the segment leaves the leaf, or to its end; the piece is at least one probe step
            // long, so the walk always advances.
            const double leafGridX = leafX * 2.0;
            const double leafGridZ = leafZ * 2.0;
            double exit = 1.0 - probe;
            if (gridDeltaX > 0.0)
            {
                exit = std::min(exit, (leafGridX + size * 2 - gridX) / gridDeltaX);
            }
            else if (gridDeltaX < 0.0)
            {
                exit = std::min(exit, (leafGridX - gridX) / gridDeltaX);
            }
            if (gridDeltaZ > 0.0)
            {
                exit = std::min(exit, (leafGridZ + size * 2 - gridZ) / gridDeltaZ);
            }
            else if (gridDeltaZ < 0.0)
            {
                exit = std::min(exit, (leafGridZ - gridZ) / gridDeltaZ);
            }
            const double pieceEnd = std::min(1.0, probe + (exit > probeStep ? exit : probeStep));

            // Both diagonals split the leaf into its four triangles; a crossing at either end of the piece only touches a diagonal.
            const double offsetX = (gridX - leafGridX) / size - 1;
            const double offsetZ = (gridZ - leafGridZ) / size - 1;
            const double slopeX = gridDeltaX / size;
            const double slopeZ = gridDeltaZ / size;
            const double first = progress + crossingTolerance;
            const double last = pieceEnd - crossingTolerance;
            double cuts[4] = {progress, pieceEnd, pieceEnd, pieceEnd};
            int count = 1;
            const double slopeDifference = slopeX - slopeZ;
            const double slopeSum = slopeX + slopeZ;
            if (slopeDifference > kWalkParallelEpsilon || slopeDifference < -kWalkParallelEpsilon)
            {
                const double crossing = probe + (offsetZ - offsetX) / slopeDifference;
                if (crossing > first && crossing < last)
                {
                    cuts[count++] = crossing;
                }
            }
            if (slopeSum > kWalkParallelEpsilon || slopeSum < -kWalkParallelEpsilon)
            {
                const double crossing = probe - (offsetX + offsetZ) / slopeSum;
                if (crossing > first && crossing < last)
                {
                    cuts[count++] = crossing;
                    if (count == 3 && cuts[2] < cuts[1])
                    {
                        std::swap(cuts[1], cuts[2]);
                    }
                }
            }
            cuts[count] = pieceEnd;
            for (int piece = 0; piece < count; ++piece)
            {
                const double middle = (cuts[piece] + cuts[piece + 1]) / 2 - probe;
                const double x = offsetX + middle * slopeX;
                const double z = offsetZ + middle * slopeZ;
                // Triangle types 0 to 3 lie toward +x, +z, -x and -z; only a piece near a diagonal is checked against more than one.
                const double absX = x < 0.0 ? -x : x;
                const double absZ = z < 0.0 ? -z : z;
                const double difference = absX - absZ;
                bool inside[4] = {};
                if (difference > kWalkDiagonalBand)
                {
                    inside[x > 0.0 ? 0 : 2] = true;
                }
                else if (difference < -kWalkDiagonalBand)
                {
                    inside[z > 0.0 ? 1 : 3] = true;
                }
                else
                {
                    const double tieX = absX - kWalkTieTolerance;
                    const double tieZ = absZ - kWalkTieTolerance;
                    inside[0] = x >= tieZ;
                    inside[1] = z >= tieX;
                    inside[2] = -x >= tieZ;
                    inside[3] = -z >= tieX;
                }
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
                        return refuse();
                    }
                    moveClass = leaves_[index].moveClass;
                }
                lengths[moveClass] += (cuts[piece + 1] - cuts[piece]) * length;
            }

            // In a masked cell, every raster sample the piece passes through must be walkable.
            const int cell = leafZ * kCellsPerAxis + leafX;
            const double from = progress + crossingTolerance - probe;
            const double to = pieceEnd - crossingTolerance - probe;
            if (level == 0 && view->openSides[cell] >= 0 && to > from)
            {
                constexpr double kSamplesPerGridStep = kRasterPerCell / 2.0;
                constexpr double kNever = std::numeric_limits<double>::infinity();
                constexpr int kLastSample = kRasterPerCell - 1;
                const double runSlopeX = gridDeltaX * kSamplesPerGridStep;
                const double runSlopeZ = gridDeltaZ * kSamplesPerGridStep;
                const double x = (gridX - leafGridX) * kSamplesPerGridStep + from * runSlopeX;
                const double z = (gridZ - leafGridZ) * kSamplesPerGridStep + from * runSlopeZ;
                int sampleX = std::clamp(static_cast<int>(std::floor(x)), 0, kLastSample);
                int sampleZ = std::clamp(static_cast<int>(std::floor(z)), 0, kLastSample);
                if (ties != nullptr && tieTile != view->tile)
                {
                    tieTile = view->tile;
                    tie = TieLineOn(*tieTile, ties);
                }

                // A line inside the cell breaks its tie as the tie's side says; one on the cell's edge is the leaf walk's.
                const std::int64_t cellSampleX = static_cast<std::int64_t>(leafX) * kRasterPerCell;
                const std::int64_t cellSampleZ = static_cast<std::int64_t>(leafZ) * kRasterPerCell;
                bool lineX = false;
                bool lineZ = false;
                std::int64_t line = 0;
                if (tie.exact && TieLine::AlongLine(tie.x0, tie.dx, line) && line > cellSampleX && line <= cellSampleX + kLastSample)
                {
                    sampleX = static_cast<int>(line - cellSampleX) - ties->side;
                    lineX = true;
                    ties->met = true;
                }
                if (tie.exact && TieLine::AlongLine(tie.z0, tie.dz, line) && line > cellSampleZ && line <= cellSampleZ + kLastSample)
                {
                    sampleZ = static_cast<int>(line - cellSampleZ) - ties->side;
                    lineZ = true;
                    ties->met = true;
                }
                // Parameters of the next sample lines crossed, and the parameter between two lines.
                double nextX = kNever;
                double spanX = 0.0;
                int stepX = 0;
                if (runSlopeX > 0.0 && !lineX)
                {
                    nextX = from + (sampleX + 1 - x) / runSlopeX;
                    stepX = 1;
                    spanX = 1 / runSlopeX;
                }
                else if (runSlopeX < 0.0 && !lineX)
                {
                    nextX = from + (sampleX - x) / runSlopeX;
                    stepX = -1;
                    spanX = -1 / runSlopeX;
                }
                double nextZ = kNever;
                double spanZ = 0.0;
                int stepZ = 0;
                if (runSlopeZ > 0.0 && !lineZ)
                {
                    nextZ = from + (sampleZ + 1 - z) / runSlopeZ;
                    stepZ = 1;
                    spanZ = 1 / runSlopeZ;
                }
                else if (runSlopeZ < 0.0 && !lineZ)
                {
                    nextZ = from + (sampleZ - z) / runSlopeZ;
                    stepZ = -1;
                    spanZ = -1 / runSlopeZ;
                }
                while (true)
                {
                    if (!GroundHolds(*view, cell, sampleZ * kRasterPerCell + sampleX))
                    {
                        return refuse();
                    }
                    if (nextX >= to && nextZ >= to)
                    {
                        break;
                    }
                    bool alongX = nextX <= nextZ;
                    const int cornerX = sampleX + (stepX > 0 ? 1 : 0);
                    const int cornerZ = sampleZ + (stepZ > 0 ? 1 : 0);
                    if (tie.exact && stepX != 0 && stepZ != 0 && cornerX > 0 && cornerX <= kLastSample && cornerZ > 0 && cornerZ <= kLastSample
                        && tie.AtCorner(cellSampleX + cornerX, cellSampleZ + cornerZ))
                    {
                        alongX = ties->side == 0;
                        ties->met = true;
                    }
                    if (alongX)
                    {
                        sampleX += stepX;
                        nextX += spanX;
                    }
                    else
                    {
                        sampleZ += stepZ;
                        nextZ += spanZ;
                    }
                    if (sampleX < 0 || sampleX > kLastSample || sampleZ < 0 || sampleZ > kLastSample)
                    {
                        break;
                    }
                }
            }
            progress = pieceEnd;
        }
        return true;
    }

    // Whether a straight segment on the ground is walkable, as the runtime's IsSegmentWalkable tests it: a segment along a cell
    // line borders the leaves on both sides of it, so it is also checked slightly to each side. An edge priced by a line the
    // runtime refuses sends routes on whatever detour the runtime then finds.
    bool IsGroundSegmentWalkable(double startX, double startY, double endX, double endY, MoveLengths& lengths, SampleTies* ties = nullptr) const
    {
        if (!IsGroundLineWalkable(startX, startY, endX, endY, lengths, nullptr, ties))
        {
            return false;
        }
        const GraphTileView* view = RuntimeViewAt(startX, startY);
        if (view == nullptr)
        {
            return true;
        }
        const auto onCellLine = [](double fromOrigin)
        {
            const double half = fromOrigin / kRuntimeGridStep / 2;
            return std::abs(half - std::floor(half + 0.5)) * 2 * kRuntimeGridStep <= kBoundaryTolerance;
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

    /// Where a segment is in the raster: a sample of a cell.
    struct SampleSpot
    {
        const GraphTileView* view = nullptr;
        int cell = 0;
        int sample = 0;
    };

    // The spot of a sample counted from a tile's corner, continued across its edges; its view is null off the compiled map.
    SampleSpot SpotOf(const CompiledTile& base, int sampleX, int sampleZ) const
    {
        const int wrappedX = (sampleX % kRasterSide + kRasterSide) % kRasterSide;
        const int wrappedZ = (sampleZ % kRasterSide + kRasterSide) % kRasterSide;
        return {View(base.tileY - (sampleX - wrappedX) / kRasterSide, base.tileX - (sampleZ - wrappedZ) / kRasterSide),
            wrappedZ / kRasterPerCell * kCellsPerAxis + wrappedX / kRasterPerCell,
            wrappedZ % kRasterPerCell * kRasterPerCell + wrappedX % kRasterPerCell};
    }

    // Whether a player can stand on the ground at a spot, as the runtime's GroundHas tests it.
    static bool IsGroundAt(const SampleSpot& spot)
    {
        return (spot.view->levels[spot.cell] > 0 || spot.view->leafIndex[SampleTriangles()[spot.sample] * kTrianglesPerType + spot.cell] >= 0)
            && GroundHolds(*spot.view, spot.cell, spot.sample);
    }

    // Whether two linked nodes do not touch at a sample, as the runtime's IsLinkGap tests it.
    static bool IsLinkGap(const CompiledTile& tile, int cell, int sample, int side, int source, int target)
    {
        std::size_t low = 0;
        std::size_t high = tile.linkGaps.size() / kLinkGapBytes;
        while (low < high)
        {
            const std::size_t middle = (low + high) / 2;
            (ReadU16(tile.linkGaps, middle * kLinkGapBytes) < cell ? low : high) = ReadU16(tile.linkGaps, middle * kLinkGapBytes) < cell ? middle + 1 : middle;
        }
        for (std::size_t offset = low * kLinkGapBytes; offset < tile.linkGaps.size() && ReadU16(tile.linkGaps, offset) == cell; offset += kLinkGapBytes)
        {
            if (tile.linkGaps[offset + 2] == sample && tile.linkGaps[offset + 3] == source
                && ReadU16(tile.linkGaps, offset + 4) == (side + 1 | target << 3))
            {
                return true;
            }
        }
        return false;
    }

    // The node a player steps onto from one spot to the next where that is another one than the node left, or -1 when the two do
    // not touch there, as the runtime's FindContact finds it. A layer piece is returned as its leaf in pieceLeaf.
    static int FindContact(const SampleSpot& from, int node, int side, bool leavesCell, const SampleSpot& to, int& pieceLeaf)
    {
        const std::int32_t record = from.view->layerCell[from.cell];
        if (record < 0)
        {
            return -1;
        }
        const CompiledTile& tile = *from.view->tile;
        const std::size_t at = static_cast<std::size_t>(record);
        const std::uint32_t firstLink = tile.layerCells[at + 5] | tile.layerCells[at + 6] << 8 | tile.layerCells[at + 7] << 16;
        const int linkCount = ReadU16(tile.layerCells, at + 8);
        const int direction = leavesCell ? side + 1 : 0;
        for (int index = 0; index < linkCount; ++index)
        {
            const std::size_t offset = static_cast<std::size_t>(firstLink + static_cast<std::uint32_t>(index)) * kLayerLinkBytes;
            const int packed = ReadU16(tile.layerLinks, offset + 1);
            if (tile.layerLinks[offset] != node || (packed & 7) != direction)
            {
                continue;
            }
            const int target = packed >> 3;
            bool held = false;
            if (target < kLayerNodeBase)
            {
                held = SampleTriangles()[to.sample] == target && IsGroundAt(to);
            }
            else if (pieceLeaf = LeafOfNode(*to.view, to.cell, target); pieceLeaf >= 0)
            {
                held = PieceHoldsAt(to, target);
            }
            if (held && !IsLinkGap(tile, from.cell, from.sample, side, node, target))
            {
                return target;
            }
        }
        return -1;
    }

    static bool PieceHoldsAt(const SampleSpot& spot, int node)
    {
        GraphLeaf piece{};
        piece.cell = spot.cell;
        piece.node = node;
        return PieceHolds(*spot.view, piece, spot.sample);
    }

    // Whether a straight segment can be walked over the ground and layer pieces, as the runtime's IsMixedSegmentWalkable tests it,
    // adding its length in each movement class to lengths. Surfaces are a layer piece's leaf, or kGroundSurface.
    bool IsMixedSegmentWalkable(double startX, double startY, double endX, double endY, int startSurface, int endSurface, int otherEndSurface,
        MoveLengths& lengths, SampleTies* ties = nullptr) const
    {
        const double deltaX = endX - startX;
        const double deltaY = endY - startY;
        const double length = std::sqrt(deltaX * deltaX + deltaY * deltaY);
        if (length < kWalkProbe)
        {
            return startSurface == endSurface || startSurface == otherEndSurface;
        }
        const GraphTileView* startView = startSurface == kGroundSurface ? ViewAt(startX, startY) : &views_[leaves_[startSurface].tile];
        if (startView == nullptr)
        {
            return false;
        }
        const CompiledTile& base = *startView->tile;
        const TieLine tie = TieLineOn(base, ties);
        const double skip = std::min(0.5, kBoundaryTolerance / length); // Rounding can put a link crossing on a seam inside the neighboring raster.
        int surface = startSurface;
        int node = surface == kGroundSurface ? -1 : leaves_[surface].node;
        double groundStart = 0.0;
        double layerShare = 1.0; // Fraction of the segment off those runs, and not in water.
        double pieceStart = 0.0; // Where the layer piece walked on starts, as a fraction of the segment.
        MoveLengths total{};
        // Count the piece walked on under its movement class where it is left; what no swum piece takes is walked.
        const auto leavePiece = [&](double progress)
        {
            const int moveClass = leaves_[surface].moveClass;
            if (moveClass > 0)
            {
                total[moveClass] += (progress - pieceStart) * length;
                layerShare -= progress - pieceStart;
            }
        };
        // Start and end of each run on the ground, as fractions of the segment. Reused by each thread: every path check runs this
        // many times, and the function never calls itself.
        thread_local std::vector<std::pair<double, double>> runs;
        runs.clear();
        while (true)
        {
            double from = skip;
            if (node < 0)
            {
                // Follow the ground to where it ends, then sample by sample from a little before, to see whether a piece goes on there.
                MoveLengths unused{};
                double blockedAt = 0.0;
                if (IsGroundLineWalkable(startX + groundStart * deltaX, startY + groundStart * deltaY, endX, endY, unused, &blockedAt, ties))
                {
                    runs.push_back({groundStart, 1.0});
                    break;
                }
                from = std::max(groundStart > skip ? groundStart + kWalkProbe / length : skip,
                    groundStart + blockedAt * (1.0 - groundStart) - kGroundLookBack * kRasterStep / length);
            }
            SampleSpot last;
            int steps = 0;
            bool switched = false;
            const bool walked = WalkSamples((startY - base.originX) / kRasterStep, (startX - base.originZ) / kRasterStep, deltaY / kRasterStep,
                deltaX / kRasterStep, from, 1.0 - skip, tie, [&](int sampleX, int sampleZ, int side, double progress)
            {
                const SampleSpot spot = SpotOf(base, sampleX, sampleZ);
                if (spot.view == nullptr)
                {
                    return false;
                }
                const SampleSpot before = last;
                last = spot;
                if (side < 0)
                {
                    return node < 0 ? IsGroundAt(spot) : spot.view == startView && spot.cell == leaves_[surface].cell && PieceHoldsAt(spot, node);
                }
                const bool leavesCell = spot.cell != before.cell || spot.view != before.view;
                if (node < 0 ? IsGroundAt(spot) : !leavesCell && PieceHoldsAt(spot, node))
                {
                    return node >= 0 || ++steps <= kGroundLookAhead;
                }
                int pieceLeaf = -1;
                const int target = FindContact(before, node < 0 ? SampleTriangles()[before.sample] : node, side, leavesCell, spot, pieceLeaf);
                if (target < 0)
                {
                    return false;
                }
                if (node < 0)
                {
                    if (target < kLayerNodeBase)
                    {
                        return false;
                    }
                    runs.push_back({groundStart, progress});
                }
                else
                {
                    leavePiece(progress);
                    if (target < kLayerNodeBase)
                    {
                        groundStart = progress;
                        node = -1;
                        surface = kGroundSurface;
                        switched = true;
                        return false;
                    }
                }
                node = target;
                surface = pieceLeaf;
                pieceStart = progress;
                return true;
            });
            if (switched)
            {
                continue;
            }
            if (!walked || node < 0)
            {
                return false;
            }
            leavePiece(1.0);
            break;
        }
        if (surface != endSurface && surface != otherEndSurface)
        {
            return false;
        }
        // Each run on the ground is checked as any segment on it.
        for (const auto& [from, to] : runs)
        {
            layerShare -= to - from;
            if (!IsGroundSegmentWalkable(startX + from * deltaX, startY + from * deltaY, startX + to * deltaX, startY + to * deltaY, total, ties))
            {
                return false;
            }
        }
        total[0] += std::max(0.0, layerShare) * length;
        for (int kind = 0; kind < kMoveClassCount; ++kind)
        {
            lengths[kind] += total[kind];
        }
        return true;
    }

    // Whether a path can go straight between two of its points, as the runtime's IsRouteSegmentWalkable tests it, adding its length in
    // each movement class to lengths. A link crossing lies on both its surfaces, so the path may pass it on either. A segment that
    // meets an exact tie in a sample walk must pass whichever way the tie breaks, since the runtime's rounding may break it either way.
    bool IsPathSegmentWalkable(const PathPoint& from, const PathPoint& to, MoveLengths& lengths) const
    {
        SampleTies ties{from.worldX, from.worldY, to.worldX, to.worldY};
        MoveLengths walked{};
        if (!IsPathSegmentWalkableAt(from, to, walked, ties))
        {
            return false;
        }
        if (ties.met)
        {
            MoveLengths unused{};
            ties.side = 1;
            if (!IsPathSegmentWalkableAt(from, to, unused, ties))
            {
                return false;
            }
        }
        for (int kind = 0; kind < kMoveClassCount; ++kind)
        {
            lengths[kind] += walked[kind];
        }
        return true;
    }

    // IsPathSegmentWalkable with exact ties broken as ties says.
    bool IsPathSegmentWalkableAt(const PathPoint& from, const PathPoint& to, MoveLengths& lengths, SampleTies& ties) const
    {
        const int otherStart = from.joins ? from.inPiece : kNoSurface;
        const int otherEnd = to.joins ? to.outPiece : kNoSurface;
        if ((from.outPiece == kGroundSurface || otherStart == kGroundSurface) && (to.inPiece == kGroundSurface || otherEnd == kGroundSurface))
        {
            MoveLengths ground{};
            if (IsGroundSegmentWalkable(from.worldX, from.worldY, to.worldX, to.worldY, ground, &ties))
            {
                for (int kind = 0; kind < kMoveClassCount; ++kind)
                {
                    lengths[kind] += ground[kind];
                }
                return true;
            }
        }
        return IsMixedSegmentWalkable(from.worldX, from.worldY, to.worldX, to.worldY, from.outPiece, to.inPiece, otherEnd, lengths, &ties)
            || (otherStart != kNoSurface
                && IsMixedSegmentWalkable(from.worldX, from.worldY, to.worldX, to.worldY, otherStart, to.inPiece, otherEnd, lengths, &ties));
    }

    // The samples of a masked fine triangle's largest walkable piece, as the runtime's GetMajorPiece finds it: pieces are numbered
    // from their first sample in sample order, and the first of the largest is taken. False when the cell has no ground mask.
    bool MajorPiece(const GraphLeaf& leaf, std::array<bool, kCellSamples>& piece) const
    {
        piece.fill(false);
        const GraphTileView& view = views_[leaf.tile];
        const int cell = leaf.leafZ * kCellsPerAxis + leaf.leafX;
        if (leaf.piece || leaf.size != 1 || view.openSides[cell] < 0)
        {
            return false;
        }
        const auto holds = [&](int sample)
        {
            return SampleTriangles()[sample] == leaf.type && GroundHolds(view, cell, sample);
        };
        std::array<int, kCellSamples> pieceOf;
        pieceOf.fill(-1);
        std::array<int, kCellSamples> stack; // On the stack: each sample is pushed once, so the flood never allocates.
        int best = -1;
        int bestSize = 0;
        for (int start = 0; start < kCellSamples; ++start)
        {
            if (pieceOf[start] >= 0 || !holds(start))
            {
                continue;
            }
            pieceOf[start] = start;
            int stackSize = 0;
            stack[stackSize++] = start;
            int size = 0;
            while (stackSize > 0)
            {
                const int sample = stack[--stackSize];
                ++size;
                for (int direction = 0; direction < 4; ++direction)
                {
                    const int x = sample % kRasterPerCell + kSideX[direction];
                    const int z = sample / kRasterPerCell + kSideZ[direction];
                    const int next = z * kRasterPerCell + x;
                    if (x >= 0 && x < kRasterPerCell && z >= 0 && z < kRasterPerCell && pieceOf[next] < 0 && holds(next))
                    {
                        pieceOf[next] = start;
                        stack[stackSize++] = next;
                    }
                }
            }
            if (size > bestSize)
            {
                best = start;
                bestSize = size;
            }
        }
        for (int sample = 0; sample < kCellSamples; ++sample)
        {
            piece[sample] = best >= 0 && pieceOf[sample] == best;
        }
        return true;
    }

    // Where a route crosses a portal, as the runtime's GetPortalCrossing places it: a triangle side's midpoint, or on a side of a
    // masked cell, the boundary between the two facing samples nearest the midpoint that lie in both triangles' largest pieces; a
    // link's crossing between its two samples, and a slide's landing.
    PortalPlace PortalCrossing(const GraphPortal& portal) const
    {
        PortalPlace place{portal.worldX, portal.worldY, portal.sampleA, portal.sampleB};
        if (portal.direction >= 0 || portal.slide >= 0)
        {
            return place;
        }
        const GraphLeaf& owner = leaves_[portal.leafA];
        std::array<bool, kCellSamples> ownerPiece;
        std::array<bool, kCellSamples> otherPiece;
        const bool hasOwner = MajorPiece(owner, ownerPiece);
        const bool hasOther = MajorPiece(leaves_[portal.leafB], otherPiece);
        if (!hasOwner && !hasOther)
        {
            return place;
        }
        const CompiledTile& tile = *views_[owner.tile].tile;
        const int* entry = kNeighbors[owner.type][portal.sideA];
        if (entry[1] != 0 || entry[2] != 0)
        {
            // The owner is the smaller leaf, so a masked side is a fine cell's: cross at the first open position from its middle.
            for (const int k : kCrossingOrder)
            {
                const int sample = EdgeSample(owner.type, k);
                const int facing = EdgeSample((owner.type + 2) % 4, k);
                if ((!hasOwner || ownerPiece[sample]) && (!hasOther || otherPiece[facing]))
                {
                    const double sampleX = owner.leafX * kRasterPerCell + sample % kRasterPerCell + 0.5 + entry[1] * 0.5;
                    const double sampleZ = owner.leafZ * kRasterPerCell + sample / kRasterPerCell + 0.5 + entry[2] * 0.5;
                    return {tile.originZ + sampleZ * kRuntimeRasterStep, tile.originX + sampleX * kRuntimeRasterStep, sample, facing};
                }
            }
        }
        else if (hasOwner && hasOther)
        {
            // Within a cell, take the neighboring samples of the two triangles nearest the midpoint of their shared half-diagonal.
            const double middleX = (portal.worldY - tile.originX) / kRuntimeRasterStep - owner.leafX * kRasterPerCell;
            const double middleZ = (portal.worldX - tile.originZ) / kRuntimeRasterStep - owner.leafZ * kRasterPerCell;
            double bestDistance = std::numeric_limits<double>::infinity();
            int ownerSample = -1;
            int otherSample = -1;
            for (int sample = 0; sample < kCellSamples; ++sample)
            {
                if (!ownerPiece[sample])
                {
                    continue;
                }
                const int sampleX = sample % kRasterPerCell;
                const int sampleZ = sample / kRasterPerCell;
                for (int direction = 0; direction < 4; ++direction)
                {
                    const int x = sampleX + kSideX[direction];
                    const int z = sampleZ + kSideZ[direction];
                    const int facing = z * kRasterPerCell + x;
                    if (x >= 0 && x < kRasterPerCell && z >= 0 && z < kRasterPerCell && otherPiece[facing])
                    {
                        const double deltaX = (sampleX + x) / 2.0 + 0.5 - middleX;
                        const double deltaZ = (sampleZ + z) / 2.0 + 0.5 - middleZ;
                        const double distance = deltaX * deltaX + deltaZ * deltaZ;
                        if (distance < bestDistance)
                        {
                            bestDistance = distance;
                            ownerSample = sample;
                            otherSample = facing;
                        }
                    }
                }
            }
            if (ownerSample >= 0)
            {
                const int ownerX = ownerSample % kRasterPerCell;
                const int otherX = otherSample % kRasterPerCell;
                const double sampleX = owner.leafX * kRasterPerCell + (ownerX + otherX) / 2.0 + 0.5;
                const double sampleZ = owner.leafZ * kRasterPerCell + ((ownerSample - ownerX) + (otherSample - otherX)) / kRasterPerCell / 2.0 + 0.5;
                return {tile.originZ + sampleZ * kRuntimeRasterStep, tile.originX + sampleX * kRuntimeRasterStep, ownerSample, otherSample};
            }
        }
        return place;
    }

    // The samples of its cell a fine leaf holds, as the runtime's GetLeafSamples tells: a layer piece's by its mask, a fine ground
    // triangle's where the sample lies in it and the cell's ground mask holds it. A coarse leaf holds none.
    std::array<bool, kCellSamples> LeafSamples(const GraphLeaf& leaf) const
    {
        std::array<bool, kCellSamples> held{};
        const GraphTileView& view = views_[leaf.tile];
        if (leaf.piece)
        {
            for (int sample = 0; sample < kCellSamples; ++sample)
            {
                held[sample] = PieceHolds(view, leaf, sample);
            }
        }
        else if (leaf.size == 1)
        {
            const int cell = leaf.leafZ * kCellsPerAxis + leaf.leafX;
            for (int sample = 0; sample < kCellSamples; ++sample)
            {
                held[sample] = SampleTriangles()[sample] == leaf.type && GroundHolds(view, cell, sample);
            }
        }
        return held;
    }

    // The center of a sample of a fine leaf's cell, as the runtime's GetSampleCenter computes it.
    std::pair<double, double> LeafSampleCenter(const GraphLeaf& leaf, int sample) const
    {
        const CompiledTile& tile = *views_[leaf.tile].tile;
        const int cellX = leaf.piece ? leaf.cell % kCellsPerAxis : leaf.leafX;
        const int cellZ = leaf.piece ? leaf.cell / kCellsPerAxis : leaf.leafZ;
        const int sampleX = sample % kRasterPerCell;
        return {tile.originZ + (cellZ * kRasterPerCell + (sample - sampleX) / kRasterPerCell + 0.5) * kRuntimeRasterStep,
            tile.originX + (cellX * kRasterPerCell + sampleX + 0.5) * kRuntimeRasterStep};
    }

    // The sample a fine leaf holds nearest to a point, as the runtime's GetNearestLeafSample finds it, or -1 when it holds none.
    int NearestLeafSample(const GraphLeaf& leaf, const std::array<bool, kCellSamples>& held, double worldX, double worldY) const
    {
        const CompiledTile& tile = *views_[leaf.tile].tile;
        const int cellX = leaf.piece ? leaf.cell % kCellsPerAxis : leaf.leafX;
        const int cellZ = leaf.piece ? leaf.cell / kCellsPerAxis : leaf.leafZ;
        const double pointX = (worldY - tile.originX) / kRuntimeRasterStep - cellX * kRasterPerCell;
        const double pointZ = (worldX - tile.originZ) / kRuntimeRasterStep - cellZ * kRasterPerCell;
        int best = -1;
        double bestDistance = std::numeric_limits<double>::infinity();
        for (int sample = 0; sample < kCellSamples; ++sample)
        {
            if (held[sample])
            {
                const int sampleX = sample % kRasterPerCell;
                const double deltaX = sampleX + 0.5 - pointX;
                const double deltaZ = (sample - sampleX) / kRasterPerCell + 0.5 - pointZ;
                const double distance = deltaX * deltaX + deltaZ * deltaZ;
                if (distance < bestDistance)
                {
                    best = sample;
                    bestDistance = distance;
                }
            }
        }
        return best;
    }

    // Walk a step across one fine leaf that a straight segment cannot, as the runtime's WalkLeaf does: from its start to a sample
    // center it reaches straight, over neighboring samples the leaf holds, diagonally only past two held ones, and straight from a
    // last sample center to its end. startSample and endSample are the leaf's samples next to its ends, or -1 for the nearest it holds.
    // Appends the points strictly between its ends to walk and the lengths of all its segments to walkHops; false, appending nothing,
    // when no walk exists.
    bool WalkLeaf(int leafIndex, const PathPoint& from, const PathPoint& to, int startSample, int endSample, std::vector<PathPoint>& walk,
        std::vector<MoveLengths>& walkHops) const
    {
        const GraphLeaf& leaf = leaves_[leafIndex];
        const std::array<bool, kCellSamples> held = LeafSamples(leaf);
        startSample = startSample >= 0 ? startSample : NearestLeafSample(leaf, held, from.worldX, from.worldY);
        endSample = endSample >= 0 ? endSample : NearestLeafSample(leaf, held, to.worldX, to.worldY);
        if (startSample < 0 || endSample < 0)
        {
            return false;
        }
        const int surface = leaf.piece ? leafIndex : kGroundSurface;
        const auto pointOf = [&](int sample)
        {
            const auto [worldX, worldY] = LeafSampleCenter(leaf, sample);
            return PathPoint{worldX, worldY, surface, surface};
        };

        // The samples near each end that it reaches in a straight, walkable segment.
        const auto collectLinked = [&](int center, bool isStart)
        {
            std::array<bool, kCellSamples> linked{};
            const int centerX = center % kRasterPerCell;
            const int centerZ = center / kRasterPerCell;
            for (int z = centerZ - kWalkLinkRadius; z <= centerZ + kWalkLinkRadius; ++z)
            {
                for (int x = centerX - kWalkLinkRadius; x <= centerX + kWalkLinkRadius; ++x)
                {
                    const int sample = z * kRasterPerCell + x;
                    if (x >= 0 && x < kRasterPerCell && z >= 0 && z < kRasterPerCell && held[sample])
                    {
                        MoveLengths unused{};
                        linked[sample] = isStart ? IsPathSegmentWalkable(from, pointOf(sample), unused) : IsPathSegmentWalkable(pointOf(sample), to, unused);
                    }
                }
            }
            return linked;
        };
        const std::array<bool, kCellSamples> starts = collectLinked(startSample, true);
        const std::array<bool, kCellSamples> ends = collectLinked(endSample, false);

        // A step between sample centers that fails the segment check is banned, and the walk sought again. Everything here is on the
        // stack: a step joins a sample to one of its 9 neighborhood places, and a walk holds each of the cell's samples at most once.
        const auto stepOf = [](int sample, int next)
        {
            return sample * 9 + (next / kRasterPerCell - sample / kRasterPerCell + 1) * 3 + next % kRasterPerCell - sample % kRasterPerCell + 1;
        };
        std::array<bool, kCellSamples * 9> banned{};
        std::array<int, kCellSamples> queue;
        std::array<int, kCellSamples> samples;
        std::array<PathPoint, kCellSamples + 2> points;
        std::array<MoveLengths, kCellSamples + 1> lengths;
        while (true)
        {
            std::array<int, kCellSamples> parent;
            parent.fill(-2); // -2 unreached, -1 a start.
            int queueSize = 0;
            for (int sample = 0; sample < kCellSamples; ++sample)
            {
                if (starts[sample] && held[sample])
                {
                    parent[sample] = -1;
                    queue[queueSize++] = sample;
                }
            }
            int reached = -1;
            for (int head = 0; head < queueSize && reached < 0; ++head)
            {
                const int sample = queue[head];
                if (ends[sample])
                {
                    reached = sample;
                    break;
                }
                const int sampleX = sample % kRasterPerCell;
                const int sampleZ = sample / kRasterPerCell;
                for (int deltaZ = -1; deltaZ <= 1; ++deltaZ)
                {
                    for (int deltaX = -1; deltaX <= 1; ++deltaX)
                    {
                        const int x = sampleX + deltaX;
                        const int z = sampleZ + deltaZ;
                        const int next = z * kRasterPerCell + x;
                        if ((deltaX != 0 || deltaZ != 0) && x >= 0 && x < kRasterPerCell && z >= 0 && z < kRasterPerCell && held[next]
                            && parent[next] == -2
                            && (deltaX == 0 || deltaZ == 0 || (held[sampleZ * kRasterPerCell + x] && held[z * kRasterPerCell + sampleX]))
                            && !banned[stepOf(sample, next)])
                        {
                            parent[next] = sample;
                            queue[queueSize++] = next;
                        }
                    }
                }
            }
            if (reached < 0)
            {
                return false;
            }
            int sampleCount = 0;
            for (int sample = reached; sample >= 0; sample = parent[sample])
            {
                samples[sampleCount++] = sample;
            }
            std::reverse(samples.begin(), samples.begin() + sampleCount);

            int pointCount = 0;
            points[pointCount++] = from;
            for (int index = 0; index < sampleCount; ++index)
            {
                points[pointCount++] = pointOf(samples[index]);
            }
            points[pointCount++] = to;
            std::fill(lengths.begin(), lengths.begin() + pointCount - 1, MoveLengths{});
            bool failed = false;
            for (int index = 1; index < pointCount && !failed; ++index)
            {
                if (!IsPathSegmentWalkable(points[index - 1], points[index], lengths[index - 1]))
                {
                    // The ends were linked straight, so only a step between sample centers can fail.
                    if (index == 1 || index + 1 == pointCount)
                    {
                        return false;
                    }
                    banned[stepOf(samples[index - 2], samples[index - 1])] = true;
                    failed = true;
                }
            }
            if (!failed)
            {
                walk.insert(walk.end(), points.begin() + 1, points.begin() + pointCount - 1);
                walkHops.insert(walkHops.end(), lengths.begin(), lengths.begin() + pointCount - 1);
                return true;
            }
        }
    }

    // The sample of a leaf's cell next to a portal's crossing, as the runtime's GetNodeLeaves gives it, or -1 where it gives none.
    int SampleNextTo(int portalIndex, const PortalPlace& place, int leaf) const
    {
        const GraphPortal& portal = portals_[portalIndex];
        return leaf == portal.leafA ? place.sampleA : leaf == portal.leafB ? place.sampleB : -1;
    }

    /// The buffers of the entrance edge searches, owned by each worker and reused from path to path and cluster to cluster: a map's
    /// searches walk and straighten millions of paths, and allocating them per path cost hundreds of millions of allocations.
    struct EdgeSearchScratch
    {
        using QueueEntry = std::pair<double, int>;
        std::vector<MoveLengths> weights; // Per cluster.
        std::vector<PortalPlace> crossings;
        std::vector<std::vector<EdgeVariant>> kept;
        std::vector<double> costs; // Per search.
        std::vector<MoveLengths> paths;
        std::vector<std::pair<std::size_t, std::size_t>> pathSpans; // Each pair's stored path, as a range of pathPool.
        std::vector<PathPoint> pathPool;
        std::vector<double> distance;
        std::vector<std::pair<int, std::size_t>> parents;
        std::vector<char> closed;
        std::vector<QueueEntry> queue; // A heap, as std::priority_queue keeps it.
        std::vector<PathPoint> points; // Per path.
        std::vector<MoveLengths> hops;
        std::vector<int> stepLeaves;
        std::vector<std::pair<int, int>> stepSamples;
        std::vector<PathPoint> walked;
        std::vector<MoveLengths> walkedHops;
        std::vector<double> before;
        std::vector<std::size_t> nextAnchor;
        std::vector<PathPoint> keptPoints;
        std::vector<MoveLengths> keptHops;
    };

    // Replace each step of a path that a straight segment cannot walk by a walk over the samples of the leaf it crosses, as the
    // runtime's BuildRoute walks such a hop, so that every step of the path is walkable as the runtime tests it. stepLeaves holds the
    // leaf of each step, or -1 for a slide, and stepSamples the samples of that leaf next to its ends. False when a step cannot be walked.
    bool WalkPathSteps(std::vector<PathPoint>& points, std::vector<MoveLengths>& hops, const std::vector<int>& stepLeaves,
        const std::vector<std::pair<int, int>>& stepSamples, EdgeSearchScratch& scratch) const
    {
        std::vector<PathPoint>& walked = scratch.walked;
        std::vector<MoveLengths>& walkedHops = scratch.walkedHops;
        walked.assign(1, points[0]);
        walkedHops.clear();
        for (std::size_t index = 0; index + 1 < points.size(); ++index)
        {
            MoveLengths unused{};
            if (stepLeaves[index] < 0 || IsPathSegmentWalkable(points[index], points[index + 1], unused))
            {
                walkedHops.push_back(hops[index]);
            }
            else if (!WalkLeaf(stepLeaves[index], points[index], points[index + 1], stepSamples[index].first, stepSamples[index].second, walked, walkedHops))
            {
                return false;
            }
            walked.push_back(points[index + 1]);
        }
        points.swap(walked);
        hops.swap(walkedHops);
        return true;
    }

    // Shorten a path between two entrances as the runtime's SmoothPath shortens a route: replace points by a straight segment
    // where one is walkable and costs no more than the path it replaces. hops holds the stored lengths between its points.
    MoveLengths StraightenPath(std::vector<PathPoint>& points, std::vector<MoveLengths>& hops, const MoveLengths& weight,
        EdgeSearchScratch& scratch) const
    {
        const auto cost = [&](const MoveLengths& lengths)
        {
            return lengths[0] * weight[0] + lengths[1] * weight[1] + lengths[2] * weight[2];
        };
        std::vector<double>& before = scratch.before;
        std::vector<std::size_t>& nextAnchor = scratch.nextAnchor; // The next mouth or landing after each point, or the last point.
        std::vector<PathPoint>& kept = scratch.keptPoints;
        std::vector<MoveLengths>& keptHops = scratch.keptHops;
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
            // A slide's mouth and landing stay, and no segment crosses them: the runtime ends a hop into a slide at its mouth.
            nextAnchor.assign(count, count - 1);
            for (std::size_t index = count - 1; index-- > 0;)
            {
                nextAnchor[index] = points[index + 1].mouth || points[index + 1].landing ? index + 1 : nextAnchor[index + 1];
            }
            kept.assign(1, points[0]);
            keptHops.clear();
            for (std::size_t index = 0; index + 1 < count;)
            {
                std::size_t reachable = index + 1;
                found = hops[index];
                const std::size_t last = points[index].mouth ? index + 1 : nextAnchor[index];
                if (exhaustive)
                {
                    for (std::size_t candidate = last; candidate > index + 1; --candidate)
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
                    while (reachable < last && blocked == 0)
                    {
                        const std::size_t candidate = std::min(last, index + jump);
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
    // through other entrances matches. Only slides up to the fall tier are taken.
    void SearchEntranceEdges(const std::vector<int>& entrances, const std::vector<int>& local, const std::vector<std::size_t>& arcStart,
        const std::vector<GraphArc>& arcs, const std::vector<PortalPlace>& crossings, const MoveLengths& weight,
        int tier, std::vector<std::vector<EdgeVariant>>& kept, EdgeSearchScratch& scratch) const
    {
        using QueueEntry = EdgeSearchScratch::QueueEntry;
        const std::size_t count = entrances.size();
        const auto toLocal = [&](int portal)
        {
            return LocalIndex(local, portal);
        };
        std::vector<double>& costs = scratch.costs;
        std::vector<MoveLengths>& paths = scratch.paths;
        std::vector<std::pair<std::size_t, std::size_t>>& pathSpans = scratch.pathSpans;
        std::vector<PathPoint>& pathPool = scratch.pathPool;
        std::vector<double>& distance = scratch.distance;
        std::vector<std::pair<int, std::size_t>>& parents = scratch.parents; // The portal and arc each portal was reached by.
        std::vector<PathPoint>& points = scratch.points;
        std::vector<MoveLengths>& hops = scratch.hops;
        std::vector<int>& stepLeaves = scratch.stepLeaves; // The leaf each step of points crosses, or -1 for a slide.
        std::vector<std::pair<int, int>>& stepSamples = scratch.stepSamples; // The samples of that leaf next to each step's start and end, or -1.
        std::vector<char>& closed = scratch.closed;
        std::vector<QueueEntry>& queue = scratch.queue;
        costs.assign(count * count, std::numeric_limits<double>::infinity());
        paths.assign(count * count, MoveLengths{});
        pathSpans.assign(count * count, {0, 0});
        pathPool.clear();
        parents.resize(local.size());
        for (std::size_t source = 0; source < count; ++source)
        {
            distance.assign(local.size(), std::numeric_limits<double>::infinity());
            closed.assign(local.size(), 0);
            queue.clear();
            const int start = toLocal(entrances[source]);
            distance[start] = 0.0;
            queue.push_back({0.0, start});
            while (!queue.empty())
            {
                std::pop_heap(queue.begin(), queue.end(), std::greater<QueueEntry>());
                const auto [cost, current] = queue.back();
                queue.pop_back();
                if (closed[current])
                {
                    continue;
                }
                closed[current] = 1;
                for (std::size_t index = arcStart[current]; index < arcStart[current + 1]; ++index)
                {
                    const GraphArc& arc = arcs[index];
                    if (arc.slide >= 0 && slides_[arc.slide].tier > tier)
                    {
                        continue;
                    }
                    const double candidate = cost + arc.length * weight[arc.moveClass] + (arc.slide >= 0 ? slides_[arc.slide].length * weight[0] : 0.0);
                    if (!closed[arc.target] && candidate < distance[arc.target])
                    {
                        distance[arc.target] = candidate;
                        parents[arc.target] = {current, index};
                        queue.push_back({candidate, arc.target});
                        std::push_heap(queue.begin(), queue.end(), std::greater<QueueEntry>());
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
                stepLeaves.clear();
                stepSamples.clear();
                int leavingPiece = -1;
                for (int node = reached; node != start; node = parents[node].first)
                {
                    const GraphArc& arc = arcs[parents[node].second];
                    const int piece = leaves_[arc.leaf].piece ? arc.leaf : -1;
                    if (arc.slide >= 0)
                    {
                        const GraphSlide& slide = slides_[arc.slide];
                        points.push_back({slide.landingX, slide.landingY, -1, leavingPiece, false, false, true});
                        hops.push_back({slide.length, 0.0, 0.0});
                        stepLeaves.push_back(-1);
                        stepSamples.push_back({-1, -1});
                        points.push_back({slide.mouthX, slide.mouthY, piece, -1, false, true, false});
                    }
                    else
                    {
                        points.push_back({crossings[node].worldX, crossings[node].worldY, piece, leavingPiece, node != reached && piece != leavingPiece});
                    }
                    leavingPiece = piece;
                    MoveLengths hop{};
                    hop[arc.moveClass] = arc.length;
                    hops.push_back(hop);
                    stepLeaves.push_back(arc.leaf);
                    stepSamples.push_back({SampleNextTo(local[parents[node].first], crossings[parents[node].first], arc.leaf),
                        SampleNextTo(local[node], crossings[node], arc.leaf)});
                }
                points.push_back({crossings[start].worldX, crossings[start].worldY, -1, leavingPiece});
                std::reverse(points.begin(), points.end());
                std::reverse(hops.begin(), hops.end());
                std::reverse(stepLeaves.begin(), stepLeaves.end());
                std::reverse(stepSamples.begin(), stepSamples.end());
                // A path with a step that no walk crosses is priced as searched but not stored; the runtime searches that hop.
                const bool walked = WalkPathSteps(points, hops, stepLeaves, stepSamples, scratch);
                const MoveLengths straight = StraightenPath(points, hops, weight, scratch);
                costs[source * count + target] = straight[0] * weight[0] + straight[1] * weight[1] + straight[2] * weight[2];
                paths[source * count + target] = straight;
                if (walked)
                {
                    // Pooled: an edge gets its own copy only if it is kept, and most are not.
                    pathSpans[source * count + target] = {pathPool.size(), points.size()};
                    pathPool.insert(pathPool.end(), points.begin(), points.end());
                }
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
                std::vector<EdgeVariant>& variants = kept[source * count + target];
                const double limit = direct + kEdgePruneAllowance + kEdgePruneFactor * direct;
                if (std::any_of(variants.begin(), variants.end(), [&](const EdgeVariant& variant)
                {
                    const MoveLengths& lengths = variant.lengths;
                    return lengths[0] * weight[0] + lengths[1] * weight[1] + lengths[2] * weight[2] <= limit;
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
                    const auto [first, size] = pathSpans[source * count + target];
                    variants.push_back({paths[source * count + target], tier,
                        std::vector<PathPoint>(pathPool.begin() + static_cast<std::ptrdiff_t>(first), pathPool.begin() + static_cast<std::ptrdiff_t>(first + size))});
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
        // Search the clusters with the most entrances first, so that no large cluster is left running alone at the end.
        std::stable_sort(clusters.begin(), clusters.end(),
            [&](int a, int b) { return clusterEntrances_.at(a).size() > clusterEntrances_.at(b).size(); });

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
            EdgeSearchScratch scratch;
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
                    std::array<bool, kFallTierCount> tiers{true};
                    for (std::size_t from = 0; from < local.size(); ++from)
                    {
                        const GraphPortal& portal = portals_[local[from]];
                        for (int which = 0; which < 2; ++which)
                        {
                            const int leafIndex = which == 0 ? portal.leafA : portal.leafB;
                            const int enteredSide = which == 0 ? portal.sideA : portal.sideB;
                            const GraphLeaf& leaf = leaves_[leafIndex];
                            if (leaf.cluster != cluster || (portal.slide >= 0 && which == 0))
                            {
                                continue;
                            }
                            for (std::size_t link = leafPortalStart_[leafIndex]; link < leafPortalStart_[leafIndex + 1]; ++link)
                            {
                                const LeafPortal& next = leafPortals_[link];
                                // Moving between two portals on one side would run along the leaf boundary.
                                if (next.side == enteredSide || next.side == kSlideInSide)
                                {
                                    continue;
                                }
                                const GraphPortal& target = portals_[next.portal];
                                arcs.push_back({toLocal(next.portal), leaf.moveClass, WalkLength(portal, target), leafIndex, target.slide});
                                if (target.slide >= 0)
                                {
                                    present[0] = true;
                                    tiers[slides_[target.slide].tier] = true;
                                }
                                present[leaf.moveClass] = true;
                            }
                        }
                        arcStart[from + 1] = arcs.size();
                    }

                    // The weights of each class to search with: one set where a single class makes the weight irrelevant.
                    std::vector<MoveLengths>& weights = scratch.weights;
                    weights.clear();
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

                    std::vector<PortalPlace>& crossings = scratch.crossings;
                    crossings.clear();
                    for (const int portal : local)
                    {
                        crossings.push_back(PortalCrossing(portals_[portal]));
                    }
                    std::vector<std::vector<EdgeVariant>>& kept = scratch.kept;
                    if (kept.size() < count * count)
                    {
                        kept.resize(count * count);
                    }
                    for (std::size_t pair = 0; pair < count * count; ++pair)
                    {
                        kept[pair].clear();
                    }
                    for (int tier = 0; tier < kFallTierCount; ++tier)
                    {
                        for (const MoveLengths& weight : weights)
                        {
                            if (tiers[tier])
                            {
                                SearchEntranceEdges(entrances, local, arcStart, arcs, crossings, weight, tier, kept, scratch);
                            }
                        }
                    }
                    for (std::size_t source = 0; source < count; ++source)
                    {
                        for (std::size_t target = 0; target < count; ++target)
                        {
                            for (EdgeVariant& variant : kept[source * count + target])
                            {
                                edges[source].push_back(EncodeEdge(cluster, static_cast<int>(target), variant.lengths, variant.tier, std::move(variant.points)));
                            }
                        }
                        std::stable_sort(edges[source].begin(), edges[source].end(),
                            [](const GraphEdge& left, const GraphEdge& right) { return left.tier < right.tier; });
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

    // Slides are one-way, so reachability is directed, and it depends on the falls allowed. The largest strongly connected groups of
    // entrances become hubs, and each entrance records which hubs it can reach and which hubs can reach it. A query whose
    // origin reaches a hub that reaches its destination is certain to have a route; otherwise every route avoids all hubs.
    void ComputeHubReachability()
    {
        for (int tier = 0; tier < kFallTierCount; ++tier)
        {
            ComputeTierReachability(tier);
        }
    }

    void ComputeTierReachability(int tier)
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
                    if (edge.tier > tier)
                    {
                        continue;
                    }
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
            hubMasks_[portalOf[index]][tier] = {reaches[index], reachedBy[index]};
        }
        std::cout << "Reachability for falls under " << kFallTiers[tier] << " yd: " << count << " entrances in " << componentCount << " strongly connected groups; "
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

    // Find the travel time from an entrance to every other along a graph's arcs, infinite where there is no way.
    static void FindLandmarkTimes(const LandmarkGraph& graph, int source, std::vector<double>& times)
    {
        FindLandmarkTimes(graph, std::vector<std::pair<double, int>>{{0.0, source}}, times);
    }

    // Find the least travel time to every entrance from any of several, each after the seconds it is given with.
    static void FindLandmarkTimes(const LandmarkGraph& graph, const std::vector<std::pair<double, int>>& sources, std::vector<double>& times)
    {
        thread_local std::vector<std::pair<double, int>> queue; // Kept between searches, so that it grows once per thread.
        const std::greater<> later;
        times.assign(graph.start.size() - 1, std::numeric_limits<double>::infinity());
        queue = sources;
        for (const auto& [seconds, source] : sources)
        {
            times[source] = std::min(times[source], seconds);
        }
        std::make_heap(queue.begin(), queue.end(), later);
        while (!queue.empty())
        {
            const auto [seconds, node] = queue.front();
            std::pop_heap(queue.begin(), queue.end(), later);
            queue.pop_back();
            if (seconds > times[node])
            {
                continue;
            }
            for (std::size_t index = graph.start[node]; index < graph.start[node + 1]; ++index)
            {
                const LandmarkGraph::Arc& arc = graph.arcs[index];
                const double reached = seconds + arc.seconds;
                if (reached < times[arc.node])
                {
                    times[arc.node] = reached;
                    queue.emplace_back(reached, arc.node);
                    std::push_heap(queue.begin(), queue.end(), later);
                }
            }
        }
    }

    // Choose the map's landmarks and store every entrance's travel times from and to them. Candidates are spread over the largest
    // hub, and those are kept that save the most expansions on random training routes, every route counting the same.
    void ChooseLandmarks(const std::vector<FlightSeed>& seeds, const std::vector<Flight>& flights, TravelLinkData& travelLinkData)
    {
        std::vector<int> nodeOf(portals_.size(), -1);
        std::vector<int> entrances; // Portal of each numbered entrance.
        std::vector<int> pool; // Entrances a landmark may be: any but links and slides in the largest hub at the highest fall tier.
        for (const auto& [cluster, portals] : clusterEntrances_)
        {
            for (const int portal : portals)
            {
                if (nodeOf[portal] >= 0)
                {
                    continue;
                }
                nodeOf[portal] = static_cast<int>(entrances.size());
                const auto& [reaches, reachedBy] = hubMasks_.at(portal)[kFallTierCount - 1];
                if (portals_[portal].direction < 0 && portals_[portal].slide < 0 && (reaches & reachedBy & 1) != 0)
                {
                    pool.push_back(nodeOf[portal]);
                }
                entrances.push_back(portal);
            }
        }
        if (pool.empty())
        {
            std::cout << "Landmarks: none, as no entrance can be one\n";
            return;
        }

        // Every fall tier's edges, so that the times bound a query of any fall limit.
        std::array<LandmarkGraph, 2> graphs; // Along the edges, then against them.
        const auto forEachEdge = [&](const auto& visit)
        {
            for (const auto& [cluster, portals] : clusterEntrances_)
            {
                const std::vector<std::vector<GraphEdge>>& edges = clusterEdges_.at(cluster);
                for (std::size_t source = 0; source < portals.size(); ++source)
                {
                    for (const GraphEdge& edge : edges[source])
                    {
                        visit(nodeOf[portals[source]], nodeOf[portals[edge.target]], edge);
                    }
                }
            }
        };
        for (LandmarkGraph& graph : graphs)
        {
            graph.start.assign(entrances.size() + 2, 0);
        }
        // Counted two places up, so that filling the arcs leaves each start in its place.
        forEachEdge([&](int from, int to, const GraphEdge&)
        {
            ++graphs[0].start[from + 2];
            ++graphs[1].start[to + 2];
        });
        for (LandmarkGraph& graph : graphs)
        {
            std::partial_sum(graph.start.begin(), graph.start.end(), graph.start.begin());
            graph.arcs.resize(graph.start.back());
        }
        forEachEdge([&](int from, int to, const GraphEdge& edge)
        {
            double seconds = 0.0;
            for (int kind = 0; kind < kMoveClassCount; ++kind)
            {
                seconds += edge.lengths[kind] / kGraphCostScale * kLandmarkPaces[kind];
            }
            graphs[0].arcs[graphs[0].start[from + 1]++] = {to, static_cast<float>(seconds)};
            graphs[1].arcs[graphs[1].start[to + 1]++] = {from, static_cast<float>(seconds)};
        });
        for (LandmarkGraph& graph : graphs)
        {
            graph.start.pop_back();
        }

        // Each candidate is the entrance farthest from those before it, so the times from them are found one after another.
        std::vector<int> candidates;
        std::array<std::vector<std::vector<double>>, 2> times; // From each candidate, then to it.
        std::vector<double> nearest;
        FindLandmarkTimes(graphs[0], pool[0], nearest);
        while (candidates.size() < std::min(kLandmarkCandidates, pool.size()))
        {
            candidates.push_back(*std::max_element(pool.begin(), pool.end(), [&](int left, int right) { return nearest[left] < nearest[right]; }));
            std::vector<double>& from = times[0].emplace_back();
            FindLandmarkTimes(graphs[0], candidates.back(), from);
            for (const int node : pool)
            {
                nearest[node] = candidates.size() == 1 ? from[node] : std::min(nearest[node], from[node]);
            }
        }
        times[1].resize(candidates.size());
        ParallelFor(candidates.size(), [&](std::size_t index) { FindLandmarkTimes(graphs[1], candidates[index], times[1][index]); });

        std::vector<TrainingRoute> routes(kLandmarkSources * kLandmarkRoutesPerSource);
        ParallelFor(kLandmarkSources, [&](std::size_t source)
        {
            // Seeded per source, so that the routes do not depend on which thread takes it. The distributions of <random> may differ by library.
            std::mt19937 random(kLandmarkSeed + static_cast<unsigned int>(source));
            const auto pick = [&]() { return pool[random() % pool.size()]; };
            thread_local std::vector<double> reached;
            FindLandmarkTimes(graphs[0], pick(), reached);
            std::array<int, kLandmarkRoutesPerSource> targets = {pick(), pick(), -1};
            for (int attempt = 0; attempt < kLandmarkShortTries && targets[2] < 0; ++attempt)
            {
                const int target = pick();
                targets[2] = reached[target] >= kLandmarkShortRoute[0] && reached[target] <= kLandmarkShortRoute[1] ? target : -1;
            }
            for (std::size_t index = 0; index < targets.size(); ++index)
            {
                if (targets[index] >= 0)
                {
                    TraceTrainingRoute(entrances, reached, targets[index], times, routes[source * kLandmarkRoutesPerSource + index]);
                }
            }
        });

        double unsaved = 1.0;
        const std::vector<std::size_t> chosen = PickLandmarks(routes, candidates.size(), unsaved);
        std::cout << "Landmarks: " << chosen.size() << " of " << candidates.size() << " candidates, which leave " << std::round(unsaved * 1000.0) / 10.0
            << "% of the training routes' expansions, at world";
        for (const std::size_t landmark : chosen)
        {
            const GraphPortal& portal = portals_[entrances[candidates[landmark]]];
            std::cout << " (" << std::lround(portal.worldX) << ", " << std::lround(portal.worldY) << ')';
        }
        std::cout << '\n';
        EncodeLandmarkTimes(nodeOf, chosen, times);
        EncodeTravelLinks(seeds, flights, nodeOf, chosen, times, graphs[0], travelLinkData);
    }

    /// A flight point on the graph, with its travel times to and from the entrances of its cluster.
    struct FlightStop
    {
        int cluster = 0;
        std::vector<std::pair<double, int>> leave; // Seconds to an entrance, and its number.
        std::vector<std::pair<double, int>> arrive; // Seconds from an entrance, and its number.
    };

    // Find the travel times between a point on a leaf and the entrances of its cluster, as the runtime's flood of an endpoint's cluster
    // does, over the slides of every fall tier: from the point, or to it in reverse. Entrances without a way are left out.
    std::vector<std::pair<double, int>> FloodFlightStop(int leafIndex, double worldX, double worldY, bool reverse, const std::vector<int>& nodeOf) const
    {
        using QueueEntry = std::pair<double, int>;
        const int cluster = leaves_[leafIndex].cluster;
        std::vector<int> local;
        CollectClusterPortals(cluster, local);
        std::vector<double> times(local.size(), std::numeric_limits<double>::infinity());
        std::priority_queue<QueueEntry, std::vector<QueueEntry>, std::greater<QueueEntry>> queue;
        GraphPortal stop{};
        stop.worldX = worldX;
        stop.worldY = worldY;
        // Step from a portal, or the flight point, over one leaf to its portals.
        const auto cross = [&](const GraphPortal& portal, int leaf, int enteredSide, double seconds)
        {
            const double pace = kLandmarkPaces[leaves_[leaf].moveClass];
            for (std::size_t link = leafPortalStart_[leaf]; link < leafPortalStart_[leaf + 1]; ++link)
            {
                const LeafPortal& next = leafPortals_[link];
                if (next.side == enteredSide || next.side == (reverse ? kSlideOutSide : kSlideInSide))
                {
                    continue;
                }
                const GraphPortal& target = portals_[next.portal];
                const GraphPortal& start = reverse ? target : portal;
                const GraphPortal& end = reverse ? portal : target;
                const double reached = seconds + WalkLength(start, end) * pace + SlideLength(end) * kLandmarkPaces[0];
                const int index = LocalIndex(local, next.portal);
                if (reached < times[index])
                {
                    times[index] = reached;
                    queue.push({reached, index});
                }
            }
        };
        cross(stop, leafIndex, kNoSurface, 0.0);
        while (!queue.empty())
        {
            const auto [seconds, current] = queue.top();
            queue.pop();
            if (seconds > times[current])
            {
                continue;
            }
            const GraphPortal& portal = portals_[local[current]];
            for (int which = 0; which < 2; ++which)
            {
                const int leaf = which == 0 ? portal.leafA : portal.leafB;
                if (leaves_[leaf].cluster == cluster && (portal.slide < 0 || which == (reverse ? 0 : 1)))
                {
                    cross(portal, leaf, which == 0 ? portal.sideA : portal.sideB, seconds);
                }
            }
        }
        std::vector<std::pair<double, int>> entrances;
        const auto found = clusterEntrances_.find(cluster);
        if (found != clusterEntrances_.end())
        {
            for (const int portal : found->second)
            {
                const double seconds = times[LocalIndex(local, portal)];
                if (seconds < std::numeric_limits<double>::infinity())
                {
                    entrances.emplace_back(seconds, nodeOf[portal]);
                }
            }
        }
        return entrances;
    }

    // Place the flight points that have flights on the graph, and store what bounds a walk to or from each: its times from and to the
    // landmarks, and the walking times between every two (see docs/NAVMESH_COMPILER.md#travel-links). graph holds the edges along the way.
    void EncodeTravelLinks(const std::vector<FlightSeed>& seeds, const std::vector<Flight>& flights, const std::vector<int>& nodeOf,
        const std::vector<std::size_t>& chosen, const std::array<std::vector<std::vector<double>>, 2>& times, const LandmarkGraph& graph, TravelLinkData& data) const
    {
        constexpr double kNever = std::numeric_limits<double>::infinity();
        std::map<int, const FlightSeed*> used; // Flight points with a flight and transport stops, by ID.
        for (const FlightSeed& seed : seeds)
        {
            if (seed.dock || std::any_of(flights.begin(), flights.end(), [&](const Flight& flight) { return flight.from == seed.id || flight.to == seed.id; }))
            {
                used[seed.id] = &seed;
            }
        }
        std::map<int, std::pair<TravelLinkData::Point, int>> placed; // Each with its leaf.
        std::map<int, double> nearest; // How far off each is placed; a dock may be found on several tiles.
        for (const GraphTileView& view : views_)
        {
            for (const FlightFloor& floor : view.tile->flightFloors)
            {
                if (!used.contains(floor.id) || (nearest.contains(floor.id) && nearest[floor.id] <= floor.apart))
                {
                    continue;
                }
                const int sampleX = floor.cell % kCellsPerAxis * kRasterPerCell + floor.sample % kRasterPerCell;
                const int sampleZ = floor.cell / kCellsPerAxis * kRasterPerCell + floor.sample / kRasterPerCell;
                const bool ground = floor.node < static_cast<std::uint32_t>(kLayerNodeBase);
                const int leaf = ground ? LeafAtSample(view, sampleX, sampleZ) : LeafOfNode(view, floor.cell, static_cast<int>(floor.node));
                if (leaf >= 0)
                {
                    const TravelLinkData::Point point{floor.id, view.tile->originZ + (sampleZ + 0.5) * kRuntimeRasterStep,
                        view.tile->originX + (sampleX + 0.5) * kRuntimeRasterStep, ground ? 0 : KeyOf(leaves_[leaf])};
                    placed[floor.id] = {point, leaf};
                    nearest[floor.id] = floor.apart;
                }
            }
        }
        double farthest = 0.0;
        for (const auto& [id, seed] : used)
        {
            const auto found = placed.find(id);
            if (found == placed.end())
            {
                std::cout << "Flights: no way to " << (seed->dock ? "" : "flight point " + std::to_string(id) + " ") << seed->name << ", so its "
                    << (seed->dock ? "transport cannot be used" : "flights are left out") << '\n';
                continue;
            }
            if (seed->dock)
            {
                const TravelLinkData::Point& point = found->second.first;
                std::cout << "Transports: " << seed->name << " is boarded at " << point.worldX << ", " << point.worldY << (point.floor != 0 ? " on a layer piece, " : " on the ground, ")
                    << std::round(std::hypot(point.worldX - seed->worldX, point.worldY - seed->worldY) * 100.0) / 100.0 << " yd from it\n";
                continue;
            }
            farthest = std::max(farthest, std::hypot(found->second.first.worldX - seed->worldX, found->second.first.worldY - seed->worldY));
        }
        for (const Flight& flight : flights)
        {
            if (placed.contains(flight.from) && placed.contains(flight.to))
            {
                data.flights.push_back(flight);
            }
        }
        if (placed.empty())
        {
            return;
        }

        std::vector<FlightStop> stops;
        std::size_t layered = 0;
        for (const auto& [id, place] : placed)
        {
            const auto& [point, leaf] = place;
            data.points.push_back(point);
            layered += point.floor != 0 ? 1 : 0;
            stops.push_back({leaves_[leaf].cluster, FloodFlightStop(leaf, point.worldX, point.worldY, false, nodeOf),
                FloodFlightStop(leaf, point.worldX, point.worldY, true, nodeOf)});
        }

        // Walking times between flight points. Two in one cluster may be joined without passing an entrance, so theirs is the straight line's.
        const std::size_t count = stops.size();
        std::vector<double> walks(count * count, kNever);
        std::size_t apart = 0;
        ParallelFor(count, [&](std::size_t from)
        {
            thread_local std::vector<double> reached;
            FindLandmarkTimes(graph, stops[from].leave, reached);
            for (std::size_t to = 0; to < count; ++to)
            {
                double& walk = walks[from * count + to];
                if (stops[from].cluster == stops[to].cluster)
                {
                    walk = std::hypot(data.points[to].worldX - data.points[from].worldX, data.points[to].worldY - data.points[from].worldY) * kLandmarkWalkPace;
                    continue;
                }
                for (const auto& [seconds, node] : stops[to].arrive)
                {
                    walk = std::min(walk, reached[node] + seconds);
                }
            }
        });
        // Per flight point and landmark: the least time from the landmark to the point, and the most the way from there to the landmark can
        // save; then for a walk that starts at the point, the most time from the landmark and the least to it. Infinite where nothing holds.
        std::vector<std::array<double, 4>> bounds;
        for (const FlightStop& stop : stops)
        {
            for (const std::size_t landmark : chosen)
            {
                const std::vector<double>& from = times[0][landmark];
                const std::vector<double>& to = times[1][landmark];
                std::array<double, 4> bound = {kNever, stop.arrive.empty() ? kNever : 0.0, stop.leave.empty() ? kNever : 0.0, kNever};
                for (const auto& [seconds, node] : stop.arrive)
                {
                    bound[0] = std::min(bound[0], from[node] + seconds);
                    bound[1] = std::max(bound[1], to[node] - seconds);
                }
                for (const auto& [seconds, node] : stop.leave)
                {
                    bound[2] = std::max(bound[2], from[node] - seconds);
                    bound[3] = std::min(bound[3], to[node] + seconds);
                }
                bounds.push_back(bound);
            }
        }

        double longest = 0.0;
        for (const double walk : walks)
        {
            longest = walk < kNever ? std::max(longest, walk) : longest;
            apart += walk < kNever ? 0 : 1;
        }
        for (const std::array<double, 4>& bound : bounds)
        {
            for (const double seconds : bound)
            {
                longest = seconds < kNever ? std::max(longest, seconds) : longest;
            }
        }
        data.timeUnit = std::max(1, static_cast<int>(std::ceil(longest * 1000.0 / (kLandmarkNoTime - 1))));
        // Rounded so that a bound made from them never exceeds the walk.
        const auto put = [&](std::vector<std::uint8_t>& bytes, double seconds, bool up)
        {
            const double units = seconds * 1000.0 / data.timeUnit;
            PutU16(bytes, seconds < kNever ? static_cast<unsigned int>(up ? std::ceil(units) : std::floor(units)) : kLandmarkNoTime);
        };
        for (const std::array<double, 4>& bound : bounds)
        {
            put(data.landmarkTimes, bound[0], false);
            put(data.landmarkTimes, bound[1], true);
            put(data.landmarkTimes, bound[2], true);
            put(data.landmarkTimes, bound[3], false);
        }
        for (const double walk : walks)
        {
            put(data.walkTimes, walk, false);
        }
        std::cout << "Flights: " << data.flights.size() << " between " << count << " flight points and docks, " << layered << " of them on layer pieces, at most "
            << std::round(farthest * 100.0) / 100.0 << " yd from the flight master's position; " << apart << " pairs have no walk; longest time "
            << std::lround(longest) << " s, in units of " << data.timeUnit << " ms\n";
    }

    // Record which candidates would save each entrance that the search of a route expands. A* expands an entrance when its time from the
    // origin plus the bound on the rest is below the route's time.
    void TraceTrainingRoute(const std::vector<int>& entrances, const std::vector<double>& reached, int target,
        const std::array<std::vector<std::vector<double>>, 2>& times, TrainingRoute& route) const
    {
        const GraphPortal& end = portals_[entrances[target]];
        for (std::size_t node = 0; node < entrances.size(); ++node)
        {
            const double rest = reached[target] - reached[node];
            if (rest <= 0.0)
            {
                continue;
            }
            const GraphPortal& portal = portals_[entrances[node]];
            if (std::hypot(portal.worldX - end.worldX, portal.worldY - end.worldY) * kLandmarkWalkPace >= rest)
            {
                continue;
            }
            ++route.expanded;
            std::uint32_t savers = 0;
            for (std::size_t candidate = 0; candidate < times[0].size(); ++candidate)
            {
                const double to = times[1][candidate][node];
                if (times[0][candidate][target] - times[0][candidate][node] >= rest
                    || (to < std::numeric_limits<double>::infinity() && to - times[1][candidate][target] >= rest))
                {
                    savers |= 1U << candidate;
                }
            }
            if (savers != 0)
            {
                route.savers.push_back(savers);
            }
        }
    }

    // Pick landmarks one at a time, each the candidate that saves the most on top of those before it, as a share of each route's
    // expansions. Sets unsaved to the mean share left.
    static std::vector<std::size_t> PickLandmarks(std::vector<TrainingRoute>& routes, std::size_t candidateCount, double& unsaved)
    {
        std::vector<std::size_t> chosen;
        std::vector<std::array<std::uint32_t, kLandmarkCandidates>> saved(routes.size());
        const auto routeCount = std::count_if(routes.begin(), routes.end(), [](const TrainingRoute& route) { return route.expanded > 0; });
        std::uint32_t taken = 0;
        while (chosen.size() < std::min(kLandmarkCount, candidateCount))
        {
            ParallelFor(routes.size(), [&](std::size_t index)
            {
                saved[index].fill(0);
                for (const std::uint32_t savers : routes[index].savers)
                {
                    for (std::uint32_t rest = savers; rest != 0; rest &= rest - 1)
                    {
                        ++saved[index][std::countr_zero(rest)];
                    }
                }
            });
            // Summed in route order, so that rounding cannot change the choice between runs.
            std::array<double, kLandmarkCandidates> gains{};
            for (std::size_t index = 0; index < routes.size(); ++index)
            {
                for (std::size_t candidate = 0; candidate < candidateCount && routes[index].expanded > 0; ++candidate)
                {
                    gains[candidate] += static_cast<double>(saved[index][candidate]) / static_cast<double>(routes[index].expanded);
                }
            }
            std::size_t best = candidateCount;
            for (std::size_t candidate = 0; candidate < candidateCount; ++candidate)
            {
                if ((taken >> candidate & 1U) == 0 && (best == candidateCount || gains[candidate] > gains[best]))
                {
                    best = candidate;
                }
            }
            taken |= 1U << best;
            chosen.push_back(best);
            unsaved -= routeCount > 0 ? gains[best] / static_cast<double>(routeCount) : 0.0;
            for (TrainingRoute& route : routes)
            {
                std::erase_if(route.savers, [&](std::uint32_t savers) { return (savers >> best & 1U) != 0; });
            }
        }
        return chosen;
    }

    // Layout: uint16 landmark count, uint16 time unit in milliseconds, 16 uint32 cluster offsets, then per cluster and entrance, in the
    // order of the cluster graph, two uint16 per landmark: the time from it and the time to it.
    void EncodeLandmarkTimes(const std::vector<int>& nodeOf, const std::vector<std::size_t>& chosen, const std::array<std::vector<std::vector<double>>, 2>& times)
    {
        double longest = 0.0;
        for (const std::vector<std::vector<double>>& direction : times)
        {
            for (const std::size_t landmark : chosen)
            {
                for (const double seconds : direction[landmark])
                {
                    longest = seconds < std::numeric_limits<double>::infinity() ? std::max(longest, seconds) : longest;
                }
            }
        }
        const int unit = std::max(1, static_cast<int>(std::ceil(longest * 1000.0 / (kLandmarkNoTime - 1))));
        if (unit > 65535)
        {
            Fail("a travel time of " + std::to_string(longest) + " s from or to a landmark does not fit the landmark times");
        }

        std::atomic<std::size_t> byteCount{0};
        ParallelFor(views_.size(), [&](std::size_t viewIndex)
        {
            CompiledTile& tile = *views_[viewIndex].tile;
            const int firstCluster = (tile.tileY * 64 + tile.tileX) * kClustersPerTile;
            std::size_t entranceCount = 0;
            for (int local = 0; local < kClustersPerTile; ++local)
            {
                const auto entrances = clusterEntrances_.find(firstCluster + local);
                entranceCount += entrances != clusterEntrances_.end() ? entrances->second.size() : 0;
            }
            std::vector<std::uint8_t>& bytes = tile.landmarkTimes;
            bytes.reserve(kLandmarkHeaderBytes + entranceCount * chosen.size() * 4);
            PutU16(bytes, static_cast<unsigned int>(chosen.size()));
            PutU16(bytes, static_cast<unsigned int>(unit));
            std::size_t offset = kLandmarkHeaderBytes;
            for (int local = 0; local < kClustersPerTile; ++local)
            {
                PutU32(bytes, static_cast<std::uint32_t>(offset));
                const auto entrances = clusterEntrances_.find(firstCluster + local);
                offset += entrances != clusterEntrances_.end() ? entrances->second.size() * chosen.size() * 4 : 0;
            }
            for (int local = 0; local < kClustersPerTile; ++local)
            {
                const auto entrances = clusterEntrances_.find(firstCluster + local);
                if (entrances == clusterEntrances_.end())
                {
                    continue;
                }
                for (const int portal : entrances->second)
                {
                    for (const std::size_t landmark : chosen)
                    {
                        for (const std::vector<std::vector<double>>& direction : times)
                        {
                            const double seconds = direction[landmark][nodeOf[portal]];
                            PutU16(bytes, seconds < std::numeric_limits<double>::infinity()
                                ? static_cast<unsigned int>(std::lround(seconds * 1000.0 / unit)) : kLandmarkNoTime);
                        }
                    }
                }
            }
            byteCount += bytes.size();
        });
        std::cout << "Landmark times: longest " << std::lround(longest) << " s, in units of " << unit << " ms, " << byteCount << " bytes\n";
    }

    // The stored form of a surface on a path of a cluster: 0 for the ground, else 1 + the piece's cell in the cluster * kPathPieceSlots
    // + its piece number; -1 when the piece lies outside the cluster or its number does not fit.
    int PathSurface(int piece, int viewIndex, int clusterX, int clusterZ) const
    {
        if (piece < 0)
        {
            return 0;
        }
        const GraphLeaf& leaf = leaves_[piece];
        const int cellX = leaf.cell % kCellsPerAxis;
        const int cellZ = leaf.cell / kCellsPerAxis;
        const int number = leaf.node - kLayerNodeBase;
        if (leaf.tile != viewIndex || cellX / kClusterCells != clusterX || cellZ / kClusterCells != clusterZ || number < 0 || number + 1 >= kPathPieceSlots)
        {
            return -1;
        }
        return ((cellZ % kClusterCells) * kClusterCells + cellX % kClusterCells) * kPathPieceSlots + number + 1;
    }

    // Append the stored path of an edge: a header with the count of its inner points, then the surfaces it leaves its start on and
    // reaches its end on, if either is a piece, then its inner points. A path ending in a slide stops before the slide's mouth, which the
    // runtime adds. Returns the inner points stored, or -1 when the path cannot be stored and only a header marks it missing.
    int AppendPath(std::vector<std::uint8_t>& bytes, int viewIndex, int clusterX, int clusterZ, const GraphEdge& edge, int targetPortal) const
    {
        const std::vector<PathPoint>& points = edge.points;
        if (points.empty())
        {
            PutU16(bytes, kPathMissingFlag);
            return -1;
        }
        const CompiledTile& tile = *views_[viewIndex].tile;
        std::size_t last = points.size() - 1; // The end; the inner points lie between it and the start.
        int endIn = points[last].inPiece;
        const int targetSlide = portals_[targetPortal].slide;
        if (targetSlide >= 0 && last > 1 && points[last - 1].mouth && points[last - 1].worldX == slides_[targetSlide].mouthX
            && points[last - 1].worldY == slides_[targetSlide].mouthY)
        {
            --last;
            endIn = points[last].inPiece;
        }
        const int startOut = PathSurface(points[0].outPiece, viewIndex, clusterX, clusterZ);
        const int endSurface = PathSurface(endIn, viewIndex, clusterX, clusterZ);
        std::vector<std::uint8_t> encoded;
        bool storable = startOut >= 0 && endSurface >= 0 && last - 1 <= kPathMaxPoints;
        const double cornerX = tile.originX + clusterX * kClusterCells * kRasterPerCell * kRasterStep;
        const double cornerZ = tile.originZ + clusterZ * kClusterCells * kRasterPerCell * kRasterStep;
        for (std::size_t index = 1; index < last && storable; ++index)
        {
            const PathPoint& point = points[index];
            const double x = std::round((point.worldY - cornerX) / kRasterStep * kPathUnitsPerSample);
            const double z = std::round((point.worldX - cornerZ) / kRasterStep * kPathUnitsPerSample);
            const int in = PathSurface(point.inPiece, viewIndex, clusterX, clusterZ);
            const int out = PathSurface(point.outPiece, viewIndex, clusterX, clusterZ);
            storable = x >= 0.0 && x < kPathPositionLimit && z >= 0.0 && z < kPathPositionLimit && in >= 0 && out >= 0;
            const bool mouth = point.mouth && index + 1 < last && points[index + 1].landing;
            PutU16(encoded, static_cast<unsigned int>(x) | (mouth ? kPathMouthFlag : 0U));
            PutU16(encoded, static_cast<unsigned int>(z) | (in != 0 || out != 0 ? kPathSurfacesFlag : 0U));
            if (in != 0 || out != 0)
            {
                PutU16(encoded, static_cast<unsigned int>(std::max(in, 0)));
                PutU16(encoded, static_cast<unsigned int>(std::max(out, 0)));
            }
        }
        if (!storable)
        {
            PutU16(bytes, kPathMissingFlag);
            return -1;
        }
        const bool surfaces = startOut != 0 || endSurface != 0;
        PutU16(bytes, static_cast<unsigned int>(last - 1) | (surfaces ? kPathSurfacesFlag : 0U));
        if (surfaces)
        {
            PutU16(bytes, static_cast<unsigned int>(startOut));
            PutU16(bytes, static_cast<unsigned int>(endSurface));
        }
        bytes.insert(bytes.end(), encoded.begin(), encoded.end());
        return static_cast<int>(last - 1);
    }

    void EncodeTiles()
    {
        std::size_t pathPoints = 0;
        std::size_t missingPaths = 0;
        std::size_t pathBytes = 0;
        std::size_t entranceCount = 0;
        std::size_t edgeCount = 0;
        std::size_t byteCount = 0;
        std::size_t largestCluster = 0;
        std::array<std::size_t, kGraphModeCount> clustersByMode{};
        std::array<std::size_t, kGraphModeCount> edgesByMode{};
        std::array<std::size_t, 1 << kMoveClassCount> edgesByClasses{};
        std::size_t variantEdges = 0;
        std::array<std::size_t, kFallTierCount> edgesByTier{};
        std::size_t tieredClusters = 0;
        for (GraphTileView& view : views_)
        {
            // Layout: 16 uint32 cluster offsets, then per cluster: uint16 entrance count, uint32 portal keys, per entrance
            // uint16 hubs it reaches and uint16 hubs reaching it for each fall tier, and per entrance its edge count followed by
            // 3-byte edges: target entrance index + cost in eighths of a yard * 512, little-endian. Edges are in tier order, and
            // the count is a uint16, or where the cluster has edges above the first tier, one per tier of the edges up to it.
            std::vector<std::uint8_t>& bytes = view.tile->clusterGraph;
            bytes.assign(kClustersPerTile * 4, 0);
            // Paths layout: 16 uint32 cluster offsets, then per cluster a uint32 offset of each entrance's first path, and the paths of
            // its edges in the graph's order (see AppendPath).
            std::vector<std::uint8_t>& paths = view.tile->clusterPaths;
            paths.assign(kClustersPerTile * 4, 0);
            const auto setU32 = [](std::vector<std::uint8_t>& target, std::size_t at, std::size_t value)
            {
                for (int shift = 0; shift < 32; shift += 8)
                {
                    target[at + shift / 8] = static_cast<std::uint8_t>((value >> shift) & 0xFF);
                }
            };
            const int viewIndex = static_cast<int>(&view - views_.data());
            const int tileIndex = view.tile->tileY * 64 + view.tile->tileX;
            for (int local = 0; local < kClustersPerTile; ++local)
            {
                setU32(bytes, local * 4, bytes.size());
                setU32(paths, local * 4, paths.size());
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
                const bool tiered = std::any_of(edges.begin(), edges.end(), [](const std::vector<GraphEdge>& row)
                {
                    return !row.empty() && row.back().tier > 0;
                });
                tieredClusters += tiered ? 1 : 0;
                PutU16(bytes, static_cast<unsigned int>(entrances->second.size()) | static_cast<unsigned int>(mode) << kGraphModeShift
                    | (tiered ? kGraphTieredFlag : 0U));
                ++clustersByMode[mode];
                for (int portal : entrances->second)
                {
                    PutU32(bytes, portals_[portal].key);
                }
                for (int portal : entrances->second)
                {
                    for (const auto& masks : hubMasks_.at(portal))
                    {
                        PutU16(bytes, masks.first);
                        PutU16(bytes, masks.second);
                    }
                }
                for (const std::vector<GraphEdge>& row : edges)
                {
                    for (int tier = tiered ? 0 : kFallTierCount - 1; tier < kFallTierCount; ++tier)
                    {
                        PutU16(bytes, static_cast<unsigned int>(std::count_if(row.begin(), row.end(), [&](const GraphEdge& edge) { return edge.tier <= tier; })));
                    }
                    for (const GraphEdge& edge : row)
                    {
                        ++edgesByTier[edge.tier];
                    }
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
                const std::size_t table = paths.size();
                paths.resize(table + edges.size() * 4, 0);
                for (std::size_t source = 0; source < edges.size(); ++source)
                {
                    setU32(paths, table + source * 4, paths.size());
                    for (const GraphEdge& edge : edges[source])
                    {
                        const int stored = AppendPath(paths, viewIndex, local % kClustersPerAxis, local / kClustersPerAxis, edge,
                            entrances->second[edge.target]);
                        pathPoints += stored > 0 ? stored : 0;
                        missingPaths += stored < 0 ? 1 : 0;
                    }
                }
                entranceCount += entrances->second.size();
                largestCluster = std::max(largestCluster, entrances->second.size());
            }
            byteCount += bytes.size();
            pathBytes += paths.size();
        }
        std::cout << "Paths: " << pathPoints << " inner points on " << edgeCount << " edges, " << missingPaths << " not stored, "
            << pathBytes << " bytes\n";
        std::cout << "Graph: " << leaves_.size() << " leaves, " << portals_.size() << " portals, "
            << clusterLeaves_.size() << " clusters, " << entranceCount << " cluster entrances (largest cluster "
            << largestCluster << "), " << edgeCount << " intra-cluster edges, " << byteCount << " bytes\n";
        std::cout << "  Edges by fall tier:";
        for (int tier = 0; tier < kFallTierCount; ++tier)
        {
            std::cout << ' ' << edgesByTier[tier] << " under " << kFallTiers[tier] << " yd" << (tier + 1 < kFallTierCount ? "," : "");
        }
        std::cout << "; " << tieredClusters << " clusters have more than the first\n";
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

// Print the walkable-surfaces totals.
void PrintSurfaceSummary(const std::vector<CompiledTile>& tiles, bool report)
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
        total.culledSteepSamples += surfaces.culledSteepSamples;
        total.marginFloors += surfaces.marginFloors;
        total.narrowFloors += surfaces.narrowFloors;
        total.restoredCells += surfaces.restoredCells;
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
        << " of them culled as ground no seed reaches and " << total.culledSteepSamples
        << " as steep ground touching only culled ground\n";
    std::cout << "Surfaces: " << total.marginFloors << " floors dropped for clearance from collision and ledges, " << total.narrowFloors
        << " kept without it; " << total.restoredCells << " cells kept theirs to stay connected once encoded\n";
    if (report)
    {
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
        swim.wmoTerrainSamples += surfaces.wmoTerrainSamples;
        swim.wmoSwimSamples += surfaces.wmoSwimSamples;
        swim.wmoHazardSamples += surfaces.wmoHazardSamples;
        swim.wmoUnbeddedSamples += surfaces.wmoUnbeddedSamples;
        swim.swimPieces += surfaces.swimPieces;
    }
    if (swim.wmoTerrainSamples + swim.wmoSwimSamples + swim.wmoHazardSamples + swim.wmoUnbeddedSamples > 0)
    {
        std::cout << "WMO liquid samples: " << swim.wmoTerrainSamples << " over the terrain; over placed collision, " << swim.wmoSwimSamples
            << " with a swim floor, " << swim.wmoHazardSamples << " hazard, " << swim.wmoUnbeddedSamples << " with no floor below; "
            << swim.swimPieces << " layer pieces swum\n";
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
    std::size_t corners = 0;
    std::size_t groundPieces = 0;
    std::size_t droppedPieces = 0;
    std::size_t extended = 0;
    std::size_t layerCells = 0;
    std::size_t groundRecords = 0;
    std::size_t layerMaskRecords = 0;
    std::array<std::size_t, 9> bytes{};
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
        corners += surfaces.cornerSamples;
        groundPieces += surfaces.groundPieces;
        droppedPieces += surfaces.droppedPieces;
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
        bytes[8] += tile.linkGaps.size();
    }
    if (pieces == 0 && masked == 0)
    {
        return;
    }
    std::cout << "Surface format: " << masked << " masked cells (" << groundRecords << " distinct masks), " << carved
        << " triangles carved whole, " << split << " triangles split into pieces (" << minor << " samples outside the largest, and " << corners << " to connect through corners, in " << groundPieces << " layer pieces, after dropping " << droppedPieces << " no route needs); "
        << keptPieces << " of " << pieces << " layer pieces reached from terrain level (" << layerMaskRecords
        << " distinct partial masks), " << keptLinks << " links (" << unreachableLinks
        << " floor connections within tiles dropped, on or across an absent ground triangle), " << layerCells << " layer cells, " << extended << " extended groups\n";
    std::cout << "Steep triangles under floors of placed objects: " << covered << " coded walkable, " << coveredSteep
        << " kept steep under a steep or uneven floor, " << partlyCovered << " walked only where the floor covers them\n";
    const std::array<const char*, 9> names = {
        "cellMap", "fineTriangles", "groupExtras", "groundMasks", "layerCells", "layerPieces", "layerMasks", "layerLinks", "linkGaps"};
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
    std::vector<const CompiledTile*> byTile(64 * 64, nullptr); // A flat table, not a hash map: it is read for every cell visited.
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
        if (tileY < 0 || tileY >= 64 || tileX < 0 || tileX >= 64 || byTile[tileY * 64 + tileX] == nullptr)
        {
            return false;
        }
        const CompiledTile& tile = *byTile[tileY * 64 + tileX];
        cellX = globalX - (31 - tileY) * kCellsPerAxis;
        cellZ = globalZ - (31 - tileX) * kCellsPerAxis;
        originX = tile.originX;
        originZ = tile.originZ;
        const int triangle = type * kTrianglesPerType + cellZ * kCellsPerAxis + cellX;
        return tile.levels[cellZ * kCellsPerAxis + cellX] > 0
            || (tile.fineCodes[triangle] != kTriangleAbsent && tile.fineCodes[triangle] != kTriangleSteep);
    };
    const double cellSize = kGridStep * 2.0;
    const int maximumRing = static_cast<int>(std::ceil(kSnapSearchLimit / cellSize));

    // Blocks of cells holding a present triangle. Global cells span -32 to 31 tiles, so they are offset by 32 tiles here.
    constexpr int kGlobalOffset = 32 * kCellsPerAxis;
    constexpr int kBlocksPerAxis = 64 * kCellsPerAxis / kSnapBlockCells;
    std::vector<std::uint8_t> blockPresent(static_cast<std::size_t>(kBlocksPerAxis) * kBlocksPerAxis, 0);
    for (const CompiledTile& tile : tiles)
    {
        for (int cellZ = 0; cellZ < kCellsPerAxis; ++cellZ)
        {
            for (int cellX = 0; cellX < kCellsPerAxis; ++cellX)
            {
                const int globalX = (31 - tile.tileY) * kCellsPerAxis + cellX;
                const int globalZ = (31 - tile.tileX) * kCellsPerAxis + cellZ;
                double originX = 0.0;
                double originZ = 0.0;
                int x = 0;
                int z = 0;
                for (int type = 0; type < kTriangleTypeCount; ++type)
                {
                    if (present(globalX, globalZ, type, originX, originZ, x, z))
                    {
                        blockPresent[static_cast<std::size_t>((globalZ + kGlobalOffset) / kSnapBlockCells) * kBlocksPerAxis
                            + (globalX + kGlobalOffset) / kSnapBlockCells] = 1;
                        break;
                    }
                }
            }
        }
    }
    const auto blockHolds = [&](int blockX, int blockZ)
    {
        return blockX >= 0 && blockX < kBlocksPerAxis && blockZ >= 0 && blockZ < kBlocksPerAxis
            && blockPresent[static_cast<std::size_t>(blockZ) * kBlocksPerAxis + blockX] != 0;
    };
    // A cell within ring r of a triangle lies within block ring (r + kSnapBlockCells - 1) / kSnapBlockCells of its block.
    const int maximumBlockRing = (maximumRing + kSnapBlockCells - 1) / kSnapBlockCells;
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
            const auto visit = [&](int dx, int dz)
            {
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
            };

            // The nearest block holding a present triangle: every cell in a nearer block ring is empty, so the rings of
            // cells those blocks hold are skipped, and without such a block the triangle has none within the search limit.
            // This keeps triangles far from walkable ground from scanning every ring up to the limit.
            const int blockX = (globalX + kGlobalOffset) / kSnapBlockCells;
            const int blockZ = (globalZ + kGlobalOffset) / kSnapBlockCells;
            int blockRing = 0;
            for (; blockRing <= maximumBlockRing; ++blockRing)
            {
                bool found = false;
                for (int d = -blockRing; d <= blockRing && !found; ++d)
                {
                    found = blockHolds(blockX + d, blockZ - blockRing) || blockHolds(blockX + d, blockZ + blockRing)
                        || blockHolds(blockX - blockRing, blockZ + d) || blockHolds(blockX + blockRing, blockZ + d);
                }
                if (found)
                {
                    break;
                }
            }
            const int firstRing = blockRing > maximumBlockRing ? maximumRing + 1 : std::max(0, (blockRing - 1) * kSnapBlockCells);
            for (int ring = firstRing; ring <= maximumRing && !(best <= (ring - 1) * cellSize); ++ring)
            {
                if (ring == 0)
                {
                    visit(0, 0);
                    continue;
                }
                // Visit only the ring's outer edge; its inside was visited by the rings before.
                for (int d = -ring; d <= ring; ++d)
                {
                    visit(d, -ring);
                    visit(d, ring);
                }
                for (int d = -ring + 1; d < ring; ++d)
                {
                    visit(-ring, d);
                    visit(ring, d);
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
    std::cout << "Liquids: " << liquidTiles << " of " << tiles.size() << " tiles hold liquid; swim depth " << kSwimDepth << " yd\n";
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

// Compile one tile for its statistics and debug output.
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
    const std::unique_ptr<ObstacleSet> obstacles = LoadObstacles(options, options.input.parent_path(), placementFiles);
    obstacles->debugFloors = true;
    const LiquidRules liquids = LoadLiquidRules(VersionRootOfMap(options.input.parent_path()));
    LoadWmoLiquids(*obstacles, liquids);
    std::vector<CompiledTile> tiles;
    tiles.push_back(CompileTile(options.input, *obstacles, liquids, {}));
    // As the map form, but the tile alone is not culled again: its unreached ground stays, and only their pieces drop.
    JoinSurfaceTiles(tiles, nullptr);
    FinishJoinedTiles(tiles, nullptr);
    SlideTracer(tiles).TraceAll();
    const std::vector<std::vector<std::uint8_t>> reached = FloodMap(tiles);
    JoinSurfaceTiles(tiles, &reached);
    FinishJoinedTiles(tiles, nullptr);
    ReleaseSurfaceData(tiles);
    PrintTileReport(tiles[0]);
    PrintSurfaceSummary(tiles, options.report);
    PrintLiquidSummary(tiles, liquids);
}

// Compile a map's tiles with their cluster graph.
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
    const LiquidRules liquids = LoadLiquidRules(VersionRootOfMap(options.mapInput));
    LoadWmoLiquids(*obstacles, liquids);
    std::vector<FlightSeed> seeds = ReadFlightSeeds(VersionRootOfMap(options.mapInput), options.mapID);
    std::cout << "Reachability: " << seeds.size() << " flight points of flight masters on the map\n";
    const std::vector<Flight> flights = ReadFlights(VersionRootOfMap(options.mapInput), seeds);
    const std::vector<TransportStop> transportStops = ReadTransportStops(VersionRootOfMap(options.mapInput));
    const std::vector<FlightSeed> docks = DockSeeds(transportStops, options.mapID);
    seeds.insert(seeds.end(), docks.begin(), docks.end());
    // Each tile's surfaces at the cull point, cached on disk until the map-wide pass knows what to cull.
    const fs::path cacheDirectory = fs::temp_directory_path() / ("navmesh_compile_" + std::to_string(options.mapID) + "_"
        + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    fs::create_directories(cacheDirectory);
    struct CacheCleanup
    {
        fs::path directory;
        ~CacheCleanup()
        {
            std::error_code error;
            fs::remove_all(directory, error);
        }
    } cacheCleanup{cacheDirectory};
    const auto cacheFileOf = [&](const fs::path& input)
    {
        return cacheDirectory / (input.stem().string() + ".bin");
    };
    // Start the tiles with the most placed collision first, so that no slow tile is left running alone at the end.
    std::vector<std::size_t> inputOrder(inputs.size());
    std::vector<std::size_t> inputTriangles(inputs.size(), 0);
    for (std::size_t index = 0; index < inputs.size(); ++index)
    {
        inputOrder[index] = index;
        const auto found = obstacles->tileInstances.find(ParseTileCoordinate(inputs[index], true) * 64 + ParseTileCoordinate(inputs[index], false));
        if (found == obstacles->tileInstances.end())
        {
            continue;
        }
        for (const std::uint32_t instance : found->second)
        {
            inputTriangles[index] += obstacles->instances[instance].mesh->faces.size();
        }
    }
    std::stable_sort(inputOrder.begin(), inputOrder.end(),
        [&](std::size_t a, std::size_t b) { return inputTriangles[a] > inputTriangles[b]; });
    std::vector<CompiledTile> tiles(inputs.size());
    std::vector<double> tileSeconds(inputs.size(), 0.0);
    std::vector<std::string> errors(inputs.size());
    std::vector<char> empty(inputs.size(), 0);
    std::atomic<std::size_t> nextInput{0};
    Progress progress("Compiling tiles", inputs.size());
    const auto worker = [&]()
    {
        for (std::size_t item = nextInput++; item < inputs.size(); item = nextInput++)
        {
            const std::size_t index = inputOrder[item];
            try
            {
                const fs::path cacheFile = cacheFileOf(inputs[index]);
                const auto tileStart = std::chrono::steady_clock::now();
                tiles[index] = CompileTile(inputs[index], *obstacles, liquids, seeds, &cacheFile);
                tileSeconds[index] = std::chrono::duration<double>(std::chrono::steady_clock::now() - tileStart).count();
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
    std::vector<double> compiledSeconds;
    for (std::size_t index = 0; index < inputs.size(); ++index)
    {
        if (empty[index])
        {
            std::cout << "Skipping empty terrain tile: " << inputs[index].string() << '\n';
        }
        else
        {
            compiled.push_back(std::move(tiles[index]));
            compiledSeconds.push_back(tileSeconds[index]);
        }
    }

    // Encode every tile once and trace its slides, which the map pass follows from the seeds; then cull what it leaves
    // unreached, resuming each tile with ground to cull or corners to connect across its borders from its cache, and finish again the tiles that changed and their
    // neighbors, whose links across seams change with them.
    RunTimedStep("Joining tiles", [&]() { JoinSurfaceTiles(compiled, nullptr); });
    RunTimedStep("Finishing tiles", [&]() { FinishJoinedTiles(compiled, nullptr); });
    std::vector<std::vector<SeamContact>> seamContacts;
    RunTimedStep("Finding corner contacts", [&]() { seamContacts = FindSeamContacts(compiled); });
    SlideTracer(compiled).TraceAll();
    std::vector<std::vector<std::uint8_t>> reached;
    RunTimedStep("Flooding from flight points", [&]() { reached = FloodMap(compiled); });
    std::vector<std::vector<std::int32_t>> unreached(compiled.size());
    std::vector<std::vector<std::uint32_t>> seamCorners(compiled.size());
    std::vector<std::uint8_t> changed(compiled.size(), 0);
    std::vector<std::size_t> again;
    std::size_t components = 0;
    for (std::size_t index = 0; index < compiled.size(); ++index)
    {
        const std::vector<std::uint8_t>& flags = compiled[index].surfaceData.componentFlags;
        for (std::size_t component = 0; component < flags.size(); ++component)
        {
            if (!reached[index][component])
            {
                changed[index] = 1;
                if ((flags[component] & kComponentLevel) != 0)
                {
                    unreached[index].push_back(static_cast<std::int32_t>(component));
                }
            }
        }
        for (const SeamContact& contact : seamContacts[index])
        {
            const bool matters = contact.rivals.empty() || std::any_of(contact.rivals.begin(), contact.rivals.end(),
                [&](const SeamContact::Rival& rival) { return reached[rival.tile][rival.component] == 0; });
            if (reached[index][contact.component] && matters)
            {
                changed[index] = 1;
                seamCorners[index].push_back(contact.column);
            }
        }
        if (!unreached[index].empty() || !seamCorners[index].empty())
        {
            again.push_back(index);
            components += unreached[index].size();
        }
        else
        {
            fs::remove(cacheFileOf(compiled[index].source));
        }
    }
    std::cout << "Surfaces: " << components << " unreached components hold ground; culling them and connecting corners across borders in " << again.size() << " tiles\n";
    // Resume the tiles that took longest to compile first, so that no slow tile is left running alone at the end.
    std::stable_sort(again.begin(), again.end(), [&](std::size_t a, std::size_t b) { return compiledSeconds[a] > compiledSeconds[b]; });
    std::atomic<std::size_t> nextAgain{0};
    Progress againProgress("Culling unreached ground", again.size());
    const auto againWorker = [&]()
    {
        for (std::size_t item = nextAgain++; item < again.size(); item = nextAgain++)
        {
            const std::size_t index = again[item];
            try
            {
                const fs::path cacheFile = cacheFileOf(compiled[index].source);
                ResumeTile(compiled[index], *obstacles, cacheFile, unreached[index], seamCorners[index], seeds);
                fs::remove(cacheFile);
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
    std::unordered_map<int, std::size_t> byTile;
    for (std::size_t index = 0; index < compiled.size(); ++index)
    {
        byTile[compiled[index].tileY * 64 + compiled[index].tileX] = index;
    }
    std::vector<std::uint8_t> refinish = changed;
    for (std::size_t index = 0; index < compiled.size(); ++index)
    {
        for (int side = 0; side < 4 && changed[index]; ++side)
        {
            const auto found = byTile.find((compiled[index].tileY - kSideX[side]) * 64 + compiled[index].tileX - kSideZ[side]);
            if (found != byTile.end())
            {
                refinish[found->second] = 1;
            }
        }
    }
    std::cout << "Surfaces: finishing " << std::count(refinish.begin(), refinish.end(), std::uint8_t{1}) << " tiles again\n";
    RunTimedStep("Joining tiles", [&]() { JoinSurfaceTiles(compiled, &reached); });
    RunTimedStep("Finishing tiles", [&]() { FinishJoinedTiles(compiled, &refinish); });
    RunTimedStep("Dropping unreached slides", [&]() { DropUnreachedSlides(compiled, reached); });
    KeepFlightFloors(compiled);
    ReleaseSurfaceData(compiled);
    // Only with --report: nothing in the data needs it, and it searches around millions of carved triangles.
    if (options.report)
    {
        RunTimedStep("Measuring the endpoint snap", [&]() { PrintSnapReport(options, compiled); });
    }
    PrintSurfaceSummary(compiled, options.report);
    PrintLiquidSummary(compiled, liquids);
    const TravelLinkData travelLinkData = MapGraphBuilder(compiled).Build(seeds, flights);
    WriteMapTiles(options, compiled);
    WriteTravelLinks(options, travelLinkData, transportStops);
    std::cout << "Compiled " << compiled.size() << " tiles in "
        << FormatDuration(std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count()) << '\n';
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
