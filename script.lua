-- Pull in global Aseprite variables/classes to disable LSP warnings in one place.
---@diagnostic disable: undefined-global
local app = app
local Uuid = Uuid
local Dialog = Dialog
local Rectangle = Rectangle
local Sprite = Sprite
local AniDir = AniDir
---@diagnostic enable: undefined-global

-- Aseprite requires the key to be in "publisher/extension-name" format.
-- See: https://aseprite.org/api/properties#extension-defined-properties
--
-- If you forked this repository, make sure to edit package.json
-- and this string to be your name or alias.
local PLUGIN_PROPS_KEY = "Splazhy/multi-export"

local PLUGIN_DEFAULTS = {
	new_item_dialog_size = { width = 600, height = 440 },
	max_output_file_preview_length = 50,
}

local state = {
	plugin = nil,
	undo = {
		sprite = nil,
		entries = {},
		pointer = 0,
	},
	cache = {
		layers = nil,
		frames = nil,
		dirty = true,
	},
	-- HACK: This will get increment when the code need to refresh the dialog.
	-- Refreshing is done by closing and reopening the dialog.
	-- By incrementing the counter before closing, it will let the dialog know
	-- that this open call is a refresh and not invoked by user.
	--
	-- Used to detect when to write `props.cache`.
	dialog_refresh_counter = 0,
}

-- Forward declarations
local refresh_dialog
local show_export_multiple_dialog
local show_export_item_dialog

-- Argument can be sprite, layer, cel, slice, tag, tileset, tile.
local function get_props(object)
	assert(object ~= nil)
	return object.properties(PLUGIN_PROPS_KEY)
end

local function get_prefs()
	assert(state.plugin ~= nil)
	return state.plugin.preferences
end

-- ("MyString", 6) -> "...ing"
local function truncate_front(str, max_len)
	if #str > max_len then
		return "..." .. str:sub(-(max_len - 3))
	end
	return str
end

local function rtrim(s)
	return (s:gsub("%s+$", ""))
end

local ExportItem = {
	output_file = "Unnamed.aseprite",
	resize = 100,
	area = "Canvas",
	layers = "Visible layers",
	frames = "All frames",
	animation_direction = "Forward",
	export_for_twitter = false,
	ignore_empty_frames = false,
}
ExportItem.mt = {
	__index = ExportItem,
	__tostring = function(self)
		return string.format(
			"%d%% · %s · %s · %s · %s",
			self.resize,
			self.area,
			rtrim(self.layers),
			rtrim(self.frames),
			self.animation_direction
		)
	end,
}

function ExportItem.new(props)
	local instance = {}
	setmetatable(instance, ExportItem.mt)
	for k, v in pairs(props) do
		instance[k] = v
	end
	return instance
end

function ExportItem:is_valid(sprite)
	assert(sprite ~= nil)

	local no_need_to_check_layers = self.layers == "Visible layers" or self.layers == "Selected layers"
	local no_need_to_check_frames = self.frames == "All frames" or self.frames == "Selected frames"

	if no_need_to_check_layers and no_need_to_check_frames then
		return true
	end

	local props = get_props(sprite)
	local new = state.cache
	local old = props.cache

	local function is_stale(field, name)
		if new[field][name] == nil then
			return true
		end
		if new.dirty and old ~= nil and old[field] ~= nil and old[field][name] ~= new[field][name] then
			return true
		end
		return false
	end

	local reasons = {}

	if not no_need_to_check_frames and is_stale("frames", self.frames) then
		table.insert(reasons, "tag")
	end

	if not no_need_to_check_layers and is_stale("layers", self.layers) then
		table.insert(reasons, "layer")
	end

	if #reasons > 0 then
		return false, "Invalid " .. table.concat(reasons, " and ")
	end

	return true
end

function ExportItem:export(sprite)
	if not self:is_valid(sprite) then
		return
	end

	-- Original selection before switching active Sprite to tmp_sprite
	local user_area_selection = app.sprite.selection
	local user_selected_frames = app.range.frames
	local user_selected_layers = app.range.layers

	local tmp_sprite = Sprite(sprite) -- This opens a new sprite tab
	app.sprite = tmp_sprite

	-- Area
	-- If Area option is "Selection" but user didn't select anything (isEmpty == true),
	-- Aseprite defaults to the whole canvas anyway.
	if self.area == "Canvas" or user_area_selection.isEmpty then
		tmp_sprite.selection:selectAll()
	else
		tmp_sprite.selection:add(user_area_selection)
	end
	assert(not tmp_sprite.selection.isEmpty)
	tmp_sprite:crop(tmp_sprite.selection.bounds)

	-- Resize
	-- We resize after cropping so we don't have to calculate
	-- scaled selection if we do the other way around.
	app.command.spriteSize({
		ui = false,
		scale = self.resize / 100,
	})

	-- Layers
	-- Selected layers will be turn visible if they were invisible.
	-- Child layers' visibility stay the same.
	--
	-- If a group layer is selected but child layer(s) of that group is/are also selected,
	-- then child layer(s) take precedence and discard unselected child layers even if they're visible.
	--
	-- Background and Tilemap layers are normal layers.
	if self.layers == "Visible layers" then
		-- Do nothing
	elseif self.layers == "Selected layers" then
		-- TODO: From user_selected_layers, find non-parent and non-child layers and make them invisible (or delete them)
	else
		local selected_uuid = state.cache.layers[self.layers]
		local selected_layer = nil
		for _, layer in ipairs(sprite.layers) do
			if get_props(layer).uuid == selected_uuid then
				selected_layer = layer
				break
			end
		end
		-- TODO: From selected_layer, find non-parent and non-child layers and make them invisible (or delete them)
		assert(selected_layer ~= nil)
	end

	-- Animation Direction
	local ANI_DIR_FROM_STRING = {
		["Forward"] = AniDir.FORWARD,
		["Backward"] = AniDir.BACKWARD,
		["Ping-pong"] = AniDir.PING_PONG,
		["Ping-pong Reverse"] = AniDir.PING_PONG_REVERSE,
	}
	local ani_dir = ANI_DIR_FROM_STRING[self.animation_direction]

	-- Frames
	local from_frame, to_frame = sprite.frames[1], sprite.frames[#sprite.frames] -- All frames
	if self.frames == "All frames" then
		-- Values are already set above, do nothing.
	elseif self.frames == "Selected frames" then
		-- FIXME: User can actually select a non-contiguous range of frames.
		-- But we assumed that user select a contiguous one.
		-- Idea: put saveFileCopyAs in a loop where i is frameNumber.
		from_frame = user_selected_frames[1]
		to_frame = user_selected_frames[#user_selected_frames]
	else
		local selected_uuid = state.cache.frames[self.frames]
		local selected_tag = nil
		for _, tag in ipairs(sprite.tags) do
			if get_props(tag).uuid == selected_uuid then
				selected_tag = tag
				break
			end
		end
		assert(selected_tag ~= nil)
		from_frame = selected_tag.fromFrame
		to_frame = selected_tag.toFrame
	end

	-- Export for Twitter
	if self.export_for_twitter then
		to_frame.duration = to_frame.duration / 4
	end

	app.command.saveFileCopyAs({
		ui = true,
		filename = self.output_file,
		aniDir = ani_dir,
		-- Yeah, way to go Lua. "Let's use 1 as first index, it's human-friendly".
		-- Now we have to suffer with your bad design decision.
		-- Aseprite `fromFrame`, `toFrame` is 0-indexed unlike Lua.
		fromFrame = from_frame.frameNumber - 1,
		toFrame = to_frame.frameNumber - 1,
		-- Ignore empty frames
		ignoreEmpty = self.ignore_empty_frames,
	})

	tmp_sprite:close()
end

local function cache_equals(new, old)
	assert(new ~= nil)
	if old == nil then
		return false
	end

	local fields = { "layers", "frames" }
	for _, field in ipairs(fields) do
		assert(new[field] ~= nil)
		local old_field = old[field]
		if not old_field then
			return false
		end
		for k, v in pairs(new[field]) do
			if old_field[k] ~= v then
				return false
			end
		end
		-- ensure old has no extra keys
		for k in pairs(old_field) do
			if new[field][k] == nil then
				return false
			end
		end
	end

	return true
end

-- This recursively get all layers in depth-first order.
-- Returns a table with { layer=Layer, path=string } fields where path is
-- in "Parent > Child > Grandchild" format, like in Aseprite Export menu.
local function get_all_layers_and_its_path_and_insert_uuids_to_properties(sprite)
	assert(sprite ~= nil)

	local layers = {}
	local layers_with_no_uuid = {}

	local function insert_self_and_children_layers(layer, parent_path)
		local layer_props = get_props(layer)
		if layer_props.uuid == nil then
			-- NOTE: Aseprite's Layer object has `uuid` field, but that field
			-- changes every time you open the project, which is not ideal.
			app.transaction("Multi Export: Insert UUID to '" .. layer.name .. "' layer", function()
				layer_props.uuid = tostring(Uuid())
				table.insert(layers_with_no_uuid, layer.name)
			end)
		end
		local layer_path = parent_path == "" and layer.name or parent_path .. " > " .. layer.name
		if not layer.isGroup then
			table.insert(layers, 1, { layer = layer, path = layer_path })
			return
		end
		for _, child_layer in ipairs(layer.layers) do
			insert_self_and_children_layers(child_layer, layer_path)
		end
		table.insert(layers, 1, { layer = layer, path = layer_path })
	end

	for _, layer in ipairs(sprite.layers) do
		insert_self_and_children_layers(layer, "")
	end

	return layers, layers_with_no_uuid
end

local function get_all_tags_and_insert_uuids_to_properties(sprite)
	assert(sprite ~= nil)

	local tags = {}
	local tags_with_no_uuid = {}
	for _, tag in ipairs(sprite.tags) do
		local tag_props = get_props(tag)
		if tag_props.uuid == nil then
			-- Generate a random UUID for each tags
			-- (stored as strings because Aseprite props don't support 16-byte UUID object)
			app.transaction("Multi Export: Insert UUID to '" .. tag.name .. "' tag", function()
				tag_props.uuid = tostring(Uuid())
				table.insert(tags_with_no_uuid, tag.name)
			end)
		end
		table.insert(tags, tag)
	end

	return tags, tags_with_no_uuid
end

local function export_all(sprite)
	assert(sprite ~= nil)

	local props = get_props(sprite)
	for _, item in ipairs(props.export_items) do
		-- `item` doesn't have metatable of ExportItem set.
		ExportItem.new(item):export(sprite)
	end
end

local function init_undo_history(sprite)
	-- We don't want to share undo entries between sprites
	if state.undo.sprite ~= sprite then
		state.undo.sprite = sprite
		state.undo.entries = {}
		state.undo.pointer = 0
	end
end

local function record_change(export_items, undo_action, redo_action)
	redo_action(export_items)

	for i = #state.undo.entries, state.undo.pointer + 1, -1 do
		state.undo.entries[i] = nil
	end
	table.insert(state.undo.entries, {
		undo = undo_action,
		redo = redo_action,
	})
	state.undo.pointer = #state.undo.entries
end

local function copy_export_items(items)
	local copies = {}
	for i, item in ipairs(items) do
		copies[i] = ExportItem.new(item)
	end
	return copies
end

local function persist_export_items(props, export_items)
	app.transaction("Multi Export: Edit Export Items", function()
		props.export_items = copy_export_items(export_items)
	end)
end

show_export_item_dialog = function(parent_dialog, old_item, item_index, export_items, props)
	assert(app.sprite ~= nil)

	local prefs = get_prefs()

	local sprite = app.sprite
	local default_extension = app.preferences.export_file.image_default_extension
	-- stylua: ignore start
	local resize_options = { "25%", "50%", "100%", "200%", "300%", "400%", "500%", "600%", "700%", "800%", "900%", "1000%" }
	-- stylua: ignore end

	local export_item = ExportItem.new(old_item)

	if not old_item then
		export_item.output_file = sprite.filename:gsub("%.aseprite$", ".") .. default_extension
	end

	local resize_option = nil
	for _, option in ipairs(resize_options) do
		if tonumber(option:gsub("%%", ""), 10) == export_item.resize then
			resize_option = option
			break
		end
	end
	local use_custom_resize = resize_option == nil

	local output_file = export_item.output_file
	local function has_output_file_collision(candidate)
		for index, item in ipairs(export_items) do
			if index ~= item_index and item.output_file == candidate then
				return true
			end
		end
		return false
	end

	local d
	d = Dialog({
		title = old_item and "Edit Export Item" or "New Export Item",
		parent = parent_dialog,
		onclose = function()
			local bounds = d.bounds
			prefs.new_item_dialog_bounds = {
				x = bounds.x,
				y = bounds.y,
				width = bounds.width,
				height = bounds.height,
			}
		end,
	})
	d:file({
		id = "output_file",
		label = "Output File:",
		filename = output_file,
		entry = true,
		onchange = function()
			export_item.output_file = d.data.output_file
			local has_collision = has_output_file_collision(d.data.output_file)
			local bounds = d.bounds
			d:modify({
				id = "save",
				enabled = not has_collision,
			})
			d:modify({
				id = "collision_label",
				visible = has_collision,
			})
			d.bounds = bounds
		end,
	})
	d:combobox({
		id = "resize_combobox",
		label = "Resize:",
		option = resize_option or "100%",
		options = resize_options,
		visible = not use_custom_resize,
		onchange = function()
			export_item.resize = tonumber(d.data.resize_combobox:gsub("%%", ""), 10)
		end,
	})
	d:number({
		id = "resize_number",
		label = "Resize (%):",
		text = tostring(export_item.resize),
		decimals = 0,
		visible = use_custom_resize,
		onchange = function()
			export_item.resize = d.data.resize_number
		end,
	})
	d:check({
		id = "resize_custom_check",
		label = "Custom Resize:",
		selected = use_custom_resize,
		onclick = function()
			local is_checked = d.data.resize_custom_check
			use_custom_resize = is_checked
			if is_checked then
				export_item.resize = d.data.resize_number
			else
				export_item.resize = tonumber(d.data.resize_combobox:gsub("%%", ""), 10)
			end
			local bounds = d.bounds
			d:modify({ id = "resize_combobox", visible = not is_checked })
			d:modify({ id = "resize_number", visible = is_checked })
			d.bounds = bounds
		end,
	})
	d:combobox({
		id = "area_combobox",
		label = "Area:",
		option = export_item.area,
		options = { "Canvas", "Selection" },
		onchange = function()
			export_item.area = d.data.area_combobox
		end,
	})
	d:combobox({
		id = "layers_combobox",
		label = "Layers:",
		option = export_item.layers,
		options = state.layers_options,
		onchange = function()
			export_item.layers = d.data.layers_combobox
		end,
	})
	d:combobox({
		id = "frames_combobox",
		label = "Frames:",
		option = export_item.frames,
		options = state.frames_options,
		onchange = function()
			export_item.frames = d.data.frames_combobox
		end,
	})
	d:combobox({
		id = "animation_direction_combobox",
		label = "Animation Direction:",
		option = export_item.animation_direction,
		options = { "Forward", "Reverse", "Ping-pong", "Ping-pong Reverse" },
		onchange = function()
			export_item.animation_direction = d.data.animation_direction_combobox
		end,
	})
	d:check({
		id = "export_for_twitter_check",
		text = "Export for Twitter",
		selected = export_item.export_for_twitter,
		onclick = function()
			export_item.export_for_twitter = d.data.export_for_twitter_check
		end,
	})
	d:newrow()
	d:check({
		id = "ignore_empty_frames_check",
		text = "Ignore empty frames",
		selected = export_item.ignore_empty_frames,
		onclick = function()
			export_item.ignore_empty_frames = d.data.ignore_empty_frames_check
		end,
	})
	d:separator()
	d:label({
		id = "collision_label",
		text = "Error: Output file collides with an existing export item.",
		visible = has_output_file_collision(output_file),
	})
	d:newrow()
	d:button({
		id = "save",
		text = "Save",
		focus = true,
		enabled = not has_output_file_collision(output_file),
		onclick = function()
			local saved_index = item_index or (#export_items + 1)
			local previous_item = old_item and export_items[item_index]
			local function undo_save(items)
				if old_item then
					items[saved_index] = previous_item
				else
					table.remove(items, saved_index)
				end
			end
			local function redo_save(items)
				if old_item then
					items[saved_index] = export_item
				else
					table.insert(items, saved_index, export_item)
				end
			end
			record_change(export_items, undo_save, redo_save)
			persist_export_items(props, export_items)
			d:close()
			refresh_dialog(parent_dialog)
		end,
	})
	d:button({ text = "Cancel" })

	local bounds = Rectangle()
	local saved_bounds = prefs.new_item_dialog_bounds
	if saved_bounds == nil then
		local win_w = app.window.width
		local win_h = app.window.height
		local size = PLUGIN_DEFAULTS.new_item_dialog_size
		bounds.x = math.floor((win_w - size.width) / 2)
		bounds.y = math.floor((win_h - size.height) / 2)
		bounds.width = size.width
		bounds.height = size.height
	else
		bounds.x = saved_bounds.x
		bounds.y = saved_bounds.y
		bounds.width = saved_bounds.width
		bounds.height = saved_bounds.height
	end
	d:show({ wait = true, bounds = bounds, autoscrollbars = true })
end

local function edit_export_item(parent_dialog, old_item, index, export_items, props)
	show_export_item_dialog(parent_dialog, old_item, index, export_items, props)
end

local function new_export_item(parent_dialog, export_items, props)
	show_export_item_dialog(parent_dialog, nil, nil, export_items, props)
end

show_export_multiple_dialog = function()
	assert(app.sprite ~= nil)

	local prefs = get_prefs()
	local sprite = app.sprite

	local layers_with_no_uuid = {}
	state.layers, layers_with_no_uuid = get_all_layers_and_its_path_and_insert_uuids_to_properties(sprite)
	state.cache.dirty = false
	state.cache.layers = {}
	state.layers_options = { "Visible layers", "Selected layers" }
	for _, layer_info in ipairs(state.layers) do
		local layer = layer_info.layer
		local layer_type = layer.isGroup and "Group" or "Layer"
		local layers_option = layer_type .. ": " .. layer_info.path
		while state.cache.layers[layers_option] ~= nil do
			-- HACK: Append duplicate layer names with spaces
			layers_option = layers_option .. " "
		end
		table.insert(state.layers_options, layers_option)
		local uuid = get_props(layer).uuid
		state.cache.layers[layers_option] = uuid
	end

	local tags_with_no_uuid = {}
	state.tags, tags_with_no_uuid = get_all_tags_and_insert_uuids_to_properties(sprite)
	state.cache.frames = {}
	state.frames_options = { "All frames", "Selected frames" }
	for _, tag in ipairs(state.tags) do
		local frames_option = "Tag: " .. tag.name
		while state.cache.frames[frames_option] ~= nil do
			-- HACK: Append duplicate layer names with spaces
			frames_option = frames_option .. " "
		end
		table.insert(state.frames_options, frames_option)
		local uuid = get_props(tag).uuid
		assert(uuid ~= nil)
		state.cache.frames[frames_option] = uuid
	end

	if #layers_with_no_uuid + #tags_with_no_uuid > 0 then
		app.tip("Multi Export: Inserted new UUID(s) to tags and layers properties")
	end

	local props = get_props(sprite)
	if props.cache == nil then
		app.transaction("Multi Export: Layers & Tags UUID Cache", function()
			props.cache = { layers = state.cache.layers, frames = state.cache.frames }
		end)
		app.tip("Multi Export: Initialized Layers & Tags UUID references")
	elseif not cache_equals(state.cache, props.cache) then
		state.cache.dirty = true
	end

	init_undo_history(sprite)
	local export_items = props.export_items or {}
	for i, item in ipairs(export_items) do
		export_items[i] = ExportItem.new(item)
	end

	local d
	d = Dialog({
		title = "Export Multiple",
		onclose = function()
			if state.cache.dirty and state.dialog_refresh_counter <= 0 then
				app.transaction("Multi Export: Layers & Tags UUID Cache", function()
					props.cache = {
						layers = state.cache.layers,
						frames = state.cache.frames,
					}
				end)
				app.tip("Multi Export: Layers or Tags was modified, updated UUID references.")
			end
			state.dialog_refresh_counter = state.dialog_refresh_counter - 1

			local bounds = d.bounds
			prefs.export_multiple_dialog_bounds = {
				x = bounds.x,
				y = bounds.y,
				width = bounds.width,
				height = bounds.height,
			}
		end,
	})

	if #export_items == 0 then
		d:label({ text = "" })
		d:newrow()
		d:label({ text = "This sprite doesn't have export items" })
		d:newrow()
		d:label({ text = "" })
		d:separator()
	end
	for i, item in ipairs(export_items) do
		d:label({ label = truncate_front(item.output_file, PLUGIN_DEFAULTS.max_output_file_preview_length) })
		local valid, invalid_reason = item:is_valid(sprite)
		if not valid then
			d:label({ label = tostring(item) })
			d:button({
				label = string.format("Error: %s", invalid_reason),
				text = "Export",
				enabled = valid,
				onclick = function()
					item:export(sprite)
				end,
			})
		else
			d:button({
				label = tostring(item),
				text = "Export",
				enabled = valid,
				onclick = function()
					item:export(sprite)
				end,
			})
		end
		d:button({
			text = "Edit",
			onclick = function()
				edit_export_item(d, item, i, export_items, props)
			end,
		})
		d:button({
			text = "Remove",
			onclick = function()
				local removed_item = export_items[i]
				local function undo_remove(items)
					table.insert(items, i, removed_item)
				end
				local function redo_remove(items)
					table.remove(items, i)
				end
				record_change(export_items, undo_remove, redo_remove)
				persist_export_items(props, export_items)
				refresh_dialog(d)
			end,
		})
		d:separator()
	end
	d:button({
		id = "undo",
		text = "Undo",
		onclick = function()
			local entry = state.undo.entries[state.undo.pointer]
			entry.undo(export_items)
			state.undo.pointer = state.undo.pointer - 1
			persist_export_items(props, export_items)
			refresh_dialog(d)
		end,
		enabled = state.undo.pointer > 0,
	})
	d:button({
		id = "redo",
		text = "Redo",
		onclick = function()
			local entry = state.undo.entries[state.undo.pointer + 1]
			entry.redo(export_items)
			state.undo.pointer = state.undo.pointer + 1
			persist_export_items(props, export_items)
			refresh_dialog(d)
		end,
		enabled = state.undo.pointer < #state.undo.entries,
	})
	d:newrow()
	d:button({
		text = "Export All",
		focus = true,
		enabled = #export_items > 0,
		onclick = function()
			export_all(sprite)
		end,
	})
	d:button({
		text = "New Item",
		onclick = function()
			new_export_item(d, export_items, props)
		end,
	})
	d:button({ text = "Cancel" })

	local saved_bounds = prefs.export_multiple_dialog_bounds
	local bounds = nil
	if saved_bounds ~= nil then
		bounds = Rectangle()
		bounds.x = saved_bounds.x
		bounds.y = saved_bounds.y
		bounds.width = saved_bounds.width
		bounds.height = saved_bounds.height
	end
	d:show({ wait = true, bounds = bounds, autoscrollbars = true })
end

refresh_dialog = function(dialog)
	state.dialog_refresh_counter = state.dialog_refresh_counter + 1
	dialog:close()
	app.refresh()
	show_export_multiple_dialog()
end

---@diagnostic disable-next-line: lowercase-global
function init(plugin)
	state.plugin = plugin

	-- Add 'Export Multiple' command in 'File > Export' menu
	plugin:newCommand({
		id = "file_export_multiple",
		title = "Export Multiple",
		group = "file_export_1", -- id of Export section
		onenabled = function()
			-- Only available when user has a project opened
			return app.sprite ~= nil
		end,
		onclick = function()
			state.dialog_refresh_counter = 0
			show_export_multiple_dialog()
		end,
	})
end
