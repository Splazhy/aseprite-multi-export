local PLUGIN_KEY = "Splazhy/multi-export"

local PLUGIN_DEFAULTS = {
	new_item_dialog_size = { width = 600, height = 440 },
}

local MAX_OUTPUT_FILE_PREVIEW_LENGTH = 50

local state = {
	plugin = nil,
	undo = {
		sprite = nil,
		entries = {},
		pointer = 0,
	},
}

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
	local instance = {}
	setmetatable(instance, ExportItem.mt)
	for k, v in pairs(props) do
		instance[k] = v
	end
	return instance
end

function ExportItem:is_valid(sprite)
	app.alert({ text = { "todo:", tostring(self) } })
end

function ExportItem:export(sprite)
	if not self:is_valid(sprite) then
		return
	end
	print(sprite.filename)
	print(tostring(self))
end

local function truncate_front(str, max_len)
	if #str > max_len then
		return "..." .. str:sub(-(max_len - 3))
	end
	return str
end

local function get_all_layers(sprite)
	local layers = {}

	local function insert_self_and_children_layers(layer, parent_path)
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

	return layers
end

local function export_all()
	assert(app.sprite ~= nil)
	local sprite = app.sprite
	local props = sprite.properties(PLUGIN_KEY)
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
	app.transaction("Edit Export Items", function()
		props.export_items = copy_export_items(export_items)
	end)
end

local show_export_multiple_dialog, show_export_item_dialog

show_export_item_dialog = function(parent_dialog, old_item, item_index, export_items, props)
	assert(app.sprite ~= nil)
	assert(state.plugin ~= nil)

	local default_extension = app.preferences.export_file.image_default_extension
	-- stylua: ignore start
	local resize_options = { "25%", "50%", "100%", "200%", "300%", "400%", "500%", "600%", "700%", "800%", "900%", "1000%" }
	-- stylua: ignore end

	local export_item = ExportItem.new(old_item)

	if not old_item then
		export_item.output_file = app.sprite.filename:gsub("%.aseprite$", ".") .. default_extension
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
			state.plugin.preferences.new_item_dialog_bounds = {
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

	local layer_option_to_ref = {}
	local layers_options = {
		"Visible layers",
		"Selected layers",
	}
	local layers = get_all_layers(app.sprite)
	for _, layer_info in ipairs(layers) do
		local layer = layer_info.layer
		local layer_type = layer.isGroup and "Group" or "Layer"
		local layer_option = layer_type .. ": " .. layer_info.path
		while layer_option_to_ref[layer_option] ~= nil do
			-- HACK: Append duplicate layer names with spaces
			layer_option = layer_option .. " "
		end
		table.insert(layers_options, layer_option)
		local uuid = tostring(layer.uuid)
		layer_option_to_ref[layer_option] = { uuid = uuid, layer = layer }
	end
	local layers_option = export_item.layers
	local layers_option_found = false
	for _, option in ipairs(layers_options) do
		if option == layers_option then
			layers_option_found = true
			break
		end
	end
	if not layers_option_found then
		table.insert(layers_options, layers_option)
	end
	d:combobox({
		id = "layers_combobox",
		label = "Layers:",
		option = layers_option,
		options = layers_options,
		onchange = function()
			export_item.layers = d.data.layers_combobox
		end,
	})
	d:combobox({
		id = "frames_combobox",
		label = "Frames:",
		option = export_item.frames,
		options = { "All frames", "Selected frames" },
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
			parent_dialog:close()
			app.refresh()
			show_export_multiple_dialog()
		end,
	})
	d:button({ text = "Cancel" })

	local bounds = Rectangle()
	local saved_bounds = state.plugin.preferences.new_item_dialog_bounds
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
	local sprite = app.sprite
	init_undo_history(sprite)
	local props = sprite.properties(PLUGIN_KEY)
	local export_items = props.export_items or {}
	for i, item in ipairs(export_items) do
		export_items[i] = ExportItem.new(item)
	end

	local d
	d = Dialog({
		title = "Export Multiple",
		onclose = function()
			local bounds = d.bounds
			state.plugin.preferences.export_multiple_dialog_bounds = {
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
		d:label({ label = truncate_front(item.output_file, MAX_OUTPUT_FILE_PREVIEW_LENGTH) })
		d:button({
			label = tostring(item),
			text = "Export",
			onclick = function()
				-- We need to wrap `props.export_items[i]` in new function because
				-- Aseprite strip out metatable in properties.
				ExportItem.new(props.export_items[i]):export(sprite)
			end,
		})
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
				d:close()
				app.refresh()
				show_export_multiple_dialog()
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
			d:close()
			app.refresh()
			show_export_multiple_dialog()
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
			d:close()
			app.refresh()
			show_export_multiple_dialog()
		end,
		enabled = state.undo.pointer < #state.undo.entries,
	})
	d:newrow()
	d:button({
		text = "Export All",
		focus = true,
		enabled = #export_items > 0,
		onclick = export_all,
	})
	d:button({
		text = "New Item",
		onclick = function()
			new_export_item(d, export_items, props)
		end,
	})
	d:button({ text = "Cancel" })

	local saved_bounds = state.plugin.preferences.export_multiple_dialog_bounds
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

function init(plugin)
	state.plugin = plugin

	-- Add 'Export Multiple...' command in 'File > Export' menu
	plugin:newCommand({
		id = "file_export_multiple",
		title = "Export Multiple",
		group = "file_export_1", -- id of Export section
		onenabled = function()
			-- Only available when user has a project opened
			return app.sprite ~= nil
		end,
		onclick = show_export_multiple_dialog,
	})
end
