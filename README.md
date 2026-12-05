# Aseprite Multi Export

An Aseprite extension for exporting multiple files at once from user-defined list.

![Screenshot showing 'Export Multiple' dialog](screenshots/export-multiple-menu.png)
<p align="center">Screenshot showing 'Export Multiple' dialog in Aseprite.</p>

## Installation

You can download the extension from 'Releases' page or build it manually.

### Building Manually

1) Clone this repository to your local machine.
2) Compress `script.lua` and `package.json` into a ZIP file.
3) Rename `.zip` extension to `.aseprite-extension`.
4) Open the file with Aseprite.

## Usage

This extension adds 2 new commands that user can map to a keyboard shortcut or access through 'File > Export' menu:
1) '**Export Multiple...**': Opens a dialog showing export items defined in the active sprite.
2) '**Export All**': Reads every export items defined in the active sprite and export them.

### Export Items

Before users can export multiple files using the extension, users need to create new Export Item(s) for the extension to read from.
This can be done by selecting 'New Item' in 'Export Multiple' dialog and then 'Save'.

![Screenshot showing 'New Export Item' dialog](screenshots/new-item-menu.png)
<p align="center">Screenshot showing 'New Export Item' dialog in Aseprite.</p>
