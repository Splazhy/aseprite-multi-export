local SuffixOption = {
	PERCENT = 1,
	MULTIPLIER = 2,
}

local pref_defaults = {
	sizes = {
		false, -- 0.25x
		false, -- 0.5x
		true, -- 1x
		false, -- 2x
		false, -- 3x
		false, -- 4x
		false, -- 5x
		false, -- 6x
		false, -- 7x
		false, -- 8x
		false, -- 9x
		false, -- 10x
	},
	suffix_option = SuffixOption.PERCENT,
	additional_suffix = "%",
	exclude_suffix_for_1x = true,
}

local plugin = nil

local size_keys = {
	{ 0.25, "25", "0-25" },
	{ 0.5, "50", "0-5" },
	{ 1, "100", "1" },
	{ 2, "200", "2" },
	{ 3, "300", "3" },
	{ 4, "400", "4" },
	{ 5, "500", "5" },
	{ 6, "600", "6" },
	{ 7, "700", "7" },
	{ 8, "800", "8" },
	{ 9, "900", "9" },
	{ 10, "1000", "10" },
}

local function split_output_file_base(file_base)
	local sep = app.fs.pathSeparator
	file_base = file_base or ""
	local extension = nil
	local slash = 0
	local dot = nil
	for i = #file_base, 1, -1 do
		local char = file_base:sub(i, i)
		if char == sep then
			slash = i
			break
		end
	end
	for i = #file_base, slash + 1, -1 do
		if file_base:sub(i, i) == "." then
			dot = i
			break
		end
	end
	if dot then
		extension = file_base:sub(dot + 1)
		file_base = file_base:sub(1, dot - 1)
	end
	if extension and extension ~= "" then
		extension = extension:lower()
	else
		extension = app.preferences.export_file.image_default_extension
	end
	return file_base, extension
end

local function find_scale_idx(scale)
	for idx, value in ipairs(size_keys) do
		if value[1] == scale then
			return idx
		end
	end
	return -1
end

local function format_output_filename(file_base, suffix_opt, add_suffix, scale)
	local base, extension = split_output_file_base(file_base)
	local idx = find_scale_idx(scale)
	local opt = suffix_opt + 1
	return base .. size_keys[idx][opt] .. add_suffix .. "." .. extension
end

local function load_preference()
	assert(plugin ~= nil)
	local existing_pref = plugin.preferences or {}
	local pref = {}
	for k, v in pairs(pref_defaults) do
		pref[k] = v
	end
	for k, v in pairs(existing_pref) do
		pref[k] = v
	end
	plugin.preferences = pref
end

local function show_export_dialog()
	assert(plugin ~= nil)
	local function update_size(size, check_id, dialog)
		local index = nil
		for i, value in ipairs(size_keys) do
			if value[1] == size then
				index = i
				break
			end
		end
		if index == nil then
			return
		end
		plugin.preferences.sizes[index] = dialog.data[check_id]
	end

	local function preview_filename(dialog)
		if dialog == nil then
			return
		end
		local data = dialog.data
		local base = data.output_file_base or ""
		local suffix_opt = plugin.preferences.suffix_option
		local add_suffix = plugin.preferences.additional_suffix
		local preview = format_output_filename(base, suffix_opt, add_suffix, 2)
		dialog:modify({
			id = "output_file_preview",
			text = preview,
		})
	end

	local dialog = Dialog("Export Multiple Files")
	dialog
		:file({
			id = "output_file_base",
			label = "Output File Base:",
			filename = app.sprite.filename:gsub(".aseprite", ".")
				.. app.preferences.export_file.image_default_extension,
			open = false,
			save = true,
			entry = true,
			onchange = function()
				preview_filename(dialog)
			end,
		})
		:radio({
			id = "output_file_suffix_radio_percent",
			label = "Suffix Template:",
			text = "25, 50, 100, 200",
			selected = plugin.preferences.suffix_option == SuffixOption.PERCENT,
			onclick = function()
				plugin.preferences.suffix_option = SuffixOption.PERCENT
				preview_filename(dialog)
			end,
		})
		:radio({
			id = "output_file_suffix_radio_multiplier",
			text = "0-25, 0-5, 1, 2",
			selected = plugin.preferences.suffix_option == SuffixOption.MULTIPLIER,
			onclick = function()
				plugin.preferences.suffix_option = SuffixOption.MULTIPLIER
				preview_filename(dialog)
			end,
		})
		:entry({
			id = "additional_suffix",
			label = "Additional Suffix:",
			text = plugin.preferences.additional_suffix:gsub("%%", "%%%%"), -- Escape % for the entry field
			onchange = function()
				plugin.preferences.additional_suffix = dialog.data.additional_suffix
				preview_filename(dialog)
			end,
		})
		:check({
			id = "exclude_suffix_for_1x",
			label = "Exclude Suffix for 1x:",
			selected = plugin.preferences.exclude_suffix_for_1x,
			onclick = function()
				plugin.preferences.exclude_suffix_for_1x = dialog.data.exclude_suffix_for_1x
			end,
		})
		:label({
			id = "output_file_preview",
			label = "Output Preview:",
		})
	preview_filename(dialog)
	for i, value in ipairs(size_keys) do
		local key = value[1]
		local percent = value[2]
		local multiplier = value[3]
		local check_id = "x" .. multiplier .. "_check"
		if key == 5 then
			dialog:newrow()
		end
		dialog:check({
			id = check_id,
			label = i == 1 and "Sizes:" or nil,
			text = percent .. "%",
			selected = plugin.preferences.sizes[i],
			onclick = function()
				update_size(key, check_id, dialog)
			end,
		})
	end
	dialog
		:button({ id = "confirm_export", text = "Export", focus = true })
		:button({ id = "cancel_export", text = "Cancel" })
		:show()
	local data = dialog.data

	if data.confirm_export then
		if not app.sprite then
			app.alert({ title = "Error", text = "No active sprite" })
			return
		end

		local suffix_option = plugin.preferences.suffix_option
		local additional_suffix = plugin.preferences.additional_suffix
		local exported = {}
		local selected_sizes = {}
		for i, size in ipairs(size_keys) do
			local scale = size[1]
			if plugin.preferences.sizes[i] then
				table.insert(selected_sizes, scale)
			end
		end
		table.sort(selected_sizes)

		local export_sprite = nil
		local ok, error_message = pcall(function()
			for _, scale in ipairs(selected_sizes) do
				export_sprite = Sprite(app.sprite)
				local filename = ""
				if scale == 1 and plugin.preferences.exclude_suffix_for_1x then
					filename = data.output_file_base
				else
					filename = format_output_filename(data.output_file_base, suffix_option, additional_suffix, scale)
				end
				if scale ~= 1 then
					export_sprite:resize(
						math.floor(export_sprite.width * scale + 0.5),
						math.floor(export_sprite.height * scale + 0.5)
					)
				end
				export_sprite:saveCopyAs(filename)
				export_sprite:close()
				table.insert(exported, filename)
			end
		end)

		if ok then
			local message = { "Exported " .. #exported .. " files:" }
			for _, filename in ipairs(exported) do
				table.insert(message, filename)
			end
			app.alert({ title = "Export Successful", text = message })
		else
			if export_sprite then
				export_sprite:close()
			end
			app.alert({ title = "Export Failure", text = tostring(error_message) })
		end
	end
end

-- Add 'Export Multiple...' command in 'File > Export' menu
local function add_export_command()
	assert(plugin ~= nil)
	plugin:newCommand({
		id = "file_export_multiple",
		title = "Export Multiple",
		group = "file_export_1", -- id of Export section
		onenabled = function()
			-- Only available when user has a project opened
			return app.sprite ~= nil
		end,
		onclick = show_export_dialog,
	})
end

function init(plugin_)
	-- Loading plugin.preferences or populate with defaults
	plugin = plugin_
	load_preference()
	add_export_command()
end
