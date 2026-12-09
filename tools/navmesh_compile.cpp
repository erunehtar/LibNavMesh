#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <limits>
#include <map>
#include <numeric>
#include <regex>
#include <sstream>
#include <stdexcept>
#include <string>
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
constexpr int kWalkableByteCount = kTriangleSlotCount / 8;
constexpr double kTileSize = 533.3333333333333;
constexpr double kGridStep = kTileSize / 256.0;
constexpr double kGridTolerance = 0.01;
constexpr double kDuplicateHeightTolerance = 0.01;
constexpr std::uint16_t kMissingHeight = 65535;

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

struct Triangle
{
	int type;
	int cellX;
	int cellZ;
	int id;
	double slopeDegrees;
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
	int mapID = -1;
	std::string sourceProduct;
	std::string sourceBuild;
	double maxSlopeDegrees = -1.0;
};

const std::array<Pattern, kTriangleTypeCount> kPatterns = {{
	{{Point2{0, 1}, Point2{1, 0}, Point2{1, 2}}, 5.0 / 3.0, 1.0},
	{{Point2{0, 1}, Point2{1, 0}, Point2{2, 1}}, 1.0, 5.0 / 3.0},
	{{Point2{0, 0}, Point2{0, 2}, Point2{1, 1}}, 1.0 / 3.0, 1.0},
	{{Point2{0, 0}, Point2{1, 1}, Point2{2, 0}}, 1.0, 1.0 / 3.0},
}};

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
		"  navmesh_compile --input <tile.obj> --output <tile.lua>\n"
		"                  --map-id <id> --source-product <product>\n"
		"                  --source-build <build> --max-slope-degrees <0..90>\n";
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
			else if (argument == "--max-slope-degrees")
			{
				std::size_t consumed = 0;
				options.maxSlopeDegrees = std::stod(value, &consumed);
				if (consumed != value.size())
				{
					Fail("invalid number for --max-slope-degrees: " + value);
				}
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

	if (options.input.empty() || options.output.empty() || options.mapID < 0
		|| options.sourceProduct.empty() || options.sourceBuild.empty()
		|| !IsFinite(options.maxSlopeDegrees)
		|| options.maxSlopeDegrees < 0.0 || options.maxSlopeDegrees > 90.0)
	{
		Fail("all arguments are required and max slope must be between 0 and 90 degrees\n" + Usage());
	}
	if (fs::absolute(options.input) == fs::absolute(options.output))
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

double CalculateSlopeDegrees(const Vec3& a, const Vec3& b, const Vec3& c)
{
	const Vec3 u{b.x - a.x, b.y - a.y, b.z - a.z};
	const Vec3 v{c.x - a.x, c.y - a.y, c.z - a.z};
	const double nx = u.y * v.z - u.z * v.y;
	const double ny = u.z * v.x - u.x * v.z;
	const double nz = u.x * v.y - u.y * v.x;
	const double normalLength = std::sqrt(nx * nx + ny * ny + nz * nz);
	if (normalLength <= std::numeric_limits<double>::epsilon())
	{
		Fail("degenerate terrain triangle found");
	}
	return std::atan2(std::hypot(nx, nz), std::abs(ny)) * 180.0 / std::acos(-1.0);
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
			output << '\\' << std::setw(3) << std::setfill('0')
				<< static_cast<unsigned int>(bytes[i]) << std::setfill(' ');
		}
		output << "\",\n";
	}
	output << "    }),\n";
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

void WriteLuaFile(
	const Options& options,
	int tileY,
	int tileX,
	double originX,
	double originZ,
	double heightMinimum,
	double heightScale,
	double maximumGridError,
	std::size_t faceCount,
	std::size_t walkableCount,
	const std::vector<std::uint8_t>& heightBytes,
	const std::vector<std::uint8_t>& walkableMask)
{
	const fs::path outputDirectory = options.output.parent_path();
	if (!outputDirectory.empty())
	{
		std::error_code error;
		fs::create_directories(outputDirectory, error);
		if (error)
		{
			Fail("unable to create output directory: " + error.message());
		}
	}

	std::ofstream output(options.output, std::ios::binary);
	if (!output)
	{
		Fail("unable to open output Lua file: " + options.output.string());
	}

	output << "-- Generated by navmesh_compile. Do not edit by hand.\n"
		<< "local LibNavMesh = LibStub(\"LibNavMesh\")\n"
		<< "local success, errorCode, errorMessage = LibNavMesh.RegisterTile({\n"
		<< "    schemaVersion = 1,\n"
		<< "    sourceProduct = " << LuaQuote(options.sourceProduct) << ",\n"
		<< "    sourceBuild = " << LuaQuote(options.sourceBuild) << ",\n"
		<< "    mapID = " << options.mapID << ",\n"
		<< "    tileY = " << tileY << ",\n"
		<< "    tileX = " << tileX << ",\n"
		<< "    gridSide = " << kGridSide << ",\n"
		<< "    triangleSlots = " << kTriangleSlotCount << ",\n"
		<< "    triangleCount = " << faceCount << ",\n"
		<< "    walkableCount = " << walkableCount << ",\n"
		<< "    maxSlopeDegrees = " << FormatNumber(options.maxSlopeDegrees) << ",\n"
		<< "    originX = " << FormatNumber(originX) << ",\n"
		<< "    originZ = " << FormatNumber(originZ) << ",\n"
		<< "    gridStep = " << FormatNumber(kGridStep) << ",\n"
		<< "    heightMinimum = " << FormatNumber(heightMinimum) << ",\n"
		<< "    heightScale = " << FormatNumber(heightScale) << ",\n"
		<< "    maxGridError = " << FormatNumber(maximumGridError) << ",\n";
	WriteByteString(output, "heightSamples", heightBytes);
	WriteByteString(output, "walkableMask", walkableMask);
	output << "})\n"
		<< "if not success then\n"
		<< "    error(\"LibNavMesh tile registration failed: \" .. tostring(errorCode) .. \": \" .. tostring(errorMessage))\n"
		<< "end\n";

	output.flush();
	if (!output)
	{
		Fail("error writing output Lua file: " + options.output.string());
	}
}

void Compile(const Options& options)
{
	const int tileY = ParseTileCoordinate(options.input, true);
	const int tileX = ParseTileCoordinate(options.input, false);

	std::vector<Vec3> vertices;
	std::vector<Face> faces;
	ReadOBJ(options.input, vertices, faces);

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
	if (std::abs((maximumX - minimumX) - kTileSize) > 0.02
		|| std::abs((maximumZ - minimumZ) - kTileSize) > 0.02)
	{
		Fail("input terrain bounds do not match the supported 533.333-unit tile size");
	}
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
	const std::vector<std::uint8_t> heightBytes =
		EncodeHeights(samples, minimumHeight, heightScale, maximumHeightError);

	std::vector<std::uint8_t> walkableMask(kWalkableByteCount, 0);
	std::vector<bool> occupiedSlots(kTriangleSlotCount, false);
	std::map<EdgeKey, std::vector<EdgeOwner>> edgeOwners;
	std::vector<double> slopes;
	slopes.reserve(faces.size());
	std::array<std::size_t, kTriangleTypeCount> typeCounts{};
	std::size_t walkableCount = 0;
	double maximumSlope = 0.0;

	for (const Face& face : faces)
	{
		const Vec3& a = vertices[face.indices[0]];
		const Vec3& b = vertices[face.indices[1]];
		const Vec3& c = vertices[face.indices[2]];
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

		const double slope = CalculateSlopeDegrees(a, b, c);
		slopes.push_back(slope);
		maximumSlope = std::max(maximumSlope, slope);
		if (slope <= options.maxSlopeDegrees)
		{
			walkableMask[triangleID / 8] |= static_cast<std::uint8_t>(1u << (triangleID % 8));
			++walkableCount;
		}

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

	std::vector<double> sortedSlopes = slopes;
	std::sort(sortedSlopes.begin(), sortedSlopes.end());
	const auto percentile = [&sortedSlopes](double fraction)
	{
		const std::size_t index = static_cast<std::size_t>(
			fraction * static_cast<double>(sortedSlopes.size() - 1));
		return sortedSlopes[index];
	};
	const std::size_t holeCount = kTriangleSlotCount - faces.size();
	WriteLuaFile(
		options,
		tileY,
		tileX,
		minimumX,
		minimumZ,
		minimumHeight,
		heightScale,
		maximumGridError,
		faces.size(),
		walkableCount,
		heightBytes,
		walkableMask);

	const std::uintmax_t outputBytes = fs::file_size(options.output);
	std::cout << "Tile: adt_" << tileY << "_" << tileX << '\n'
		<< "Map ID: " << options.mapID << '\n'
		<< "Source: " << options.sourceProduct << ' ' << options.sourceBuild << '\n'
		<< "Vertices: " << vertices.size() << " (height samples: "
		<< std::count_if(samples.begin(), samples.end(), [](const HeightSample& sample)
		{
			return sample.count > 0;
		}) << '/' << kHeightSampleCount << ")\n"
		<< "Triangles: " << faces.size() << " (missing slots: " << holeCount << ")\n"
		<< "Slope degrees: min=" << *std::min_element(slopes.begin(), slopes.end())
		<< " median=" << percentile(0.50)
		<< " p90=" << percentile(0.90)
		<< " max=" << maximumSlope << '\n'
		<< "Walkable at " << options.maxSlopeDegrees << " degrees: "
		<< walkableCount << '/' << faces.size() << '\n'
		<< "Maximum height quantization error: " << maximumHeightError << '\n'
		<< "Maximum horizontal grid reconstruction error: " << maximumGridError << '\n'
		<< "Packed payload bytes: " << heightBytes.size() + walkableMask.size() << '\n'
		<< "Lua output bytes: " << outputBytes << '\n'
		<< "Output: " << options.output.string() << '\n';
}

} // namespace

int main(int argc, char** argv)
{
	try
	{
		const Options options = ParseArguments(argc, argv);
		Compile(options);
		return 0;
	}
	catch (const std::exception& exception)
	{
		std::cerr << "navmesh_compile: " << exception.what() << '\n';
		return 1;
	}
}
