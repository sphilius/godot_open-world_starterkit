extends "res://tests/test_case.gd"
## The Blender → Godot import checker (tools/import_check/). A real imported character must
## pass, and hand-built scenes with the classic export mistakes (unapplied scale, origin off
## the floor, missing material, a walk that doesn't loop or hitches at the wrap, a track that
## points at a renamed bone, a missing clip) must be caught at the right level.

const ImportCheck := preload("res://tools/import_check/import_check.gd")
const GRUNT := "res://assets/characters/grunt/grunt.glb"


func _levels(check: RefCounted, name_prefix: String) -> PackedStringArray:
	var levels := PackedStringArray()
	for r: Dictionary in check.results:
		if str(r.check).begins_with(name_prefix):
			levels.append(r.level)
	return levels


func _messages(check: RefCounted) -> String:
	return "\n".join(check.results.map(func(r: Dictionary) -> String: return "%s %s %s" % [r.level, r.check, r.message]))


## A 1 m box with a material, origin at its base: the clean baseline.
func _box_asset(material := true) -> Node3D:
	var root := Node3D.new()
	var mesh := MeshInstance3D.new()
	mesh.name = "Body"
	var box := BoxMesh.new()
	box.size = Vector3(0.5, 1.0, 0.5)
	if material:
		var m := StandardMaterial3D.new()
		m.albedo_color = Color(0.4, 0.4, 0.45)
		box.material = m
	mesh.mesh = box
	mesh.position.y = 0.5
	root.add_child(mesh)
	return root


## Skeleton with a root and one child bone, an AnimationPlayer, and a "walk" clip whose
## child-bone rotation ends `seam_degrees` away from where it starts.
func _rigged_asset(seam_degrees: float, loop: bool, track_bone := "leg") -> Node3D:
	var root := _box_asset()
	var skeleton := Skeleton3D.new()
	skeleton.name = "Skeleton3D"
	skeleton.add_bone("root")
	skeleton.add_bone("leg")
	skeleton.set_bone_parent(1, 0)
	root.add_child(skeleton)
	var walk := Animation.new()
	walk.length = 1.0
	walk.loop_mode = Animation.LOOP_LINEAR if loop else Animation.LOOP_NONE
	var track := walk.add_track(Animation.TYPE_ROTATION_3D)
	walk.track_set_path(track, NodePath("Skeleton3D:" + track_bone))
	walk.rotation_track_insert_key(track, 0.0, Quaternion.IDENTITY)
	walk.rotation_track_insert_key(track, 0.5, Quaternion(Vector3.RIGHT, deg_to_rad(30.0)))
	walk.rotation_track_insert_key(track, 1.0, Quaternion(Vector3.RIGHT, deg_to_rad(seam_degrees)))
	var library := AnimationLibrary.new()
	library.add_animation("walk", walk)
	var player := AnimationPlayer.new()
	player.name = "AnimationPlayer"
	player.add_animation_library("", library)
	root.add_child(player)
	return root


func test_imported_character_passes() -> void:
	var root := (load(GRUNT) as PackedScene).instantiate()
	add_to_stage(root)
	var check: RefCounted = ImportCheck.new({"height": [1.6, 2.1]}).run(root)
	check(not check.failed(), "grunt.glb fails the import check:\n" + _messages(check))
	check_eq(check.facts.get("bones"), 65, "grunt bone count")
	check(check.count(ImportCheck.WARN) == 0, "grunt.glb warns:\n" + _messages(check))


func test_clean_asset_passes() -> void:
	var root := add_to_stage(_box_asset())
	var check: RefCounted = ImportCheck.new({"height": [0.9, 1.1]}).run(root)
	check(not check.failed() and check.count(ImportCheck.WARN) == 0, _messages(check))


func test_unapplied_scale_and_off_floor_pivot_warn() -> void:
	var root := _box_asset()
	var body := root.get_node("Body") as MeshInstance3D
	body.scale = Vector3.ONE * 100.0          # exported in centimetres, scale never applied
	body.position = Vector3(30.0, 20.0, 0.0)  # origin nowhere near the base
	add_to_stage(root)
	var check: RefCounted = ImportCheck.new().run(root)
	check(ImportCheck.WARN in _levels(check, "transforms"), "leftover scale not flagged:\n" + _messages(check))
	check(ImportCheck.WARN in _levels(check, "scale"), "100 m asset not flagged:\n" + _messages(check))
	check(ImportCheck.WARN in _levels(check, "pivot"), "pivot off the floor not flagged:\n" + _messages(check))
	var strict: RefCounted = ImportCheck.new({"height": [0.9, 1.1]}).run(root)
	check(ImportCheck.FAIL in _levels(strict, "scale"), "height outside the spec range should fail")


func test_lying_down_asset_fails_when_upright() -> void:
	var root := _box_asset()
	(root.get_node("Body") as MeshInstance3D).rotation_degrees.x = 90.0   # Z-up export
	(root.get_node("Body") as MeshInstance3D).position.y = 0.25
	add_to_stage(root)
	var check: RefCounted = ImportCheck.new({"upright": true}).run(root)
	check(ImportCheck.FAIL in _levels(check, "up_axis"), _messages(check))
	check(ImportCheck.WARN in _levels(check, "transforms"), "leftover rotation not flagged")


func test_missing_material_fails() -> void:
	var root := add_to_stage(_box_asset(false))
	var check: RefCounted = ImportCheck.new().run(root)
	check(ImportCheck.FAIL in _levels(check, "materials"), _messages(check))


func test_loop_and_seam() -> void:
	var clean: RefCounted = ImportCheck.new({"loops": ["walk"]}).run(add_to_stage(_rigged_asset(0.0, true)))
	check_eq(_levels(clean, "animations/walk"), PackedStringArray([ImportCheck.PASS]), "clean looping walk")
	var hitch: RefCounted = ImportCheck.new({"loops": ["walk"]}).run(add_to_stage(_rigged_asset(20.0, true)))
	check(ImportCheck.WARN in _levels(hitch, "animations/walk"), "20° seam not flagged:\n" + _messages(hitch))
	var no_loop_named: RefCounted = ImportCheck.new().run(add_to_stage(_rigged_asset(0.0, false)))
	check(ImportCheck.WARN in _levels(no_loop_named, "animations/walk"), "'walk' that doesn't loop should warn")
	var no_loop_spec: RefCounted = ImportCheck.new({"loops": ["walk"]}).run(add_to_stage(_rigged_asset(0.0, false)))
	check(ImportCheck.FAIL in _levels(no_loop_spec, "animations/walk"), "spec loop that doesn't loop should fail")


func test_broken_track_and_missing_clip_fail() -> void:
	var renamed: RefCounted = ImportCheck.new().run(add_to_stage(_rigged_asset(0.0, true, "leg.L")))
	check(ImportCheck.FAIL in _levels(renamed, "animations/walk"), "track to a missing bone not caught:\n" + _messages(renamed))
	var missing: RefCounted = ImportCheck.new({"animations": ["walk", "attack"]}).run(add_to_stage(_rigged_asset(0.0, true)))
	check(ImportCheck.FAIL in _levels(missing, "animations"), "missing 'attack' clip not caught")


## A rig whose head bone sits `head_z` metres from the pelvis along z.
func _quadruped(head_z: float) -> Node3D:
	var root := _box_asset()
	var skeleton := Skeleton3D.new()
	skeleton.add_bone("pelvis")
	skeleton.add_bone("head")
	skeleton.set_bone_parent(1, 0)
	skeleton.set_bone_rest(0, Transform3D(Basis.IDENTITY, Vector3(0.0, 0.5, 0.0)))
	skeleton.set_bone_rest(1, Transform3D(Basis.IDENTITY, Vector3(0.0, 0.2, head_z)))
	root.add_child(skeleton)
	return root


func test_facing_and_length() -> void:
	var backwards: RefCounted = ImportCheck.new({"forward": "-z"}).run(add_to_stage(_quadruped(0.6)))
	check(ImportCheck.FAIL in _levels(backwards, "facing"), "+Z-facing rig passed a -z spec:\n" + _messages(backwards))
	var right_way: RefCounted = ImportCheck.new({"forward": "-z"}).run(add_to_stage(_quadruped(-0.6)))
	check_eq(_levels(right_way, "facing"), PackedStringArray([ImportCheck.PASS]), "-Z-facing rig")
	var too_long: RefCounted = ImportCheck.new({"length": [0.9, 1.4]}).run(add_to_stage(_box_asset()))
	check(ImportCheck.FAIL in _levels(too_long, "scale"), "0.5 m long box passed a 0.9–1.4 m length")


func test_skin_without_skeleton_fails() -> void:
	var root := _box_asset()
	(root.get_node("Body") as MeshInstance3D).skin = Skin.new()
	var check: RefCounted = ImportCheck.new().run(add_to_stage(root))
	check(ImportCheck.FAIL in _levels(check, "skeleton"), "skinned mesh with no skeleton passed:\n" + _messages(check))


func test_wrapper_root_transform_counts() -> void:
	# An inherited scene turns a +Z-facing, too-big rig to face -Z at 0.62 scale on its root.
	var wrapper := _quadruped(0.6)
	wrapper.rotation_degrees.y = 180.0
	wrapper.scale = Vector3.ONE * 0.62
	var check: RefCounted = ImportCheck.new({"forward": "-z", "height": [0.55, 0.7]}).run(add_to_stage(wrapper))
	check_eq(_levels(check, "facing"), PackedStringArray([ImportCheck.PASS]), "wrapper turn ignored:\n" + _messages(check))
	check_eq(_levels(check, "scale"), PackedStringArray([ImportCheck.PASS]), "wrapper scale ignored:\n" + _messages(check))
	check_eq(_levels(check, "transforms"), PackedStringArray([ImportCheck.PASS]), "wrapper root flagged as leftover")
