extends "res://tests/test_case.gd"
## End-to-end check on the Blender pipeline wolf (game-dev-starter-kit pipeline3d: build_lowpoly_creature
## -> quadruped_rig -> export_for_godot, driven over blender-mcp). It proves the exported GLB imports
## with an AnimationPlayer whose walk clip loops and actually moves the legs, and that the wrapper scene
## (wolf_pipeline_model.tscn) fixes the two things the raw export gets wrong for this game: it faces +Z
## (the game's mobs face -Z) and it's about 1.6x the placeholder wolf's size.

const GLB := "res://assets/characters/wolf_pipeline/wolf_pipeline.glb"
const MODEL := "res://assets/characters/wolf_pipeline/wolf_pipeline_model.tscn"
## Clips quadruped_rig.py keys, with their lengths in seconds (frames / 30).
const CLIPS := {&"idle": 2.5, &"walk": 0.8333, &"attack": 1.7, &"death": 1.3333}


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
	check_eq(player.get_animation(&"walk").loop_mode, Animation.LOOP_LINEAR, "walk loop mode")
	check_eq(player.get_animation(&"idle").loop_mode, Animation.LOOP_LINEAR, "idle loop mode")
	check_eq(player.get_animation(&"death").loop_mode, Animation.LOOP_NONE, "death loop mode")


func test_walk_moves_the_legs_and_closes_its_loop() -> void:
	var root: Node3D = add_to_stage((load(GLB) as PackedScene).instantiate())
	var parts := _rig(root)
	var player := parts[0] as AnimationPlayer
	var skeleton := parts[1] as Skeleton3D
	var walk := player.get_animation(&"walk")
	player.play(&"walk")
	var sample := func(t: float, bone: String) -> Quaternion:
		player.seek(t, true)
		return skeleton.get_bone_pose_rotation(skeleton.find_bone(bone))
	for bone in ["upperarm.L", "thigh.R"]:
		var start: Quaternion = sample.call(0.0, bone)
		var swing := 0.0                                 # widest angle away from the first frame
		for i in range(1, 8):
			swing = maxf(swing, start.angle_to(sample.call(walk.length * i / 8.0, bone)))
		var end: Quaternion = sample.call(walk.length - 0.0001, bone)
		check(swing > deg_to_rad(10.0), "%s barely turns during the walk (%.1f deg)" % [bone, rad_to_deg(swing)])
		check(start.angle_to(end) < deg_to_rad(2.0), "%s pops at the loop seam (%.1f deg)" % [bone, rad_to_deg(start.angle_to(end))])
	# Played in real time it keeps going past its length (loops) instead of stopping.
	player.play(&"walk")
	await seconds(walk.length * 1.5)
	check(player.is_playing() and player.current_animation == &"walk", "walk stopped instead of looping")


func test_wrapper_faces_minus_z_at_game_scale() -> void:
	var model: Node3D = add_to_stage((load(MODEL) as PackedScene).instantiate())
	var skeleton := _rig(model)[1] as Skeleton3D
	var to_model := model.global_transform.affine_inverse() * skeleton.global_transform
	var head := to_model * skeleton.get_bone_global_rest(skeleton.find_bone("head")).origin
	var pelvis := to_model * skeleton.get_bone_global_rest(skeleton.find_bone("pelvis")).origin
	check(head.z < pelvis.z, "the head should be toward -Z (head z %.2f, pelvis z %.2f)" % [head.z, pelvis.z])
	var mesh := model.find_children("*", "MeshInstance3D", true, false)[0] as MeshInstance3D
	var box := (model.global_transform.affine_inverse() * mesh.global_transform) * mesh.get_aabb()
	# The placeholder wolf's hurtbox is 1.15 m long and 0.65 m tall.
	check_near(box.size.z, 1.11, 0.1, "body length (m)")
	check_near(box.size.y, 0.65, 0.1, "height (m)")
	check_near(box.position.y, 0.0, 0.02, "feet on the ground (min y)")
