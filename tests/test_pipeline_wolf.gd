extends "res://tests/test_case.gd"
## End-to-end check on the Blender pipeline wolf (game-dev-starter-kit pipeline3d: build_lowpoly_creature
## -> quadruped_rig -> export_for_godot, driven over blender-mcp), which is the wolf in scenes/mobs/wolf.tscn.
## It proves the exported GLB imports with every clip wolf.gd plays, that the cycles loop and actually move
## the legs, that the bite's jaw shuts inside the AttackData's active window, and that the wrapper scene
## (wolf_pipeline_model.tscn, inheriting the GLB) fixes the two things the raw export gets wrong for this
## game: it faces +Z (the game's mobs face -Z) and it's about 1.6x the size of the wolf's collision.

const GLB := "res://assets/characters/wolf_pipeline/wolf_pipeline.glb"
const MODEL := "res://assets/characters/wolf_pipeline/wolf_pipeline_model.tscn"
const BITE := "res://resources/combat/wolf_bite.tres"
## The clips wolf.gd plays, with the lengths quadruped_rig.py keys them at (frames / 30).
const CLIPS := {&"idle": 2.5, &"walk": 0.8333, &"run": 0.5, &"bite": 0.9, &"hurt": 0.3667, &"death": 1.3333}


func _rig(root: Node) -> Array:
	var player := root.find_child("AnimationPlayer", true, false) as AnimationPlayer
	var skeleton := root.find_children("*", "Skeleton3D", true, false)[0] as Skeleton3D
	return [player, skeleton]


func test_glb_imports_with_all_clips() -> void:
	var root: Node3D = add_to_stage((load(GLB) as PackedScene).instantiate())
	var parts := _rig(root)
	var player := parts[0] as AnimationPlayer
	var skeleton := parts[1] as Skeleton3D
	if not check(player != null and skeleton != null, "no AnimationPlayer or Skeleton3D in the GLB"):
		return
	check_eq(skeleton.get_bone_count(), 39, "bones (31 deform + 8 volume helpers)")
	for clip: StringName in CLIPS:
		if not check(player.has_animation(clip), "missing clip %s" % clip):
			continue
		check_near(player.get_animation(clip).length, CLIPS[clip], 0.01, "%s length" % clip)
	# glTF has no loop flag; the .import file's _subresources sets it for the cycles.
	for clip: StringName in [&"idle", &"walk", &"run"]:
		check_eq(player.get_animation(clip).loop_mode, Animation.LOOP_LINEAR, "%s loop mode" % clip)
	for clip: StringName in [&"bite", &"hurt", &"death"]:
		check_eq(player.get_animation(clip).loop_mode, Animation.LOOP_NONE, "%s loop mode" % clip)
	var bite := load(BITE) as AttackData
	check_near(player.get_animation(bite.animation).length, bite.duration, 0.02, "bite clip vs AttackData duration")


func test_cycles_move_the_legs_and_close_their_loops() -> void:
	var root: Node3D = add_to_stage((load(GLB) as PackedScene).instantiate())
	var parts := _rig(root)
	var player := parts[0] as AnimationPlayer
	var skeleton := parts[1] as Skeleton3D
	for clip: StringName in [&"walk", &"run"]:
		_check_cycle(player, skeleton, clip)
	# Played in real time the walk keeps going past its length (loops) instead of stopping.
	var walk := player.get_animation(&"walk")
	player.play(&"walk")
	await seconds(walk.length * 1.5)
	check(player.is_playing() and player.current_animation == &"walk", "walk stopped instead of looping")


func _check_cycle(player: AnimationPlayer, skeleton: Skeleton3D, clip: StringName) -> void:
	var walk := player.get_animation(clip)
	player.play(clip)
	var sample := func(t: float, bone: String) -> Quaternion:
		player.seek(t, true)
		return skeleton.get_bone_pose_rotation(skeleton.find_bone(bone))
	for bone in ["upperarm.L", "thigh.R"]:
		var start: Quaternion = sample.call(0.0, bone)
		var swing := 0.0                                 # widest angle away from the first frame
		for i in range(1, 8):
			swing = maxf(swing, start.angle_to(sample.call(walk.length * i / 8.0, bone)))
		var end: Quaternion = sample.call(walk.length - 0.0001, bone)
		check(swing > deg_to_rad(10.0), "%s barely turns during %s (%.1f deg)" % [bone, clip, rad_to_deg(swing)])
		check(start.angle_to(end) < deg_to_rad(2.0), "%s pops at the %s loop seam (%.1f deg)" % [bone, clip, rad_to_deg(start.angle_to(end))])


func test_bite_jaw_shuts_inside_the_hit_window() -> void:
	var root: Node3D = add_to_stage((load(GLB) as PackedScene).instantiate())
	var parts := _rig(root)
	var player := parts[0] as AnimationPlayer
	var skeleton := parts[1] as Skeleton3D
	var bite := load(BITE) as AttackData
	var jaw := skeleton.find_bone("jaw")
	player.play(bite.animation)
	var opening := func(t: float) -> float:
		player.seek(t, true)
		return rad_to_deg(skeleton.get_bone_pose_rotation(jaw).angle_to(skeleton.get_bone_rest(jaw).basis.get_rotation_quaternion()))
	var widest := 0.0
	var widest_at := 0.0
	for i in 28:
		var t := bite.duration * i / 27.0
		var a: float = opening.call(t)
		if a > widest:
			widest = a
			widest_at = t
	check(widest > 20.0, "the jaw barely opens in the bite (%.1f deg)" % widest)
	check(widest_at < bite.active_start, "the jaw should be open before the hit window (widest at %.2f s)" % widest_at)
	var shut_at := -1.0
	for i in 28:
		var t := bite.duration * i / 27.0
		if t > widest_at and opening.call(t) < 3.0:
			shut_at = t
			break
	check(shut_at >= bite.active_start - 0.04 and shut_at <= bite.active_end,
		"the jaw shuts at %.2f s, outside the hit window %.2f-%.2f s" % [shut_at, bite.active_start, bite.active_end])


func test_wrapper_faces_minus_z_at_game_scale() -> void:
	var model: Node3D = add_to_stage((load(MODEL) as PackedScene).instantiate())
	var skeleton := _rig(model)[1] as Skeleton3D
	# The wrapper's own root carries the turn and scale, so measure in its parent's (the stage's) space.
	var head := skeleton.global_transform * skeleton.get_bone_global_rest(skeleton.find_bone("head")).origin
	var pelvis := skeleton.global_transform * skeleton.get_bone_global_rest(skeleton.find_bone("pelvis")).origin
	check(head.z < pelvis.z, "the head should be toward -Z (head z %.2f, pelvis z %.2f)" % [head.z, pelvis.z])
	var mesh := model.find_children("*", "MeshInstance3D", true, false)[0] as MeshInstance3D
	var box := mesh.global_transform * mesh.get_aabb()
	# The wolf's hurtbox is 1.15 m long and 0.65 m tall (scenes/mobs/wolf.tscn).
	check_near(box.size.z, 1.11, 0.1, "body length (m)")
	check_near(box.size.y, 0.65, 0.1, "height (m)")
	check_near(box.position.y, 0.0, 0.02, "feet on the ground (min y)")
