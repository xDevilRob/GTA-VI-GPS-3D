-- GTA VI GPS route renderer for the installed VISE 0.4 Luau host.
-- Route slot/index/output contract follows public x3GPS::route_end usage;
-- pointer arguments are passed as VISE-managed, 16-byte-aligned buffers.
-- No route calculation hooks, offsets, or fabricated path points are used.

local SLOT = 0 -- x3GPS documents this as the player's waypoint route.
local ROUTE_POLL_SECONDS = 0.5

local NEAR_SURFACE_DISTANCE = 32.0
local PROJECTION_INTERVAL = 0.05
local PREFIX = "GPS3D GpsRoute: "
local RouteProvider = require("route_provider")

local function log(message)
	pcall(vise.log, PREFIX .. tostring(message))
end

local function finite(value)
	return type(value) == "number" and value == value and math.abs(value) < 100000000
end

local defaults = {
	enabled=true, vehicle_only=false, style=1, width=0.60, distance=140, fade=40,
	opacity=0.72, brightness=1, red=26/255, green=1, blue=217/255,
	arrow_size=2, spacing=6, outline=false,
}
local limits = {
	style={1,4}, width={0.2,1.2}, distance={30,140}, fade={0,80},
	opacity={0.1,1}, brightness={0.25,2}, red={0,1}, green={0,1}, blue={0,1},
	arrow_size={0.8,3}, spacing={4,12},
}
local settings = table.clone(defaults)
local stored_ok, stored = pcall(vise.storage.get, "navigation_style_v1")
if stored_ok and type(stored) == "table" then
	for key, default in pairs(defaults) do
		local value = stored[key]
		if type(default) == "boolean" and type(value) == "boolean" then
			settings[key] = value
		elseif limits[key] and finite(value) then
			settings[key] = math.clamp(value, limits[key][1], limits[key][2])
		end
	end
	settings.style = math.round(settings.style)
end
local save_at = nil
local function native(name, signature, ...)
	local ok, a, b, c = pcall(vise.native.call, name, signature, ...)
	if not ok then error(name .. " call failed: " .. tostring(a)) end
	return a, b, c
end

local cached_route = nil
local cached_route_key = nil
local cached_route_age = 0

local function read_route_point(point_index)
	local index_buffer = buffer.create(4)
	local point_buffer = buffer.create(16)
	buffer.writei32(index_buffer, 0, point_index)
	local found = native("PATH::_GET_POINT_OF_ROUTE_IN_GPS_SLOT", "i32,buf,buf->b",
		SLOT, index_buffer, point_buffer)
	if found ~= true then error("route point " .. point_index .. " unavailable") end
	local x = buffer.readf32(point_buffer, 0)
	local y = buffer.readf32(point_buffer, 4)
	local z = buffer.readf32(point_buffer, 8)
	if not finite(x) or not finite(y) or not finite(z) then
		error("route point " .. point_index .. " has invalid coordinates")
	end
	return {x=x, y=y, z=z}
end

local function read_route()
	local has_route = native("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", SLOT)
	local pending = native("PATH::_IS_PENDING_ROUTE_IN_GPS_SLOT", "i32->b", SLOT)
	if type(has_route) ~= "boolean" or type(pending) ~= "boolean" then
		error("route state native returned a non-boolean")
	end
	if pending then cached_route, cached_route_key = nil, nil; cached_route_age = 0; return {ready=false, pending=true, points={}} end
	if not has_route then cached_route, cached_route_key = nil, nil; cached_route_age = 0; return {ready=false, pending=false, points={}} end

	local count = native("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", SLOT)
	if type(count) ~= "number" or count % 1 ~= 0 or count < 2 or count > 4096 then
		cached_route, cached_route_key = nil, nil
		return {ready=false, pending=false, points={}}
	end
	local length = native("PATH::_GET_ROUTE_LENGTH_IN_GPS_SLOT", "i32->f32", SLOT)
	local wx, wy, wz = native("MAP::_GET_WAYPOINT_COORDS", "->v3")
	if not finite(length) or not finite(wx) or not finite(wy) or not finite(wz) then
		cached_route, cached_route_key = nil, nil
		error("route fingerprint contains invalid values")
	end
	local first = read_route_point(0)
	local last = read_route_point(count - 1)
	local key = string.format("%d|%.2f|%.1f|%.1f|%.1f|%.2f|%.2f|%.2f|%.2f|%.2f|%.2f",
		count, length, wx, wy, wz, first.x, first.y, first.z, last.x, last.y, last.z)
	if cached_route ~= nil and cached_route_key == key and cached_route_age < 3 then
		return {ready=true, pending=false, points=cached_route}
	end

	local points = table.create(count)
	for point_index = 0, count - 1 do
		if point_index == 0 then
			points[1] = first
		elseif point_index == count - 1 then
			points[count] = last
		else
			points[point_index + 1] = read_route_point(point_index)
		end
	end
	cached_route, cached_route_key, cached_route_age = points, key, 0
	return {ready=true, pending=false, points=cached_route}
end

local provider = RouteProvider.new({read=read_route})
local snapshot = provider.get()
local player_position = nil
local player_in_vehicle = false
local poll_elapsed = ROUTE_POLL_SECONDS
local projection_elapsed = 0
local visual_elapsed = 0
local visual_interval = 0.025
local world_segments = {}
local reproject_world = nil
local log_elapsed = 0
local last_error = nil
local last_route_error = nil
local last_logged_revision = -1
local last_logged_status = nil
local projection_failures = 0
local visibility_mode = "predictive"
local ray_stats = {issued=0, blocked=0, clear=0, pending=0, invalid=0, errors=0, hidden=0, executed=0, measured=0, total_ms=0, max_ms=0, surface_hits=0, unknown=0, stale=0, confirmed_hidden=0, edge_reject=0, reused=0, age_expired=0, camera_expired=0}
local surface_cache = {}
local surface_age = 0
local surface_hits, surface_misses = 0, 0
local surface_min, surface_max = math.huge, -math.huge
local projected_segments = {}
local projection_generation = 0
local projected_at = nil
local hidden_reason = nil
local last_hud_error = nil

local function uptime_ms()
	if type(vise.stats) ~= "function" then return nil end
	local ok, stats = pcall(vise.stats)
	if ok and type(stats) == "table" and finite(stats.uptime_ms) then
		return stats.uptime_ms
	end
	return nil
end

local function visibility(reason)
	if reason == hidden_reason then return end
	hidden_reason = reason
	log(reason and ("line hidden: " .. reason) or "line visible: fresh route projection")
end
local build_projected_segments = nil

local function read_player_position()
	if not vise.native.available() then return nil end
	local ped = native("PLAYER::PLAYER_PED_ID", "->h")
	if not vise.native.handle_valid(ped) then return nil end
	local vehicle = native("PED::GET_VEHICLE_PED_IS_USING", "h,b->h", ped, false)
	local in_vehicle = vise.native.handle_valid(vehicle)
	local entity = in_vehicle and vehicle or ped
	local x, y, z = native("ENTITY::GET_ENTITY_COORDS", "h,b->v3", entity, true)
	if not finite(x) or not finite(y) or not finite(z) then return nil end
	return {x=x, y=y, z=z}, in_vehicle
end

local function update_route()
	local waypoint = native("MAP::IS_WAYPOINT_ACTIVE", "->b")
	if type(waypoint) ~= "boolean" then error("waypoint native returned a non-boolean") end
	provider.update(waypoint)
	snapshot = provider.get()
	if snapshot.status ~= "READY" then projected_segments, world_segments = {}, {} end
	if snapshot.error ~= last_route_error then
		last_route_error = snapshot.error
		if last_route_error then log("route backend error: " .. last_route_error)
		else log("route backend recovered") end
	end
	if snapshot.status ~= last_logged_status then
		last_logged_status = snapshot.status
		log("route status=" .. snapshot.status .. " waypoint=" .. tostring(waypoint))
	end
	if snapshot.revision ~= last_logged_revision then
		last_logged_revision = snapshot.revision
		if snapshot.status == "READY" then
			local first, last = snapshot.points[1], snapshot.points[#snapshot.points]
			log(string.format("slot=%d route points=%d revision=%d first=(%.2f,%.2f,%.2f) last=(%.2f,%.2f,%.2f)",
				SLOT, #snapshot.points, snapshot.revision, first.x, first.y, first.z, last.x, last.y, last.z))
		else
			log("route cache cleared; revision=" .. snapshot.revision)
		end
	end
end

local function gameplay_block()
	if not vise.native.available() then return "native bridge unavailable" end
	if native("MISC::_GET_PAUSE_STATE_FLAGS", "->b") == true then return "pause state" end
	if native("ANIMSCENE::_IS_CUTSCENE_PLAYING", "->b") == true then return "cutscene" end
	if native("CAMERA::IS_SCREEN_FADED_OUT", "->b") == true then return "screen faded out" end
	if native("CAMERA::IS_SCREEN_FADING_OUT", "->b") == true then return "screen fading out" end
	if native("CAMERA::IS_SCREEN_FADING_IN", "->b") == true then return "screen fading in" end
	if native("CAMERA::IS_GAMEPLAY_CAM_RENDERING", "->b") == false then return "gameplay camera inactive" end
	return nil
end

vise.on_tick(function(dt)
	local ok, reason = pcall(function()
		if save_at and (uptime_ms() or 0) >= save_at then
			local saved, result = pcall(vise.storage.set, "navigation_style_v1", settings)
			if not saved or result ~= true then log("navigation preferences could not be saved") end
			save_at = nil
		end
		local blocked = gameplay_block()
		if blocked then
			visibility(blocked)
			projected_segments, world_segments = {}, {}
			projected_at = nil
			poll_elapsed = ROUTE_POLL_SECONDS
			projection_elapsed = PROJECTION_INTERVAL
			return
		end
		if vise.input.is_down(17) then
			if vise.input.just_pressed("F10") then
				visual_interval = visual_interval == 0.05 and 0.025 or (visual_interval == 0.025 and 0.016 or 0.05)
				visual_elapsed = visual_interval
				log(string.format("projection interval target=%.0f ms", visual_interval*1000))
			end
			local next_mode = nil
			if vise.input.just_pressed("F6") then next_mode = "off"
			elseif vise.input.just_pressed("F7") then next_mode = "relaxed"
			elseif vise.input.just_pressed("F8") then next_mode = "coherent"
			elseif vise.input.just_pressed("F9") then next_mode = "predictive" end
			if next_mode and next_mode ~= visibility_mode then
				visibility_mode = next_mode
				for key in pairs(ray_stats) do ray_stats[key] = 0 end
				log_elapsed = 0
				projected_segments, world_segments = {}, {}
				projection_elapsed = PROJECTION_INTERVAL
				log("visibility comparison mode=" .. visibility_mode)
			end
		end
		player_position, player_in_vehicle = read_player_position()
		if not settings.enabled or (settings.vehicle_only and not player_in_vehicle) then
			projected_segments, world_segments = {}, {}
			projected_at = nil
			poll_elapsed = ROUTE_POLL_SECONDS
			projection_elapsed = PROJECTION_INTERVAL
			return
		end
		local step = finite(dt) and math.clamp(dt, 0, 1) or 0
		poll_elapsed += step
		if poll_elapsed >= ROUTE_POLL_SECONDS then
			poll_elapsed = poll_elapsed % ROUTE_POLL_SECONDS
			update_route()
		end
		projection_elapsed += step
		cached_route_age += step
		surface_age += step
		if surface_age >= 1 then
			table.clear(surface_cache)
			surface_age = 0
		end
		visual_elapsed += step
		local rebuilt = projection_elapsed >= PROJECTION_INTERVAL
		if rebuilt then
			projection_elapsed = projection_elapsed % PROJECTION_INTERVAL
			world_segments = build_projected_segments(snapshot, player_position, player_in_vehicle)
		end
		local patterned = settings.style == 2 or settings.style == 4
		local visual_step = patterned and math.max(visual_interval, 0.05) or visual_interval
		if rebuilt or visual_elapsed >= visual_step then
			visual_elapsed = 0
			projected_at = uptime_ms()
			projected_segments = reproject_world(world_segments)
			projection_generation += 1
		end
	end)
	if not ok then
		projected_segments, world_segments = {}, {}
		provider.update(false)
		snapshot = provider.get()
		if last_error ~= tostring(reason) then log(reason); last_error = tostring(reason) end
	elseif last_error then
		log("route sampling recovered")
		last_error = nil
	end
	log_elapsed += finite(dt) and math.clamp(dt,0,1) or 0
	if log_elapsed >= 5 then
		log_elapsed = 0
		log(string.format("route points=%d drawable segments=%d projection rejects=%d", #snapshot.points, #projected_segments, projection_failures))
		if surface_hits + surface_misses > 0 then
			local range = surface_hits > 0 and string.format("[%.2f, %.2f]", surface_min, surface_max) or "n/a"
			log(string.format("surface probes accepted=%d rejected=%d ground-minus-route Z=%s m", surface_hits, surface_misses, range))
		end
		surface_hits, surface_misses = 0, 0
		surface_min, surface_max = math.huge, -math.huge
		log(string.format("collision mode=%s attempts=%d executed=%d completed=%d blocked=%d clear=%d pending=%d invalid=%d errors=%d hidden segments=%d near-surface hits=%d measured=%d total=%.2f ms max=%.2f ms",
			visibility_mode,
			ray_stats.issued, ray_stats.executed, ray_stats.blocked + ray_stats.clear,
			ray_stats.blocked, ray_stats.clear, ray_stats.pending, ray_stats.invalid, ray_stats.errors,
			ray_stats.hidden, ray_stats.surface_hits, ray_stats.measured, ray_stats.total_ms, ray_stats.max_ms))
		log(string.format("visibility cache reused=%d unknown=%d age-expired=%d camera-expired=%d blocked=%d edge-reject=%d", ray_stats.reused, ray_stats.unknown, ray_stats.age_expired, ray_stats.camera_expired, ray_stats.confirmed_hidden, ray_stats.edge_reject))
		for key in pairs(ray_stats) do ray_stats[key] = 0 end
		projection_failures = 0
	end
end)

local function closest_route_start(points, position)
	local best_index, best_t, best_distance = 1, 0, math.huge
	for i = 1, #points - 1 do
		local a, b = points[i], points[i + 1]
		local dx, dy, dz = b.x-a.x, b.y-a.y, b.z-a.z
		local length2 = dx*dx + dy*dy + dz*dz
		if length2 > 1e-6 then
			local t = math.clamp(((position.x-a.x)*dx + (position.y-a.y)*dy + (position.z-a.z)*dz) / length2, 0, 1)
			local qx, qy, qz = a.x+dx*t, a.y+dy*t, a.z+dz*t
			local ex, ey, ez = qx-position.x, qy-position.y, qz-position.z
			local d2 = ex*ex + ey*ey + ez*ez
			if d2 < best_distance then best_index, best_t, best_distance = i, t, d2 end
		end
	end
	return best_index, best_t
end

local function route_window(points, position, in_vehicle)
	if #points < 2 or position == nil then return {} end
	local index, t = closest_route_start(points, position)
	local a, b = points[index], points[index + 1]
	local start = {x=a.x+(b.x-a.x)*t, y=a.y+(b.y-a.y)*t, z=a.z+(b.z-a.z)*t}
	local skip = in_vehicle and 9.0 or 1.5
	local out, walked, trimmed = {}, 0, 0
	local prev = start
	local function append_forward(p)
		local dx, dy, dz = p.x-prev.x, p.y-prev.y, p.z-prev.z
		local length = math.sqrt(dx*dx + dy*dy + dz*dz)
		if length <= 1e-4 then return end
		if skip >= length then
			skip -= length
			trimmed += length
			prev = p
			return
		end
		if skip > 0 then
			local k = skip / length
			prev = {x=prev.x+dx*k, y=prev.y+dy*k, z=prev.z+dz*k}
			length -= skip
			trimmed += skip
			dx, dy, dz = p.x-prev.x, p.y-prev.y, p.z-prev.z
			skip = 0
		end
		if #out == 0 then out[1] = prev end
		if walked + length > settings.distance then
			local k = (settings.distance-walked) / length
			out[#out + 1] = {x=prev.x+dx*k, y=prev.y+dy*k, z=prev.z+dz*k}
			walked = settings.distance
		else
			out[#out + 1] = p
			walked += length
			prev = p
		end
	end
	append_forward(b)
	for i = index + 2, #points do
		append_forward(points[i])
		if walked >= settings.distance then break end
	end
	local remaining = (1-t)*math.sqrt((b.x-a.x)^2+(b.y-a.y)^2+(b.z-a.z)^2)
	for i = index+2, #points do
		local a, b = points[i-1], points[i]
		remaining += math.sqrt((b.x-a.x)^2+(b.y-a.y)^2+(b.z-a.z)^2)
	end
	return out, trimmed-remaining
end

local ground_buffer, normal_buffer = buffer.create(4), buffer.create(16)
local function surface_z(point)
	local key = string.format("%.1f|%.1f|%.1f", point.x, point.y, point.z)
	local cached = surface_cache[key]
	if cached ~= nil then return cached or point.z end

	local hit = native("MISC::GET_GROUND_Z_AND_NORMAL_FOR_3D_COORD",
		"v3,buf,buf->b", point.x, point.y, point.z + 2, ground_buffer, normal_buffer)
	local ground = buffer.readf32(ground_buffer, 0)
	local delta = ground - point.z
	if hit == true and finite(ground) and math.abs(delta) < 3 then
		surface_cache[key] = ground
		surface_hits += 1
		surface_min = math.min(surface_min, delta)
		surface_max = math.max(surface_max, delta)
		return ground
	end

	surface_cache[key] = false
	surface_misses += 1
	return point.z
end

local ray_hit, ray_coords, ray_normal, ray_entity =
	buffer.create(4), buffer.create(16), buffer.create(16), buffer.create(16)
local null_handle = string.rep(string.char(0), 16)
local last_ray_error = nil

local ray_attempt_epoch = {}
local ray_cache = {}
local ray_epoch = 0
local previous_camera = nil

local function camera_deadline(entry, cx,cy,cz, vx,vy,vz)
	local dx,dy,dz = cx-entry.x,cy-entry.y,cz-entry.z
	local remaining = 4 - (dx*dx+dy*dy+dz*dz)
	if remaining <= 0 then return 0 end
	local velocity2 = vx*vx+vy*vy+vz*vz
	if velocity2 < 1e-6 then return math.huge end
	local dot = dx*vx+dy*vy+dz*vz
	return (-dot + math.sqrt(dot*dot + velocity2*remaining))/velocity2
end


local function collision_clear(cx, cy, cz, point, z)
	local dx, dy, dz = point.x-cx, point.y-cy, z-cz
	local length = math.sqrt(dx*dx + dy*dy + dz*dz)
	if length <= 0.12 then return "clear" end
	-- Stop short along the sight line so the destination surface is not its own blocker.
	local t = 1 - 0.12 / length
	local shape = native("SHAPETEST::START_EXPENSIVE_SYNCHRONOUS_SHAPE_TEST_LOS_PROBE",
		"v3,v3,i32,h,i32->i32", cx, cy, cz, cx+dx*t, cy+dy*t, cz+dz*t, -1, null_handle, 4)
	if type(shape) ~= "number" or shape <= 0 then return "invalid" end
	ray_stats.executed += 1
	local status = native("SHAPETEST::GET_SHAPE_TEST_RESULT",
		"i32,buf,buf,buf,buf,b->u32", shape, ray_hit, ray_coords, ray_normal, ray_entity, false)
	if status == 1 then return "pending" end
	if status ~= 2 then return "invalid" end
	if buffer.readi32(ray_hit, 0) == 0 then return "clear" end
	local hx = buffer.readf32(ray_coords, 0)-point.x
	local hy = buffer.readf32(ray_coords, 4)-point.y
	local hz = buffer.readf32(ray_coords, 8)-z
	local up = buffer.readf32(ray_normal, 8)
	local static = buffer.readu32(ray_entity, 0) == 0 and buffer.readu32(ray_entity, 4) == 0
		and buffer.readu32(ray_entity, 8) == 0 and buffer.readu32(ray_entity, 12) == 0
	if static and hx*hx+hy*hy+hz*hz <= 0.30*0.30 and math.abs(hz) <= 0.12 and up >= 0.75 then
		ray_stats.surface_hits += 1
		return "clear"
	end
	return "blocked"
end

local bx, by = buffer.create(8), buffer.create(8)
local function project(point, z, output)
	buffer.writef32(bx, 0, 0/0)
	buffer.writef32(by, 0, 0/0)
	local visible = native("GRAPHICS::GET_SCREEN_COORD_FROM_WORLD_COORD",
		"v3,buf,buf->b", point.x, point.y, z, bx, by)
	if visible ~= true then projection_failures += 1; return nil end
	local x, y = buffer.readf32(bx, 0), buffer.readf32(by, 0)
	if not finite(x) or not finite(y) or x < 0 or x > 1 or y < 0 or y > 1 then
		projection_failures += 1
		return nil
	end
	output = output or {}
	output.x, output.y = x, y
	return output
end

build_projected_segments = function(route_snapshot, position, in_vehicle)
	if route_snapshot.status ~= "READY" or position == nil then return {} end
	local points, phase_origin = route_window(route_snapshot.points, position, in_vehicle)
	local segments, previous = {}, nil
	local cx, cy, cz = native("CAMERA::GET_FINAL_RENDERED_CAM_COORD", "->v3")
	if not finite(cx) or not finite(cy) or not finite(cz) then return {} end
	ray_epoch += 1
	local vx,vy,vz = 0,0,0
	if previous_camera and previous_camera.epoch == ray_epoch-1 then
		vx,vy,vz = cx-previous_camera.x,cy-previous_camera.y,cz-previous_camera.z
	end
	previous_camera = {x=cx,y=cy,z=cz,epoch=ray_epoch}
	local urgent = 0
	if ray_epoch % 12 == 0 then
		for key, epoch in pairs(ray_attempt_epoch) do
			if ray_epoch - epoch > 24 then ray_attempt_epoch[key] = nil end
		end
		for key, entry in pairs(ray_cache) do
			if ray_epoch - entry.epoch > 24 then ray_cache[key] = nil end
		end
	end
	local samples, ranked = {}, {}
	local previous_candidate = false
	local previous_clear = false
	local function add(point, tx, ty, distance)
		local z = surface_z(point)
		local screen = project(point, z)
		local item = {point=point,z=z,screen=screen,tx=tx,ty=ty,distance=distance}
		samples[#samples+1] = item
		if screen then
			item.key = string.format("%d|%d|%d", math.round(point.x*2), math.round(point.y*2), math.round(z*2))
			item.deadline = (ray_attempt_epoch[item.key] or -100) + (distance < 16 and 2 or 6)
			if visibility_mode == "predictive" then
				local entry = ray_cache[item.key]
				if entry then
					local until_invalid = camera_deadline(entry,cx,cy,cz,vx,vy,vz)
					item.deadline = math.min(item.deadline, entry.epoch + (distance < 16 and 4 or 12),
						ray_epoch + until_invalid)
					if until_invalid <= 1 then urgent += 1 end
				end
			end
			ranked[#ranked+1] = item
		end
	end

	local function refresh(item)
		local point, z, key = item.point, item.z, item.key
		ray_attempt_epoch[key] = ray_epoch
				ray_stats.issued += 1
				local started = uptime_ms()
				local ok, result = pcall(collision_clear, cx, cy, cz, point, z)
				local finished = started and uptime_ms()
				if finished then
					local elapsed = math.max(0, finished - started)
					ray_stats.measured += 1
					ray_stats.total_ms += elapsed
					ray_stats.max_ms = math.max(ray_stats.max_ms, elapsed)
				end
				if ok then
					ray_stats[result] += 1
					if result == "blocked" or result == "clear" then
						ray_cache[key] = {blocked=result == "blocked", epoch=ray_epoch, x=cx, y=cy, z=cz}
					end
				else
					ray_stats.errors += 1
					if result ~= last_ray_error then
						last_ray_error = result
						log("collision query error: " .. tostring(result))
					end
				end
	end

	local function emit(item)
		local point, z, screen = item.point, item.z, item.screen
		local tx, ty, distance = item.tx, item.ty, item.distance
		local candidate = screen ~= nil
		local clear = candidate and visibility_mode == "off"
		if screen and not clear then
			local key = item.key
			local entry = ray_cache[key]
			if not entry then
				ray_stats.unknown += 1
			else
				local dx, dy, dz = cx-entry.x, cy-entry.y, cz-entry.z
				local camera_delta2 = dx*dx + dy*dy + dz*dz
				local age_limit = visibility_mode == "relaxed" and 24 or (distance < 16 and 4 or 12)
				if camera_delta2 > 4 then
					ray_stats.camera_expired += 1
					ray_stats.stale += 1
				elseif ray_epoch - entry.epoch > age_limit then
					ray_stats.age_expired += 1
					ray_stats.stale += 1
				elseif entry.blocked then
					ray_stats.confirmed_hidden += 1
				else
					clear = true
					if entry.epoch < ray_epoch then ray_stats.reused += 1 end
				end
			end
		end
		if previous_candidate and candidate and not (previous_clear and clear) then
			ray_stats.hidden += 1
		end
		previous_candidate, previous_clear = candidate, clear
		if not clear then screen = nil end
		local section = nil
		local length = math.sqrt(tx*tx + ty*ty)
		if screen and length > 0.001 then
			local half = settings.width * (settings.style == 3 and 0.16 or 0.5)
			local dx, dy = -ty*half/length, tx*half/length
			local t = settings.fade > 0 and math.clamp(1-(settings.distance-distance)/settings.fade,0,1) or 0
			section = {left={x=point.x+dx,y=point.y+dy},right={x=point.x-dx,y=point.y-dy},
				z=z,alpha=1-t*t*(3-2*t),phase=phase_origin+distance}
		end
		if previous and section then
			segments[#segments + 1] = {previous, section}
		end
		previous = section
	end
	local distance = 0
	for i, point in ipairs(points) do
		local a = points[i - 1]
		if a then
			local dx, dy, dz = point.x-a.x, point.y-a.y, point.z-a.z
			local length = math.sqrt(dx*dx + dy*dy + dz*dz)
			if length > 0.001 then
				-- Anchor samples to a world-space grid along this segment.
				-- Progress trimming can move the start without shifting every sample.
				local phase = (a.x*dx+a.y*dy+a.z*dz)/length
				local fine = 1 - phase % 1
				local coarse = 4 - phase % 4
				while fine < length - 1e-4 and distance+fine <= NEAR_SURFACE_DISTANCE do
					local t = fine/length
					add({x=a.x+dx*t,y=a.y+dy*t,z=a.z+dz*t}, dx, dy, distance+fine)
					fine += 1
				end
				while coarse < length - 1e-4 do
					if distance+coarse > NEAR_SURFACE_DISTANCE then
						local t = coarse/length
						add({x=a.x+dx*t,y=a.y+dy*t,z=a.z+dz*t}, dx, dy, distance+coarse)
					end
					coarse += 4
				end
			end
			distance += length
		end
		local before, after = points[i-1] or point, points[i+1] or point
		add(point, after.x-before.x, after.y-before.y, distance)
	end
	if visibility_mode ~= "off" then
		table.sort(ranked, function(a, b)
			if a.deadline == b.deadline then return a.distance < b.distance end
			return a.deadline < b.deadline
		end)
		local queried = {}
		local used = 0
		local budget = visibility_mode == "predictive" and math.clamp(urgent,20,32) or 20
		for _, item in ipairs(ranked) do
			if not queried[item.key] then
				refresh(item)
				queried[item.key] = true
				used += 1
				if used == budget then break end
			end
		end
	end
	-- One coherent publication per tick. A newly blocked sample takes effect immediately.
	for _, item in ipairs(samples) do emit(item) end
	if settings.style == 2 or settings.style == 4 then
		local styled = {}
		local period = settings.spacing
		local size = settings.style == 2 and settings.arrow_size or period*0.60
		local function cross_section(a,b,t,lo,hi)
			local function side(u)
				local ax, ay = a.left.x+(a.right.x-a.left.x)*u, a.left.y+(a.right.y-a.left.y)*u
				local bx, by = b.left.x+(b.right.x-b.left.x)*u, b.left.y+(b.right.y-b.left.y)*u
				return {x=ax+(bx-ax)*t,y=ay+(by-ay)*t}
			end
			return {left=side(lo),right=side(hi),z=a.z+(b.z-a.z)*t,alpha=a.alpha+(b.alpha-a.alpha)*t}
		end
		for _, pair in ipairs(segments) do
			local a,b = pair[1],pair[2]
			local length = b.phase-a.phase
			if length > 1e-4 then
				for n = math.floor(a.phase/period),math.floor(b.phase/period) do
					local start = n*period
					local lo,hi = math.max(a.phase,start),math.min(b.phase,start+size)
					if hi > lo then
						local x,y = (lo-a.phase)/length,(hi-a.phase)/length
						if settings.style == 4 then
							styled[#styled+1] = {cross_section(a,b,x,0,1),cross_section(a,b,y,0,1)}
						else
							local u,v = (lo-start)/size,(hi-start)/size
							styled[#styled+1] = {cross_section(a,b,x,0.42*u,0.42*u+0.10),
								cross_section(a,b,y,0.42*v,0.42*v+0.10)}
							styled[#styled+1] = {cross_section(a,b,x,0.90-0.42*u,1-0.42*u),
								cross_section(a,b,y,0.90-0.42*v,1-0.42*v)}
						end
					end
				end
			end
		end
		return styled
	end
	return segments
end

local function report_metric(name, samples, value)
	samples[#samples+1] = value
	local n = #samples
	if n < 120 then return end
	local total = 0
	for _, v in ipairs(samples) do total += v end
	table.sort(samples)
	log(string.format("%s avg=%.2f p95=%.2f p99=%.2f ms target=%.0f ms", name,
		total/n, samples[math.ceil(n*0.95)], samples[math.ceil(n*0.99)], visual_interval*1000))
	table.clear(samples)
end

local projection_cpu = {}
-- Keep the HUD upload identity distinct while reusing projection storage.
local projection_buffers = {{}, {}}
local projection_pools = {{}, {}}
local projection_buffer_index = 1
reproject_world = function(world)
	projection_buffer_index = 3 - projection_buffer_index
	local result = projection_buffers[projection_buffer_index]
	local pool = projection_pools[projection_buffer_index]
	table.clear(result)
	for _, pair in ipairs(world) do
		local index = #result + 1
		local screen = pool[index]
		if not screen then
			screen = {{left={},right={}}, {left={},right={}}}
			pool[index] = screen
		end
		local visible = true
		for side = 1, 2 do
			local section, target = pair[side], screen[side]
			if not project(section.left, section.z, target.left)
				or not project(section.right, section.z, target.right) then
				ray_stats.edge_reject += 1
				visible = false
				break
			end
			target.alpha = section.alpha
		end
		if visible then result[index] = screen end
	end
	local finished = projected_at and uptime_ms()
	if finished and #world > 0 then report_metric("projection CPU", projection_cpu, finished-projected_at) end
	return result
end

local projection_ages, upload_cpu = {}, {}
-- Rasterize projected world-space triangles into the documented VISE RGBA canvas.
local canvas_width, canvas_height = 768, 432
local pixels = buffer.create(canvas_width * canvas_height * 4)
local canvas = nil
local uploaded_segments = nil
local last_hud_ms = nil
local hud_intervals = {}
local canvas_cpu = {}
local hud_interval_sum = 0

local function record_hud_interval(now)
	if not now then return end
	if last_hud_ms then
		local elapsed = now - last_hud_ms
		if elapsed > 0 then
			hud_intervals[#hud_intervals+1] = elapsed
			hud_interval_sum += elapsed
		end
	end
	last_hud_ms = now
	if #hud_intervals >= 300 then
		table.sort(hud_intervals)
		local n = #hud_intervals
		log(string.format("HUD callback interval samples=%d avg=%.2f p95=%.2f p99=%.2f ms",
			n, hud_interval_sum/n, hud_intervals[math.ceil(n*0.95)], hud_intervals[math.ceil(n*0.99)]))
		table.clear(hud_intervals)
		hud_interval_sum = 0
	end
end

local function edge_x(x0,y0,x1,y1,y)
	if (y0 <= y and y < y1) or (y1 <= y and y < y0) then
		return x0+(x1-x0)*(y-y0)/(y1-y0)
	end
	return nil
end

local function triangle(a, b, c, aa, ab, ac)
	local ax, ay = a.x*canvas_width, a.y*canvas_height
	local bx, by = b.x*canvas_width, b.y*canvas_height
	local cx, cy = c.x*canvas_width, c.y*canvas_height
	local area = (bx-ax)*(cy-ay)-(by-ay)*(cx-ax)
	if math.abs(area) < 1e-5 then return end
	local alpha_x = ((ab-aa)*(cy-ay)-(ac-aa)*(by-ay))/area
	local alpha_y = ((ac-aa)*(bx-ax)-(ab-aa)*(cx-ax))/area
	local first_y = math.max(0, math.ceil(math.min(ay,by,cy)-0.5))
	local last_y = math.min(canvas_height-1, math.ceil(math.max(ay,by,cy)-0.5)-1)
	for y = first_y, last_y do
		local py = y+0.5
		local x0 = edge_x(ax,ay,bx,by,py)
		local x1 = edge_x(bx,by,cx,cy,py)
		local x2 = edge_x(cx,cy,ax,ay,py)
		if x0 == nil then x0,x1 = x1,x2 elseif x1 == nil then x1=x2 end
		if x0 ~= nil and x1 ~= nil then
			local left = math.max(0, math.ceil(math.min(x0,x1)-0.5))
			local right = math.min(canvas_width, math.ceil(math.max(x0,x1)-0.5))
			local width = right-left
			if width > 0 then
				local alpha = math.round(255*math.clamp(aa+alpha_x*((left+right)*0.5-ax)+alpha_y*(py-ay),0,1))
				local offset = (y*canvas_width+left)*4
				buffer.writeu32(pixels, offset, 16777215+alpha*16777216)
				local written = 1
				while written < width do
					local count = math.min(written,width-written)
					buffer.copy(pixels,offset+written*4,pixels,offset,count*4)
					written += count
				end
			end
		end
	end
end
vise.ui.on_hud(function()
	local ok, reason = pcall(function()
		local now = uptime_ms()
		record_hud_interval(now)
		if #projected_segments == 0 then return end
		if now and projected_at then report_metric("projection age at HUD", projection_ages, now-projected_at) end
		if now and projected_at and now - projected_at > 250 then
			visibility("projection older than 250 ms")
			projected_segments = {}
			return
		end
		local width, height = vise.ui.viewport_size()
		if width <= 0 or height <= 0 then return end
		if canvas == nil then canvas = assert(vise.ui.canvas_create(canvas_width, canvas_height), "ribbon canvas unavailable") end
		if uploaded_segments ~= projection_generation then
			local started = uptime_ms()
			buffer.fill(pixels, 0, 0)
			for _, segment in ipairs(projected_segments) do
				local a, b = segment[1], segment[2]
				triangle(a.left, a.right, b.left, a.alpha, a.alpha, b.alpha)
				triangle(a.right, b.right, b.left, a.alpha, b.alpha, b.alpha)
			end
			local upload_started = uptime_ms()
			if started and upload_started then report_metric("canvas raster CPU", canvas_cpu, upload_started-started) end
			assert(vise.ui.canvas_update(canvas, pixels), "ribbon canvas update failed")
			local upload_finished = upload_started and uptime_ms()
			if upload_finished then report_metric("canvas upload CPU", upload_cpu, upload_finished-upload_started) end
			uploaded_segments = projection_generation
		end
		local intensity = settings.brightness
		if settings.outline then
			for _, offset in ipairs({{-1,0},{1,0},{0,-1},{0,1}}) do
				vise.ui.canvas_draw(canvas, offset[1], offset[2], width, height, 0,0,0,settings.opacity*0.5)
			end
		end
		assert(vise.ui.canvas_draw(canvas, 0, 0, width, height, math.min(1,settings.red*intensity),
			math.min(1,settings.green*intensity),math.min(1,settings.blue*intensity),settings.opacity), "ribbon canvas draw failed")
		visibility(nil)
	end)
	if not ok then
		if last_hud_error ~= tostring(reason) then log("ribbon HUD error: " .. tostring(reason)) end
		last_hud_error = tostring(reason)
		if canvas then pcall(vise.ui.canvas_destroy, canvas) end
		canvas, uploaded_segments = nil, nil
	else
		if last_hud_error then log("ribbon HUD recovered") end
		last_hud_error = nil
	end
end)

local styles = {"Faixa continua", "Setas Motorsport", "Minimalista", "Segmentado"}

-- VISE Menu extension bridge supports actions and toggles.
local bridge = require("menu_bridge").new()
local page = bridge:add_menu("gps3d_navigation", "GPS 3D Navigation", "Estilo e aparencia da rota")
local function save()
	save_at = (uptime_ms() or 0) + 300
end
local palette = {
	{"Ciano", defaults.red, defaults.green, defaults.blue},
	{"Azul", 0.15, 0.45, 1}, {"Roxo", 0.58, 0.25, 1},
	{"Rosa", 1, 0.28, 0.65}, {"Magenta", 1, 0.15, 1},
	{"Vermelho", 1, 0.15, 0.12}, {"Laranja", 1, 0.46, 0.08},
	{"Amarelo", 1, 0.9, 0.12}, {"Lima", 0.65, 1, 0.16},
	{"Verde", 0.14, 0.9, 0.28}, {"Turquesa", 0.08, 0.85, 0.65},
	{"Branco", 1, 1, 1},
}
local function selected_color()
	for index, color in ipairs(palette) do
		if math.abs(settings.red - color[2]) < 0.00001
			and math.abs(settings.green - color[3]) < 0.00001
			and math.abs(settings.blue - color[4]) < 0.00001 then
			return index, color[1]
		end
	end
	return nil, "Personalizada"
end
page:add_toggle("enabled", "Ativar GPS 3D", "", settings.enabled, function(value)
	settings.enabled = value
	save()
end)
for index, name in ipairs(styles) do
	page:add_action("style_" .. index, name, "Selecionar estilo", function()
		settings.style = index
		save()
	end)
end
page:add_action("style", "Proximo estilo", "Alternar estilo", function()
	settings.style = settings.style % #styles + 1
	save()
end)
for _, option in ipairs({{"vehicle_only","Somente no veiculo"},{"outline","Contorno"}}) do
	local key, label = option[1], option[2]
	page:add_toggle(key, label, "", settings[key], function(value)
		settings[key] = value
		save()
	end)
end
local function cycle_color(direction)
	local index = selected_color() or (direction > 0 and 0 or 1)
	local color = palette[(index - 1 + direction) % #palette + 1]
	settings.red, settings.green, settings.blue = color[2], color[3], color[4]
	save()
end
page:add_action("color_previous", "< Cor anterior", "Voltar na paleta", function()
	cycle_color(-1)
end)
page:add_action("color_next", "Cor seguinte >", "Avancar na paleta", function()
	cycle_color(1)
end)
local adjustments = {
	{"width","Largura (m)",0.1}, {"arrow_size","Setas (m)",0.2}, {"spacing","Espacamento (m)",1},
	{"distance","Alcance (m)",10}, {"fade","Fade (m)",5},
	{"opacity","Opacidade",0.1},
	{"brightness","Intensidade",0.1},
}
for _, option in ipairs(adjustments) do
	local key, label, step = option[1], option[2], option[3]
	for _, direction in ipairs({-1,1}) do
		page:add_action(key .. direction, label .. (direction < 0 and " -" or " +"), "", function()
			local range = limits[key]
			settings[key] = math.clamp(settings[key] + direction * step, range[1], range[2])
			save()
		end)
	end
end
page:add_action("reset", "Restaurar padroes", "", function()
	for _, key in ipairs({"enabled", "vehicle_only", "outline"}) do
		page:set_toggle(key, defaults[key])
	end
	settings = table.clone(defaults)
	save()
end)
local next_menu_poll = 0
local menu_ready = false
local read_ok, last_menu_command = pcall(vise.menu.poll_cmd)
if not read_ok then last_menu_command = nil end
vise.on_tick(function()
	local now = uptime_ms() or 0
	if now < next_menu_poll then return end
	next_menu_poll = now + 125
	local ok, synced = pcall(function()
		local raw = vise.menu.poll_cmd()
		local command
		if raw and raw ~= last_menu_command then
			last_menu_command = raw
			command = bridge:dispatch_command_json(raw)
		end
		if command and command.menu_id == "gps3d_navigation" then
			local _, name = selected_color()
			log(string.format("menu action=%s style=%s color=%s", command.item_id, styles[settings.style], name))
		end
		return bridge:sync()
	end)
	if ok and synced and not menu_ready then
		menu_ready = true
		log("GPS 3D Navigation registered in Extensions & Custom Menus")
	end
end)
log("loaded; revision ribbon-7-memory2")