--!strict

local Players = game:GetService("Players") :: Players
local RunService = game:GetService("RunService") :: RunService

local TypedRemote = require(game.ReplicatedStorage.SharedPackages.TypedRemote)

local Replication = {}

local PART_ATTRIBUTE = "WallstickPart"
local OFFSET_ATTRIBUTE = "WallstickOffset"
local TIME_ATTRIBUTE = "WallstickTime"

local INTERP_MARGIN = 0.05
local CLOCK_MAX_ADJUST = 0.1
local CLOCK_SNAP_THRESHOLD = 0.5
local LAG_DECAY = 0.05
local MIN_TANGENT_DT = 0.05
local MAX_SNAPSHOTS = 16
local MAX_SAMPLE_TIME_ERROR = 5

type Snapshot = {
	time: number,
	offset: CFrame,
}

type PlaybackState = {
	part: BasePart,
	snapshots: { Snapshot },
	lag: number,
	renderTime: number,
}

-- stylua: ignore start
local replicatorRemote = TypedRemote.event("ReplicatorRemote", script) :: TypedRemote.Event<BasePart?, CFrame?, number?>
-- stylua: ignore end

Replication.ENABLED = true
Replication.REPLICATE_DEBOUNCE_TIME = 0.2

local function isFinite(n: number)
	return n == n and math.abs(n) ~= math.huge
end

local function isFiniteCFrame(cf: CFrame)
	for _, component in { cf:GetComponents() } do
		if not isFinite(component) then
			return false
		end
	end
	return true
end

local function getStick(character: Model): (BasePart?, CFrame?, number?)
	local handle = character:GetAttribute(PART_ATTRIBUTE) :: any
	local offset = character:GetAttribute(OFFSET_ATTRIBUTE)
	local sampleTime = character:GetAttribute(TIME_ATTRIBUTE)

	local part = handle and handle:Get()
	if
		typeof(part) == "Instance"
		and part:IsA("BasePart")
		and typeof(offset) == "CFrame"
		and typeof(sampleTime) == "number"
	then
		return part, offset, sampleTime
	end

	return nil, nil, nil
end

local function sampleSnapshots(snapshots: { Snapshot }, t: number): CFrame
	local count = #snapshots
	if t <= snapshots[1].time then
		return snapshots[1].offset
	elseif t >= snapshots[count].time then
		return snapshots[count].offset
	end

	local i = 1
	while snapshots[i + 1].time <= t do
		i += 1
	end

	local a, b = snapshots[i], snapshots[i + 1]
	local prev = snapshots[i - 1]

	local span = b.time - a.time
	local s = (t - a.time) / span

	local p1, p2 = a.offset.Position, b.offset.Position
	local m2 = (p2 - p1) / math.max(span, MIN_TANGENT_DT)
	local m1 = if prev then (p1 - prev.offset.Position) / math.max(a.time - prev.time, MIN_TANGENT_DT) else m2

	local s2 = s * s
	local s3 = s2 * s
	local position = (2 * s3 - 3 * s2 + 1) * p1
		+ (s3 - 2 * s2 + s) * span * m1
		+ (-2 * s3 + 3 * s2) * p2
		+ (s3 - s2) * span * m2

	local rotation = a.offset.Rotation:Lerp(b.offset.Rotation, s)
	return rotation + position
end

local function getTargetRenderTime(state: PlaybackState, serverNow: number)
	return serverNow - state.lag - Replication.REPLICATE_DEBOUNCE_TIME - INTERP_MARGIN
end

local function rebase(state: PlaybackState, newPart: BasePart)
	local oldPartCF = state.part.CFrame
	local newPartCF = newPart.CFrame
	for _, snapshot in state.snapshots do
		snapshot.offset = newPartCF:ToObjectSpace(oldPartCF * snapshot.offset)
	end
	state.part = newPart
end

function Replication.send(part: BasePart, offset: CFrame)
	assert(RunService:IsClient(), "This API can only be called from the client")
	if Replication.ENABLED then
		replicatorRemote:FireServer(part, offset, workspace:GetServerTimeNow())
	end
end

function Replication.clear()
	assert(RunService:IsClient(), "This API can only be called from the client")
	if Replication.ENABLED then
		replicatorRemote:FireServer(nil, nil, nil)
	end
end

function Replication.getRootCFrame(player: Player): CFrame?
	local character = player.Character
	if not character then
		return nil
	end

	local part, offset = getStick(character)
	if part and offset then
		return part.CFrame * offset
	end

	return nil
end

function Replication.listenServer()
	assert(RunService:IsServer(), "This API can only be called from the server")

	if not Replication.ENABLED then
		return
	end

	replicatorRemote.OnServerEvent:Connect(function(player, part: any, offset: any, sampleTime: any)
		local character = player.Character
		if not character then
			return
		end

		local isValid = typeof(part) == "Instance"
			and part:IsA("BasePart")
			and part:IsDescendantOf(workspace)
			and typeof(offset) == "CFrame"
			and isFiniteCFrame(offset)
			and typeof(sampleTime) == "number"
			and isFinite(sampleTime)
			and math.abs(sampleTime - workspace:GetServerTimeNow()) < MAX_SAMPLE_TIME_ERROR

		if isValid then
			character:SetAttribute(PART_ATTRIBUTE, part)
			character:SetAttribute(OFFSET_ATTRIBUTE, offset)
			character:SetAttribute(TIME_ATTRIBUTE, sampleTime)
		else
			character:SetAttribute(PART_ATTRIBUTE, nil)
			character:SetAttribute(OFFSET_ATTRIBUTE, nil)
			character:SetAttribute(TIME_ATTRIBUTE, nil)
		end
	end)
end

function Replication.listenClient()
	assert(RunService:IsClient(), "This API can only be called from the client")

	if not Replication.ENABLED then
		return
	end

	local states: { [Model]: PlaybackState } = {}
	local visited: { [Model]: true } = {}

	RunService.PreRender:Connect(function(dt)
		local serverNow = workspace:GetServerTimeNow()
		table.clear(visited)

		for _, player in Players:GetPlayers() do
			if player == Players.LocalPlayer then
				continue
			end

			local character = player.Character
			if not character then
				continue
			end

			visited[character] = true

			local rootPart = character:FindFirstChild("HumanoidRootPart") :: BasePart?
			local part, offset, sampleTime = getStick(character)
			local state = states[character]

			if not (rootPart and part and offset and sampleTime) then
				if state then
					states[character] = nil
					if rootPart then
						rootPart.Anchored = false
					end
				end
				continue
			end

			if not state then
				local newState: PlaybackState = {
					part = part,
					snapshots = { { time = sampleTime, offset = offset } },
					lag = serverNow - sampleTime,
					renderTime = 0,
				}
				newState.renderTime = getTargetRenderTime(newState, serverNow)
				state = newState
				states[character] = newState
			else
				local snapshots = state.snapshots
				if sampleTime > snapshots[#snapshots].time then
					if part ~= state.part then
						rebase(state, part)
					end

					table.insert(snapshots, { time = sampleTime, offset = offset })
					if #snapshots > MAX_SNAPSHOTS then
						table.remove(snapshots, 1)
					end

					local observedLag = serverNow - sampleTime
					if observedLag > state.lag then
						state.lag = observedLag
					else
						state.lag += (observedLag - state.lag) * LAG_DECAY
					end
				end

				local target = getTargetRenderTime(state, serverNow)
				local advanced = state.renderTime + dt
				local clockError = target - advanced
				if math.abs(clockError) > CLOCK_SNAP_THRESHOLD then
					state.renderTime = target
				else
					local maxAdjust = dt * CLOCK_MAX_ADJUST
					state.renderTime = advanced + math.clamp(clockError, -maxAdjust, maxAdjust)
				end

				while #snapshots >= 3 and snapshots[3].time <= state.renderTime do
					table.remove(snapshots, 1)
				end
			end

			rootPart.CFrame = state.part.CFrame * sampleSnapshots(state.snapshots, state.renderTime)
			rootPart.Anchored = true
		end

		for character in states do
			if not visited[character] then
				states[character] = nil
			end
		end
	end)
end

return Replication
