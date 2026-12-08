-- MIT License
--
-- Copyright (c) 2026 Erunehtar
--
-- Permission is hereby granted, free of charge, to any person obtaining a copy
-- of this software and associated documentation files (the "Software"), to deal
-- in the Software without restriction, including without limitation the rights
-- to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
-- copies of the Software, and to permit persons to whom the Software is
-- furnished to do so, subject to the following conditions:
--
-- The above copyright notice and this permission notice shall be included in all
-- copies or substantial portions of the Software.
--
-- THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
-- IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
-- FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
-- AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
-- LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
-- OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
-- SOFTWARE.

------------------------------------------------------------------------------------------------------------------------
-- LibNavMesh: A library for World of Warcraft addons that provides real-time navigation mesh capabilities.
------------------------------------------------------------------------------------------------------------------------

local MAJOR, MINOR = "LibNavMesh", 1
assert(LibStub, MAJOR .. " requires LibStub")

-- Lua local aliases
local assert = assert
local error = error
local floor = math.floor
local huge = math.huge
local print = print
local tonumber = tonumber
local tostring = tostring
local type = type

-- WoW API local aliases
local CreateFromMixins = _G.CreateFromMixins
local CreateVector2D = _G.CreateVector2D
local GetBestMapForUnit = C_Map.GetBestMapForUnit
local GetMapPosFromWorldPos = C_Map.GetMapPosFromWorldPos
local GetPlayerMapPosition = C_Map.GetPlayerMapPosition
local GetWorldPosFromMapPos = C_Map.GetWorldPosFromMapPos

--- Shared public API table returned by LibStub.
--- @class LibNavMesh
local LibNavMesh = LibStub:NewLibrary(MAJOR, MINOR)
if not LibNavMesh then return end -- no upgrade needed

--- Debugging flag for development and troubleshooting. Set to true to enable debug output.
LibNavMesh.DEBUG = false

--- A planar world position in the exported map coordinate frame.
--- @class LibNavMesh.WorldPosition
--- @field mapID integer Exported map coordinate-space ID.
--- @field worldX number Planar world coordinate on WoW's vertical-on-map axis.
--- @field worldY number Planar world coordinate on WoW's horizontal-on-map axis; not elevation.

--- Ordered positions from a path origin to its destination.
--- @alias LibNavMesh.Path LibNavMesh.WorldPosition[]

--- Stable error codes returned by destination-setting calls.
--- @alias LibNavMesh.SetDestinationErrorCode
---| "INVALID_ARGUMENT"
---| "PLAYER_POSITION_UNAVAILABLE"
---| "UI_UNAVAILABLE"

--- The World Map methods required to attach and position the path overlay provider.
--- @class LibNavMesh.WorldMapCanvas : Frame
--- @field AddDataProvider fun(self: LibNavMesh.WorldMapCanvas, provider: LibNavMesh.PathOverlayProvider) Attach a data provider to this map canvas.
--- @field GetCanvas fun(self: LibNavMesh.WorldMapCanvas): Frame Return the frame used for map-coordinate positioning.
--- @field GetMapID fun(self: LibNavMesh.WorldMapCanvas): integer Return the currently displayed UI map ID.

--- Overlay provider state and map access used to display a path.
--- @class LibNavMesh.PathOverlayProvider
--- @field line Line? Line region connecting the first and last path points.
--- @field pathEndMarker Texture? Texture marking the final path point.
--- @field GetMap fun(self: LibNavMesh.PathOverlayProvider): LibNavMesh.WorldMapCanvas Return the owning map canvas.

local activePath --- @type LibNavMesh.Path?
local pathOverlayProvider --- @type LibNavMesh.PathOverlayProviderMixin?

--- Check whether a value is a finite number.
--- @param value any Number value to check.
--- @return boolean isFinite True when the value is a finite number.
local function IsFiniteNumber(value)
	return type(value) == "number" and value == value and value ~= huge and value ~= -huge
end

--- Validate the map ID and planar coordinates of a world-position-like value.
--- @param worldPosition any World-position-like value to validate.
--- @return boolean isValid True when the value has a valid map ID and finite coordinates.
local function IsValidWorldPosition(worldPosition)
	return type(worldPosition) == "table"
		and IsFiniteNumber(worldPosition.mapID)
		and worldPosition.mapID == floor(worldPosition.mapID)
		and IsFiniteNumber(worldPosition.worldX)
		and IsFiniteNumber(worldPosition.worldY)
end

--- Read the player's current map ID and planar world coordinates.
--- @return LibNavMesh.WorldPosition? worldPosition Current player world position, or nil when unavailable.
local function GetPlayerWorldPosition()
	local uiMapID = GetBestMapForUnit("player")
	if not uiMapID then
		return nil
	end

	local uiMapPosition = GetPlayerMapPosition(uiMapID, "player")
	if not uiMapPosition then
		return nil
	end

	local mapID, worldPosition = GetWorldPosFromMapPos(uiMapID, uiMapPosition)
	if not mapID or not worldPosition then
		return nil
	end

	local playerWorldPosition = {
		mapID = mapID,
		worldX = worldPosition.x,
		worldY = worldPosition.y,
	}
	if not IsValidWorldPosition(playerWorldPosition) then
		return nil
	end

	return playerWorldPosition
end

--- Convert a world position to normalized coordinates on a displayed UI map.
--- @param worldPosition LibNavMesh.WorldPosition Exported planar position to convert.
--- @param uiMapID integer UI map ID whose normalized coordinates are needed.
--- @return Vector2DMixin? uiMapPosition Normalized UI-map-local coordinates, or nil when the map does not match.
local function GetUIMapPosition(worldPosition, uiMapID)
	local mapID, uiMapPosition = GetMapPosFromWorldPos(
		worldPosition.mapID,
		CreateVector2D(worldPosition.worldX, worldPosition.worldY),
		uiMapID
	)
	if mapID ~= uiMapID then
		return nil
	end

	return uiMapPosition
end

--- Manage the line and endpoint marker attached to the World Map canvas.
--- @class LibNavMesh.PathOverlayProviderMixin : LibNavMesh.PathOverlayProvider
local PathOverlayProviderMixin = {}

--- Hide the current line and endpoint marker.
function PathOverlayProviderMixin:RemoveAllData()
	if self.line then
		self.line:Hide()
	end
	if self.pathEndMarker then
		self.pathEndMarker:Hide()
	end
end

--- Reposition and show the active path overlay for the currently displayed map.
function PathOverlayProviderMixin:RefreshAllData()
	self:RemoveAllData()
	if not activePath then
		return
	end

	local map = self:GetMap()
	local canvas = map:GetCanvas()
	local uiMapID = map:GetMapID()
	local pathStartUIMapPosition = GetUIMapPosition(activePath[1], uiMapID)
	local pathEndUIMapPosition = GetUIMapPosition(activePath[#activePath], uiMapID)
	if not pathStartUIMapPosition or not pathEndUIMapPosition then
		return
	end

	if not self.line then
		self.line = canvas:CreateLine(nil, "OVERLAY")
		self.line:SetColorTexture(1, 0.2, 0.1, 0.9)
		self.line:SetThickness(2)

		self.pathEndMarker = canvas:CreateTexture(nil, "OVERLAY")
		self.pathEndMarker:SetColorTexture(1, 0.2, 0.1, 1)
		self.pathEndMarker:SetSize(8, 8)
	end

	local canvasWidth, canvasHeight = canvas:GetSize()
	self.line:ClearAllPoints()
	self.line:SetStartPoint(
		"TOPLEFT",
		canvas,
		canvasWidth * pathStartUIMapPosition.x,
		-canvasHeight * pathStartUIMapPosition.y
	)
	self.line:SetEndPoint(
		"TOPLEFT",
		canvas,
		canvasWidth * pathEndUIMapPosition.x,
		-canvasHeight * pathEndUIMapPosition.y
	)
	self.line:Show()

	self.pathEndMarker:ClearAllPoints()
	self.pathEndMarker:SetPoint(
		"CENTER",
		canvas,
		"TOPLEFT",
		canvasWidth * pathEndUIMapPosition.x,
		-canvasHeight * pathEndUIMapPosition.y
	)
	self.pathEndMarker:Show()
end

--- Refresh the overlay after the World Map changes maps.
function PathOverlayProviderMixin:OnMapChanged()
	self:RefreshAllData()
end

--- Refresh the overlay after the map canvas changes size.
function PathOverlayProviderMixin:OnCanvasSizeChanged()
	self:RefreshAllData()
end

--- Attach the path overlay provider to the World Map if available.
--- @return LibNavMesh.PathOverlayProviderMixin? provider The provider, or nil when the World Map is unavailable.
local function GetPathOverlayProvider()
	local worldMapFrame = WorldMapFrame --- @type LibNavMesh.WorldMapCanvas?
	if not worldMapFrame or not worldMapFrame.AddDataProvider or not MapCanvasDataProviderMixin then
		return nil
	end

	if not pathOverlayProvider then
		pathOverlayProvider = CreateFromMixins(MapCanvasDataProviderMixin, PathOverlayProviderMixin)
		worldMapFrame:AddDataProvider(pathOverlayProvider)
	end

	return pathOverlayProvider
end

--- Set a destination from the player's current position and draw a straight line to it.
--- @param destinationWorldPosition LibNavMesh.WorldPosition Goal point on the player's current exported map.
--- @return boolean? success True on success; nil when the request fails.
--- @return LibNavMesh.SetDestinationErrorCode? errorCode Stable failure code, or nil on success.
--- @return string? message Diagnostic for a failure, or nil on success.
function LibNavMesh.SetDestination(destinationWorldPosition)
	if not IsValidWorldPosition(destinationWorldPosition) then
		return nil, "INVALID_ARGUMENT", "destination must include an integer mapID and finite worldX/worldY coordinates"
	end

	local originWorldPosition = GetPlayerWorldPosition()
	if not originWorldPosition then
		return nil, "PLAYER_POSITION_UNAVAILABLE", "the player's current world position is unavailable"
	end
	if originWorldPosition.mapID ~= destinationWorldPosition.mapID then
		return nil, "INVALID_ARGUMENT", "destination must be on the player's current map"
	end

	local provider = GetPathOverlayProvider()
	if not provider then
		return nil, "UI_UNAVAILABLE", "the World Map canvas is unavailable"
	end

	activePath = {
		originWorldPosition,
		{
			mapID = destinationWorldPosition.mapID,
			worldX = destinationWorldPosition.worldX,
			worldY = destinationWorldPosition.worldY,
		},
	}
	provider:RefreshAllData()

	return true
end

--- Clear the active path and hide its World Map overlay.
--- @return boolean success Always true after clearing the active path.
function LibNavMesh.ClearDestination()
	activePath = nil
	if pathOverlayProvider then
		pathOverlayProvider:RefreshAllData()
	end

	return true
end

------------------------------------------------------------------------------------------------------------------------
-- Debugging and testing region
------------------------------------------------------------------------------------------------------------------------
if LibNavMesh.DEBUG then

--- Run in-game commands for testing the path overlay.
--- @param message string Command text passed by SlashCmdList.
local function HandleLibNavMeshSlashCommand(message)
	if message == "test" then
		local playerWorldPosition = GetPlayerWorldPosition()
		if not playerWorldPosition then
			print("LibNavMesh: unable to get the player's current position.")
			return
		end

		local success, errorCode, errorMessage = LibNavMesh.SetDestination({
			mapID = playerWorldPosition.mapID,
			worldX = playerWorldPosition.worldX + 100,
			worldY = playerWorldPosition.worldY,
		})
		if not success then
			print("LibNavMesh test failed: " .. tostring(errorCode) .. ": " .. tostring(errorMessage))
			return
		end

		print("LibNavMesh: test path set 100 world units along worldX. Open the World Map to view it.")
	elseif message == "clear" then
		LibNavMesh.ClearDestination()
		print("LibNavMesh: path overlay cleared.")
	else
		print("Usage: /libnavmesh test | /libnavmesh clear")
	end
end

SLASH_LIBNAVMESH1 = "/libnavmesh"
SlashCmdList.LIBNAVMESH = HandleLibNavMeshSlashCommand

end -- End of debugging and testing region
