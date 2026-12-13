extends SceneTree
## Renders frames of one animation clip from a model scene into a single PNG strip, so a clip can be
## eyeballed without opening the editor. Needs a renderer (not --headless); in a container use Xvfb:
##
##   xvfb-run -a "$GODOT" --rendering-method gl_compatibility --rendering-driver opengl3 --path . \
##       --script res://tools/art/capture_clip.gd -- --scene=res://assets/characters/wolf_pipeline/wolf_pipeline_model.tscn \
##       --clip=walk --frames=6 --out=/tmp/walk_strip.png
##
## The camera looks at the model's side (from +X), framed on its mesh bounds. Each frame seeks the
## AnimationPlayer to an even step through the clip, so the strip shows one full cycle.

const CELL := Vector2i(320, 320)


func _initialize() -> void:
	var args := {}
	for a in OS.get_cmdline_user_args():
		var kv := a.trim_prefix("--").split("=", true, 1)
		args[kv[0]] = kv[1] if kv.size() > 1 else ""
	var scene_path: String = args.get("scene", "res://assets/characters/wolf_pipeline/wolf_pipeline_model.tscn")
	var clip := StringName(args.get("clip", "walk"))
	var count := int(args.get("frames", "6"))
	var out: String = args.get("out", "/tmp/clip_strip.png")
	_run.call_deferred(scene_path, clip, count, out)


func _run(scene_path: String, clip: StringName, count: int, out: String) -> void:
	get_root().size = CELL
	var stage := Node3D.new()
	get_root().add_child(stage)
	var env := WorldEnvironment.new()
	env.environment = Environment.new()
	env.environment.background_mode = Environment.BG_COLOR
	env.environment.background_color = Color(0.55, 0.62, 0.7)
	env.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.environment.ambient_light_color = Color(0.6, 0.6, 0.65)
	stage.add_child(env)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-50, 35, 0)
	stage.add_child(sun)
	var ground := MeshInstance3D.new()
	ground.mesh = PlaneMesh.new()
	(ground.mesh as PlaneMesh).size = Vector2(6, 6)
	stage.add_child(ground)

	var model: Node3D = (load(scene_path) as PackedScene).instantiate()
	stage.add_child(model)
	var player := model.find_child("AnimationPlayer", true, false) as AnimationPlayer
	if player == null or not player.has_animation(clip):
		push_error("capture_clip: no AnimationPlayer with clip %s in %s" % [clip, scene_path])
		quit(1)
		return
	var box := AABB()
	var first := true
	for m: MeshInstance3D in model.find_children("*", "MeshInstance3D", true, false):
		var b := m.global_transform * m.get_aabb()
		box = b if first else box.merge(b)
		first = false
	var cam := Camera3D.new()
	cam.fov = 40.0
	stage.add_child(cam)
	var centre := box.get_center()
	var reach := box.size.length() * 1.3
	cam.look_at_from_position(centre + Vector3(reach, reach * 0.25, reach * 0.15), centre)

	var strip := Image.create(CELL.x * count, CELL.y, false, Image.FORMAT_RGBA8)
	var length := player.get_animation(clip).length
	player.play(clip)
	for i in count:
		player.seek(length * i / count, true)
		player.pause()
		await process_frame
		await RenderingServer.frame_post_draw
		var shot := get_root().get_texture().get_image()
		shot.convert(Image.FORMAT_RGBA8)
		strip.blit_rect(shot, Rect2i(Vector2i.ZERO, CELL), Vector2i(CELL.x * i, 0))
	var err := strip.save_png(out)
	print("capture_clip: %s %s, %d frames over %.3f s -> %s (%s)" % [scene_path.get_file(), clip, count, length, out, error_string(err)])
	quit(0 if err == OK else 1)
