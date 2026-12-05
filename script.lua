-- Pull in global Aseprite variables/classes to disable LSP warnings in one place.
---@diagnostic disable: undefined-global
local app = app
local Uuid = Uuid
local Dialog = Dialog
local Rectangle = Rectangle
local Sprite = Sprite
---@diagnostic enable: undefined-global

-- Aseprite requires the key to be in "publisher/extension-name" format.
-- See: https://aseprite.org/api/properties#extension-defined-properties
--
-- If you fork this repository, make sure to edit package.json
-- and this string to be your name or alias.
---@type string
local PLUGIN_PROPS_KEY = "Splazhy/multi-export"

local PLUGIN_DEFAULTS = {
	new_item_dialog_size = { width = 600, height = 440 },
	max_output_file_preview_length = 50,
}

---@class (exact) UndoRedoFunction
---@field undo fun(items: ExportItem[])
---@field redo fun(items: ExportItem[])

---@class (exact) UndoHistory
---@field sprite any -- Aseprite's Sprite
---@field entries UndoRedoFunction[]
---@field pointer integer

---@class (exact) LayerRefWithPath
---@field layer any
---@field path string

---@class (exact) PluginState
---@field plugin any -- Aseprite's Plugin
---@field undo UndoHistory
---@field layers_table table<string, any> -- Aseprite's Layer
---@field tags_table table<string, any> -- Aseprite's Tag
---@field layers_options string[]
---@field frames_options string[]

---@type PluginState
local state = {
	plugin = nil,
	undo = {
		sprite = nil,
		entries = {},
		pointer = 0,
	},
	layers_table = {},
	tags_table = {},
	layers_options = {},
	frames_options = {},
}

-- Forward declarations
---@type fun(dialog: any)
local refresh_dialog
---@type fun()
local show_export_multiple_dialog
---@type fun(parent_dialog: any, old_item: ExportItem?, item_index: integer?, export_items: ExportItem[], props: any)
local show_export_item_dialog
---@type fun(sprite: any): LayerRefWithPath[], any[]
local get_all_layers_and_its_path_and_insert_uuids_to_properties

-- Argument can be sprite, layer, cel, slice, tag, tileset, tile.
local function get_props(object)
	assert(object ~= nil)
	return object.properties(PLUGIN_PROPS_KEY)
end

local function get_prefs()
	assert(state.plugin ~= nil)
	return state.plugin.preferences
end

---("MyString", 6) -> "...ing"
---@param str string
---@param max_len integer
---@return string
local function truncate_front(str, max_len)
	if #str > max_len then
		return "..." .. str:sub(-(max_len - 3))
	end
	return str
end

---This function adds to `target` table and doesn't return a new table.
---@param target table<any, any>
---@param source table<any, any>
local function merge_tables(target, source)
	for k, v in pairs(source) do
		target[k] = v
	end
	return target
end

local function merge_arrays(target, source)
	for _, v in ipairs(source) do
		table.insert(target, v)
	end
	return target
end

local function get_all_child_layers(layer)
	assert(layer ~= nil)
	if not layer.isGroup then
		return {}
	end
	local child_layers = {}
	for _, child in ipairs(layer.layers) do
		table.insert(child_layers, child)
		merge_arrays(child_layers, get_all_child_layers(child))
	end
	return child_layers
end

---@param layer any
---@return any[]
local function get_direct_parent_layers(layer)
	assert(layer ~= nil)
	local parent_layers = {}

	-- We need this function because parent of layer can either be
	-- a Group Layer or a SPRITE, which doesn't have 'parent' field
	-- and crashes when you try to access it. So pcall it is.
	local function get_parent_safe(layer_or_sprite)
		local ok, parent = pcall(function()
			local res = layer_or_sprite.parent
			local _ = res.parent -- This would crash if res is a Sprite object.
			return res
		end)
		return ok and parent or nil
	end

	local p = get_parent_safe(layer)
	while p ~= nil do
		table.insert(parent_layers, p)
		p = get_parent_safe(p)
	end
	return parent_layers
end

local function get_all_layers(sprite)
	assert(sprite ~= nil)

	local layers = {}

	local function insert_self_and_children_layers(layer)
		if not layer.isGroup then
			table.insert(layers, 1, layer)
			return
		end
		for _, child_layer in ipairs(layer.layers) do
			insert_self_and_children_layers(child_layer)
		end
		table.insert(layers, 1, layer)
	end

	for _, layer in ipairs(sprite.layers) do
		insert_self_and_children_layers(layer)
	end

	return layers
end

---@param selected_layers any[]
---@return table<string, any>
local function get_layers_to_make_visible(selected_layers)
	assert(selected_layers ~= nil)

	local layers_to_make_visible = {}

	-- Pass 1: Put every selected layers into `layers_to_keep`
	-- and populate `group_layers_with_selected_child`.
	local group_layers_with_selected_child = {}
	for _, selected_layer in ipairs(selected_layers) do
		local uuid = get_props(selected_layer).uuid
		layers_to_make_visible[uuid] = selected_layer
		if not selected_layer.isGroup then
			local parents = get_direct_parent_layers(selected_layer)
			for _, parent in ipairs(parents) do
				uuid = get_props(parent).uuid
				layers_to_make_visible[uuid] = selected_layer -- Make parents of selected layer visible
				group_layers_with_selected_child[uuid] = parent
			end
		end
	end
	-- Pass 2: Keep visibility of unselected child layers
	-- of selected group layer as-is.
	for _, selected_layer in ipairs(selected_layers) do
		local uuid = get_props(selected_layer).uuid
		if selected_layer.isGroup and not group_layers_with_selected_child[uuid] then
			local as_is_layers = get_all_child_layers(selected_layer)
			for _, layer in ipairs(as_is_layers) do
				if layer.isVisible then
					uuid = get_props(layer).uuid
					layers_to_make_visible[uuid] = layer
				end
			end
		end
	end

	return layers_to_make_visible
end

-- Append a frame at idx to the Sprite. Don't forget that Lua is 1-indexed.
-- Defaults `to_idx` to the last element if none provided.
---@param sprite any
---@param from_idx integer
---@param to_idx integer?
local function clone_frame(sprite, from_idx, to_idx)
	to_idx = to_idx or (#sprite.frames + 1)
	local new_frame = sprite:newEmptyFrame(to_idx)
	new_frame.duration = sprite.frames[from_idx].duration
	local layers = get_all_layers(sprite)
	for _, layer in ipairs(layers) do
		local src_cel = layer:cel(from_idx)
		if src_cel then
			-- Use src_cel.image:clone() so the cels aren't linked
			sprite:newCel(layer, to_idx, src_cel.image:clone(), src_cel.position)
		end
	end
end

---@param sprite any
---@param from_idx integer
---@param to_idx integer
local function move_frame(sprite, from_idx, to_idx)
	clone_frame(sprite, from_idx, to_idx)
	sprite:deleteFrame(from_idx)
end

---@param sprite any
local function reverse_frames(sprite)
	local last = #sprite.frames
	for i = 1, last - 1 do
		-- We need last + 1 here to actually select the last frame (idk why).
		move_frame(sprite, last + 1, i)
	end
end

---@param sprite any
local function ping_pong_frames(sprite)
	local last = #sprite.frames
	-- Don't clone the first frame
	for i = 2, last - 1 do
		clone_frame(sprite, i, last + 1)
	end
end

---@class ExportItem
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
			self.layers,
			self.frames,
			self.animation_direction
		)
	end,
}

function ExportItem.new(props)
	---@type ExportItem
	local instance = setmetatable({}, ExportItem.mt)
	props = props or {}
	for k, v in pairs(props) do
		instance[k] = v
	end
	return instance
end

function ExportItem:is_valid(sprite)
	assert(sprite ~= nil)

	local no_need_to_check_layers = self.layers == "Visible layers" or self.layers == "Selected layers"
	local no_need_to_check_frames = self.frames == "All frames" or self.frames == "Selected frames"

	local reasons = {}

	if not no_need_to_check_frames and state.tags_table[self.frames] == nil then
		table.insert(reasons, "tag")
	end

	if not no_need_to_check_layers and state.layers_table[self.layers] == nil then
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

	local output_sprite = Sprite(sprite) -- This opens a new sprite tab
	app.sprite = output_sprite

	-- Area
	-- If Area option is "Selection" but user didn't select anything (isEmpty == true),
	-- Aseprite defaults to the whole canvas anyway.
	if self.area == "Canvas" or user_area_selection.isEmpty then
		output_sprite.selection:selectAll()
	else
		output_sprite.selection:add(user_area_selection)
	end
	output_sprite:crop(output_sprite.selection.bounds)

	-- Resize
	-- We resize after cropping so we don't have to calculate
	-- scaled selection if we do the other way around.
	local scale = self.resize / 100
	local new_size = { width = output_sprite.width * scale, height = output_sprite.height * scale }
	output_sprite:resize(new_size)

	-- Layers
	-- Selected layers will be turn visible if they were invisible.
	-- Child layers' visibility stay the same.
	--
	-- If a group layer is selected but child layer(s) of that group is/are also selected,
	-- then child layer(s) take precedence and discard unselected child layers even if they're visible.
	--
	-- Background and Tilemap layers are normal layers.
	local output_layers = get_all_layers(output_sprite)
	local layers_to_make_visible = {}
	if self.layers == "Visible layers" then
		for _, layer in ipairs(output_layers) do
			local uuid = get_props(layer).uuid
			layers_to_make_visible[uuid] = layer.isVisible -- Keep every layer as-is
		end
	elseif self.layers == "Selected layers" then
		merge_tables(layers_to_make_visible, get_layers_to_make_visible(user_selected_layers))
	else -- self.layers == "Layer: ..."
		local selected_layer = state.layers_table[self.layers]
		merge_tables(layers_to_make_visible, get_layers_to_make_visible({ selected_layer }))
	end
	for _, layer in ipairs(output_layers) do
		local uuid = get_props(layer).uuid
		layer.isVisible = layers_to_make_visible[uuid]
	end

	-- Frames
	local frames_to_keep = {}
	if self.frames == "All frames" then
		for _, frame in ipairs(output_sprite.frames) do
			frames_to_keep[frame.frameNumber] = true
		end
	elseif self.frames == "Selected frames" then
		for _, frame in ipairs(user_selected_frames) do
			frames_to_keep[frame.frameNumber] = true
		end
	else
		local selected_tag = state.tags_table[self.frames]
		assert(selected_tag ~= nil)
		local from = selected_tag.fromFrame.frameNumber
		local to = selected_tag.toFrame.frameNumber
		for i = from, to, 1 do
			frames_to_keep[i] = true
		end
	end
	for i = #output_sprite.frames, 1, -1 do
		local frame = output_sprite.frames[i]
		if not frames_to_keep[frame.frameNumber] then
			output_sprite:deleteFrame(frame)
		end
	end

	-- Ignore empty frames
	--
	-- NOTE:
	-- The behavior of this extension doesn't match Aseprite completely.
	-- As file numbering in Aseprite accounts empty frames while the extension doesn't.
	--
	-- Example:
	--
	-- [1] [2] [3]
	--  #   .   #
	--
	-- [n] is a frame, # is a non-empty cel, . is an empty cel.
	--
	-- If user export these frames as 'image.png' with 'Ignore empty frames' checked,
	-- Aseprite would create 'image1.png' and 'image3.png',
	-- but the extension would create 'image1.png' and 'image2.png'.
	--
	-- As this extension relies on `sprite:saveCopyAs()` functionality,
	-- we can't match Aseprite's behavior from this function.
	if self.ignore_empty_frames then
		local override_exts = {
			["ase"] = true,
			["aseprite"] = true,
			["gif"] = true,
			["webp"] = true,
			["flc"] = true,
			["fli"] = true,
			["ico"] = true,
			["cur"] = true,
		}
		local file_ext = app.fs.fileExtension(self.output_file)
		if override_exts[file_ext] then
			-- Do nothing, because this file format needs empty frames intact.
		else
			for i = #output_sprite.frames, 1, -1 do
				local frame = output_sprite.frames[i]
				for _, layer in ipairs(output_layers) do
					local cel = layer:cel(frame)
					if cel ~= nil and not cel.image:isEmpty() then
						goto continue
					end
				end
				output_sprite:deleteFrame(frame)
				::continue::
			end
		end
	end

	-- Animation Direction
	if self.animation_direction == "Forward" then
		-- Do nothing
	elseif self.animation_direction == "Reverse" then
		reverse_frames(output_sprite)
	elseif self.animation_direction == "Ping-pong" then
		ping_pong_frames(output_sprite)
	elseif self.animation_direction == "Ping-pong Reverse" then
		reverse_frames(output_sprite)
		ping_pong_frames(output_sprite)
	else
		-- This should be unreachable to the user.
		error("Invalid animation direction")
	end

	-- Export for Twitter
	if self.export_for_twitter then
		local last_frame_idx = #output_sprite.frames
		local last_frame = output_sprite.frames[last_frame_idx]
		last_frame.duration = last_frame.duration / 4
	end

	output_sprite:saveCopyAs(self.output_file)

	output_sprite:close()
end

-- This recursively get all layers in depth-first order.
-- Returns an array with { layer=Layer, path=string } fields where path is
-- in "Parent > Child > Grandchild" format, like in Aseprite Export menu.
get_all_layers_and_its_path_and_insert_uuids_to_properties = function(sprite)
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

	if props.export_items == nil or #props.export_items == 0 then
		local result = app.alert({
			title = PLUGIN_PROPS_KEY,
			text = "This sprite doesn't have any export items!",
			buttons = { "OK", "Add Export Items" },
		})
		if result == 2 then
			show_export_multiple_dialog()
		end
		return
	end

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

	local function format_option(type, name, duplicates)
		local meta_str = duplicates == 0 and "" or string.format("[%d]", duplicates)
		return string.format("%s%s: %s", meta_str, type, name)
	end

	local layers, layers_with_no_uuid = get_all_layers_and_its_path_and_insert_uuids_to_properties(sprite)
	state.layers_options = { "Visible layers", "Selected layers" }
	state.layers_table = {}
	for _, layer_info in ipairs(layers) do
		local layer = layer_info.layer
		local layer_type = layer.isGroup and "Group" or "Layer"
		local layers_option = layer_type .. ": " .. layer_info.path
		local duplicates = 0
		local layer_option = format_option(layer_type, layer_info.path, duplicates)
		while state.layers_table[layer_option] ~= nil do
			duplicates = duplicates + 1
			layer_option = format_option(layer_type, layer_info.path, duplicates)
		end
		table.insert(state.layers_options, layers_option)
		state.layers_table[layer_option] = layer
	end

	local tags, tags_with_no_uuid = get_all_tags_and_insert_uuids_to_properties(sprite)
	state.frames_options = { "All frames", "Selected frames" }
	state.tags_table = {}
	for _, tag in ipairs(tags) do
		local duplicates = 0
		local frames_option = format_option("Tag", tag.name, duplicates)
		while state.tags_table[frames_option] ~= nil do
			duplicates = duplicates + 1
			frames_option = format_option("Tag", tag.name, duplicates)
		end
		table.insert(state.frames_options, frames_option)
		state.tags_table[frames_option] = tag
	end

	if #layers_with_no_uuid + #tags_with_no_uuid > 0 then
		app.tip("Multi Export: Inserted new UUID(s) to tags and layers properties")
	end

	local props = get_props(sprite)

	init_undo_history(sprite)
	local export_items = props.export_items or {}
	for i, item in ipairs(export_items) do
		export_items[i] = ExportItem.new(item)
	end

	local d
	d = Dialog({
		title = "Export Multiple",
		onclose = function()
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
		title = "Export Multiple...",
		group = "file_export_1", -- id of Export section
		onenabled = function()
			-- Only available when user has a project opened
			return app.sprite ~= nil
		end,
		onclick = show_export_multiple_dialog,
	})
	plugin:newCommand({
		id = "file_export_all",
		title = "Export All",
		group = "file_export_1",
		onenabled = function()
			return app.sprite ~= nil
		end,
		onclick = function()
			export_all(app.sprite)
		end,
	})
end
