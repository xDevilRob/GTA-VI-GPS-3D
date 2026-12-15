-- Route snapshot cache. No native calls or hooks; backend must be independently
-- verified before integration. Call update on the game tick only.
local RouteProvider = {}
local EMPTY_POINTS = table.freeze({})

local function finite(n)
	return type(n) == "number" and n == n and math.abs(n) < 100000000
end

function RouteProvider.new(backend)
	assert(type(backend) == "table" and type(backend.read) == "function", "verified backend required")
	local points, revision, status, error_message = EMPTY_POINTS, 0, "WAITING", nil
	local function clear(next_status, reason)
		if #points > 0 then revision += 1 end
		points, status, error_message = EMPTY_POINTS, next_status, reason
	end
	return {
		update = function(waypoint_active)
			if waypoint_active ~= true then clear("NO_WAYPOINT"); return end
			local ok, snapshot = pcall(backend.read)
			if not ok then clear("READ_ERROR", tostring(snapshot)); return end
			if type(snapshot) ~= "table" then clear("INVALID_SNAPSHOT", "backend returned a non-table snapshot"); return end
			-- Pending routes must never expose stale geometry from a previous pin.
			if snapshot.pending then clear("PENDING"); return end
			if snapshot.ready ~= true then clear("NO_ROUTE"); return end
			local source = snapshot.points
			if type(source) ~= "table" or #source < 2 or #source > 4096 then
				clear("INVALID_COUNT", "route point count outside 2..4096"); return
			end
			local candidate, changed = {}, #source ~= #points
			for i, p in ipairs(source) do
				if type(p) ~= "table" or not finite(p.x) or not finite(p.y) or not finite(p.z) then
					clear("INVALID_POINT", "invalid coordinate at route point " .. i); return
				end
				candidate[i] = table.freeze({x=p.x, y=p.y, z=p.z})
				local old = points[i]
				if old == nil or old.x ~= p.x or old.y ~= p.y or old.z ~= p.z then changed = true end
			end
			if changed then points = table.freeze(candidate); revision += 1 end
			status, error_message = "READY", nil
		end,
		get = function()
			return table.freeze({status=status, revision=revision, points=points, error=error_message})
		end,
	}
end

return table.freeze(RouteProvider)
