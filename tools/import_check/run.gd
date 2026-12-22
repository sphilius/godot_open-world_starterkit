extends SceneTree
## Command line for the import checker (import_check.gd). Normally started by
## tools/import_check.sh, which stages the file into a scratch project and imports it first.
##
##   godot --headless --path <project> --script res://tools/import_check/run.gd -- \
##       <asset> [--spec=<file.json>] [--json=<report.json>] [--strict] [--runtime] [--source=<file.glb>]
##
## <asset> can also be a .tscn that inherits a GLB (a wrapper that turns or scales it); its root
## transform counts for size, pivot and facing. --source names the GLB to compare clips against
## (defaults to the asset itself when that's a .glb/.gltf).
## <asset> is a res:// path to an imported .glb/.gltf (or a .tscn that inherits one): it's
## loaded through Godot's importer, so import settings and -loop hints apply. With --runtime,
## or an absolute path outside the project, the file is read with GLTFDocument at run time
## instead (no import step; slightly different from what the editor makes).
## The original file is also parsed with GLTFDocument so the checker can tell what the import
## dropped (clips, textures, shape keys). Exits 0 when nothing failed (with --strict, nothing
## warned either), 1 otherwise, 2 on bad arguments.

const ImportCheck := preload("res://tools/import_check/import_check.gd")


func _initialize() -> void:
	_main.call_deferred()


func _main() -> void:
	var asset := ""
	var spec_path := ""
	var json_path := ""
	var strict := false
	var runtime := false
	var source_arg := ""
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--spec="):
			spec_path = arg.get_slice("=", 1)
		elif arg.begins_with("--json="):
			json_path = arg.get_slice("=", 1)
		elif arg == "--strict":
			strict = true
		elif arg.begins_with("--source="):
			source_arg = arg.get_slice("=", 1)
		elif arg == "--runtime":
			runtime = true
		elif not arg.begins_with("--"):
			asset = arg
	if asset.is_empty():
		printerr("usage: --script res://tools/import_check/run.gd -- <asset.glb> [--spec=file.json] [--json=out.json] [--strict] [--runtime]")
		quit(2)
		return
	var spec := {}
	if not spec_path.is_empty():
		var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(spec_path))
		if not parsed is Dictionary:
			printerr("spec %s isn't a JSON object" % spec_path)
			quit(2)
			return
		spec = parsed

	var source := source_arg if not source_arg.is_empty() else asset
	var source_path := ProjectSettings.globalize_path(source) if source.begins_with("res://") else source
	var source_state: GLTFState = null
	var source_root: Node = null
	if source.get_extension().to_lower() in ["glb", "gltf"]:
		source_state = GLTFState.new()
		if GLTFDocument.new().append_from_file(source_path, source_state) != OK:
			printerr("couldn't parse %s as glTF" % source_path)
			source_state = null

	var root: Node = null
	if runtime or not asset.begins_with("res://"):
		if source_state != null:
			source_root = GLTFDocument.new().generate_scene(source_state)
			root = source_root
	else:
		var packed := load(asset) as PackedScene
		if packed != null:
			root = packed.instantiate()
	if root != null:
		get_root().add_child(root)
		await process_frame

	var check := ImportCheck.new(spec)
	check.run(root, source_state)
	var title := asset.get_file() + (" (runtime glTF load)" if runtime or not asset.begins_with("res://") else " (imported)")
	print(check.report_text(title))
	if not json_path.is_empty():
		var file := FileAccess.open(json_path, FileAccess.WRITE)
		if file != null:
			file.store_string(JSON.stringify(check.report_dict(title), "\t"))
	if root != null:
		root.queue_free()
		await process_frame
	var bad := check.failed() or (strict and check.count(ImportCheck.WARN) > 0)
	quit(1 if bad else 0)
