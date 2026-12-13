extends RefCounted
## Validates a Blender-exported glTF/GLB as Godot 4 sees it after import, and reports each
## finding as PASS, WARN or FAIL. It checks what the Blender → Godot export checklist
## (tools/import_check/README.md) says goes wrong most often:
##
##   load        the imported scene instantiates and holds at least one mesh
##   transforms  mesh, armature and group nodes carry no leftover rotation or scale
##               (Ctrl+A not applied in Blender, or the wrong up axis on export)
##   scale       rest-pose bounds are a plausible size in metres, or inside spec.height and
##               spec.length (z extent): size it against the game's collision, not the world
##   facing      with spec.forward ("-z" or "+z"), the head bone is on that side of the hips
##   pivot       the origin sits at the base: lowest point on y = 0, centred in x/z
##   up_axis     the model is never mostly below the floor, and with spec.upright (people,
##               trees, props that stand) height isn't its smallest side
##   materials   every surface has a material; textures load; textures present in the file
##               survive the import; plain white materials are flagged
##   skeleton    bone count (spec.max_bones), skins bound to a real Skeleton3D, bones no skin
##               uses (control and IK bones that should have Deform off)
##   blend_shapes  shape keys in the file arrive as blend shapes (spec.blend_shapes)
##   animations  required clips present (spec.animations), none dropped from the file, length
##               above zero, every track resolves to a node or bone, loops where intended
##               (spec.loops, or cyclic-sounding names), loop seams close, root motion noted
##   budget      triangle count under spec.max_triangles
##
## Usage: `ImportCheck.new(spec).run(scene_root, source_state)` with the scene root already
## inside the tree (global transforms are read). Size, pivot and facing include the root's own
## transform, so pass an inherited wrapper scene (.tscn) to check what the game uses; the
## transforms check skips the root for the same reason. `source_state` is an optional GLTFState of
## the same file, used to tell what the import dropped. Read `results` and `failed()`.
## CLI: tools/import_check.sh (stages a copy into a scratch project, imports, runs run.gd).

const PASS := "PASS"
const WARN := "WARN"
const FAIL := "FAIL"

## Clip names that usually should loop when spec.loops isn't given.
const CYCLIC_WORDS: Array[String] = ["idle", "walk", "run", "jog", "sprint", "loop", "cycle", "swim", "fly", "breath"]
## Bone names that usually mean a control or IK bone, not a deform bone.
const CONTROL_WORDS: Array[String] = ["ik", "ctrl", "control", "mch", "pole", "target", "helper", "_vis"]
## Tolerances. A spec can override any of these by name.
const DEFAULTS := {
	"transform_epsilon": 0.001,     # leftover scale/rotation below this is float noise
	"floor_tolerance": 0.02,        # metres, or 2 % of the height when that's larger
	"centre_tolerance": 0.25,       # fraction of the x/z size the bounds' centre may sit off origin
	"min_size": 0.05,               # metres: smaller than this, scale was probably not applied
	"max_size": 30.0,               # metres: larger, it was probably exported in centimetres
	"seam_degrees": 4.0,            # rotation jump between a loop's first and last frame
	"seam_metres": 0.02,            # position jump, same
}

## Spec keys (all optional): height [min, max], upright bool, max_bones int, surfaces int,
## animations [names], loops [names], no_loops [names], blend_shapes int, max_triangles int,
## plus any key of DEFAULTS.
var spec: Dictionary
## [{level, check, message}] in the order they were found.
var results: Array[Dictionary] = []
## Facts the report prints as a summary (sizes, counts, clip list).
var facts: Dictionary = {}


func _init(check_spec: Dictionary = {}) -> void:
	spec = DEFAULTS.duplicate()
	spec.merge(check_spec, true)


func failed() -> bool:
	return results.any(func(r: Dictionary) -> bool: return r.level == FAIL)


func count(level: String) -> int:
	return results.filter(func(r: Dictionary) -> bool: return r.level == level).size()


func add(level: String, check: String, message: String) -> void:
	results.append({"level": level, "check": check, "message": message})


## Runs every check on `root`. Returns self for chaining.
func run(root: Node, source_state: GLTFState = null) -> RefCounted:
	if root == null:
		add(FAIL, "load", "the imported scene did not load or instantiate")
		return self
	var meshes: Array[MeshInstance3D] = []
	var players: Array[AnimationPlayer] = []
	var skeletons: Array[Skeleton3D] = []
	_collect(root, meshes, players, skeletons)
	facts.nodes = _count_nodes(root)
	if meshes.is_empty():
		add(FAIL, "load", "no MeshInstance3D in the imported scene")
	else:
		add(PASS, "load", "%d mesh node(s), %d skeleton(s), %d AnimationPlayer(s)" % [meshes.size(), skeletons.size(), players.size()])
	_check_transforms(root, meshes, skeletons)
	if not meshes.is_empty():
		var bounds := _bounds(root, meshes)
		facts.bounds = bounds
		_check_scale(bounds)
		_check_pivot(bounds)
		_check_up_axis(bounds)
		_check_materials(meshes, source_state)
		_check_budget(meshes)
		_check_blend_shapes(meshes, source_state)
	_check_skeletons(meshes, skeletons)
	_check_facing(root, skeletons)
	_check_animations(players, source_state)
	return self


# --- Collection ----------------------------------------------------------------------------

func _collect(node: Node, meshes: Array[MeshInstance3D], players: Array[AnimationPlayer], skeletons: Array[Skeleton3D]) -> void:
	if node is MeshInstance3D and (node as MeshInstance3D).mesh != null:
		meshes.append(node)
	elif node is AnimationPlayer:
		players.append(node)
	elif node is Skeleton3D:
		skeletons.append(node)
	for child in node.get_children():
		_collect(child, meshes, players, skeletons)


func _count_nodes(node: Node) -> int:
	var total := 1
	for child in node.get_children():
		total += _count_nodes(child)
	return total


## Measurements are in the space the root is placed in, so a wrapper scene whose root carries
## a turn and a scale (an inherited scene of the GLB) is measured as the game will see it.
func _parent_inverse(root: Node) -> Transform3D:
	var parent := root.get_parent()
	return (parent as Node3D).global_transform.affine_inverse() if parent is Node3D else Transform3D.IDENTITY


## Rest-pose bounds of every mesh in the root's parent space (skinned meshes use their bind pose).
func _bounds(root: Node, meshes: Array[MeshInstance3D]) -> AABB:
	var root_inverse := _parent_inverse(root)
	var bounds := AABB()
	var first := true
	for mesh in meshes:
		var box := root_inverse * mesh.global_transform * mesh.get_aabb()
		bounds = box if first else bounds.merge(box)
		first = false
	return bounds


# --- Transforms, scale, pivot, up axis -----------------------------------------------------

## Mesh, armature and plain group nodes should have identity rotation and unit scale: Godot
## keeps whatever Blender didn't apply, and it compounds with every parent/child offset.
func _check_transforms(root: Node, meshes: Array[MeshInstance3D], skeletons: Array[Skeleton3D]) -> void:
	var eps: float = spec.transform_epsilon
	var offenders: PackedStringArray = []
	var checked := 0
	var nodes: Array[Node3D] = []
	for mesh in meshes:
		nodes.append(mesh)
	for skeleton in skeletons:
		nodes.append(skeleton)
	for node in nodes:
		# Walk up to the scene root so an unapplied parent (the armature object) is caught too.
		var current: Node = node
		while current != null and current != root:
			if current is Node3D and not (current is BoneAttachment3D):
				var t := (current as Node3D).transform
				var scale := t.basis.get_scale()
				var label := str(root.get_path_to(current))
				var scale_error := (scale - Vector3.ONE).abs()
				if scale_error[scale_error.max_axis_index()] > eps:
					offenders.append("%s scale %s" % [label, _v(scale)])
				var euler := t.basis.orthonormalized().get_euler()
				if euler.abs()[euler.abs().max_axis_index()] > eps:
					offenders.append("%s rotation %s°" % [label, _v(euler * (180.0 / PI))])
				checked += 1
			current = current.get_parent()
	var unique := _unique(offenders)
	if unique.is_empty():
		add(PASS, "transforms", "%d mesh/armature node(s) have identity rotation and unit scale" % checked)
	else:
		add(WARN, "transforms", "leftover transforms (apply rotation and scale in Blender, Ctrl+A): %s" % ", ".join(_first(unique, 6)))


func _check_scale(bounds: AABB) -> void:
	var size := bounds.size
	facts.size = size
	var height_range: Variant = spec.get("height")
	if height_range is Array and (height_range as Array).size() == 2:
		var lo := float(height_range[0])
		var hi := float(height_range[1])
		if size.y < lo or size.y > hi:
			add(FAIL, "scale", "height %.3f m is outside the expected %.2f–%.2f m" % [size.y, lo, hi])
		else:
			add(PASS, "scale", "height %.3f m within %.2f–%.2f m (size %s m)" % [size.y, lo, hi, _v(size)])
	var length_range: Variant = spec.get("length")
	if length_range is Array and (length_range as Array).size() == 2:
		var short := float(length_range[0])
		var long := float(length_range[1])
		if size.z < short or size.z > long:
			add(FAIL, "scale", "length (z) %.3f m is outside the expected %.2f–%.2f m" % [size.z, short, long])
		else:
			add(PASS, "scale", "length (z) %.3f m within %.2f–%.2f m" % [size.z, short, long])
	if height_range != null or length_range != null:
		return
	var largest := size[size.max_axis_index()]
	if largest < float(spec.min_size):
		add(WARN, "scale", "largest dimension is %.4f m: scale probably not applied, or exported too small" % largest)
	elif largest > float(spec.max_size):
		add(WARN, "scale", "largest dimension is %.1f m: probably exported in centimetres (unit scale 0.01)" % largest)
	else:
		add(PASS, "scale", "size %s m (no height range in the spec, so only a sanity check)" % _v(size))


func _check_pivot(bounds: AABB) -> void:
	var tolerance := maxf(float(spec.floor_tolerance), bounds.size.y * 0.02)
	var floor_y := bounds.position.y
	if absf(floor_y) > tolerance:
		add(WARN, "pivot", "lowest point is at y = %.3f m, not on the floor (put the origin at the base centre)" % floor_y)
	else:
		add(PASS, "pivot", "lowest point at y = %.3f m" % floor_y)
	var centre := bounds.get_center()
	var off_x := absf(centre.x) / maxf(bounds.size.x, 0.001)
	var off_z := absf(centre.z) / maxf(bounds.size.z, 0.001)
	if maxf(off_x, off_z) > float(spec.centre_tolerance):
		add(WARN, "pivot", "bounds centre is (%.3f, %.3f) m off the origin in x/z; origin isn't centred under the model" % [centre.x, centre.z])
	else:
		add(PASS, "pivot", "origin is centred under the model (bounds centre x %.3f, z %.3f m)" % [centre.x, centre.z])


func _check_up_axis(bounds: AABB) -> void:
	var size := bounds.size
	if bounds.end.y <= 0.0 or bounds.get_center().y < -0.25 * size.y:
		add(FAIL, "up_axis", "the model sits mostly below y = 0: upside down, or the wrong up axis on export")
		return
	if spec.get("upright", false) and size.y <= minf(size.x, size.z) + 0.001:
		add(FAIL, "up_axis", "upright asset is no taller (%.2f m) than its smallest side %s: lying down, check +Y Up on export" % [size.y, _v(size)])
		return
	add(PASS, "up_axis", "stands above the floor (top at y = %.3f m)" % bounds.end.y)


# --- Materials and textures ----------------------------------------------------------------

func _check_materials(meshes: Array[MeshInstance3D], source_state: GLTFState) -> void:
	var surfaces := 0
	var missing: PackedStringArray = []
	var white: PackedStringArray = []
	var broken: PackedStringArray = []
	var textured := 0
	var names: PackedStringArray = []
	for mesh in meshes:
		for i in mesh.mesh.get_surface_count():
			surfaces += 1
			var material := mesh.get_active_material(i)
			var where := "%s surface %d" % [mesh.name, i]
			if material == null:
				missing.append(where)
				continue
			names.append(material.resource_name if not material.resource_name.is_empty() else where)
			var textures := _textures(material)
			if not textures.is_empty():
				textured += 1
			for slot: String in textures:
				var texture: Texture2D = textures[slot]
				if texture.get_width() <= 0 or texture.get_height() <= 0:
					broken.append("%s %s" % [where, slot])
			if material is BaseMaterial3D:
				var base := material as BaseMaterial3D
				if base.albedo_texture == null and base.albedo_color.is_equal_approx(Color.WHITE):
					white.append(where)
	facts.surfaces = surfaces
	facts.materials = _unique(names)
	if not missing.is_empty():
		add(FAIL, "materials", "surfaces with no material: %s" % ", ".join(_first(missing, 6)))
	else:
		add(PASS, "materials", "%d surface(s), all with a material: %s" % [surfaces, ", ".join(_first(_unique(names), 8))])
	var expected_surfaces: Variant = spec.get("surfaces")
	if expected_surfaces != null and int(expected_surfaces) != surfaces:
		add(FAIL, "materials", "%d surfaces, expected %d (unused material slots become extra surfaces)" % [surfaces, int(expected_surfaces)])
	if not white.is_empty():
		add(WARN, "materials", "plain white, untextured: %s (a custom Blender node chain that didn't export?)" % ", ".join(_first(white, 6)))
	if not broken.is_empty():
		add(FAIL, "textures", "textures that didn't load: %s" % ", ".join(_first(broken, 6)))
	var file_images := source_state.get_images().size() if source_state != null else -1
	if file_images > 0 and textured == 0:
		add(FAIL, "textures", "the file has %d image(s) but no imported material uses a texture" % file_images)
	elif textured > 0:
		add(PASS, "textures", "%d material(s) textured, all textures load" % textured)
	elif file_images == 0:
		add(PASS, "textures", "no textures in the file (colour-only materials)")


func _textures(material: Material) -> Dictionary:
	var found := {}
	if material is BaseMaterial3D:
		var base := material as BaseMaterial3D
		for slot in BaseMaterial3D.TEXTURE_MAX:
			var texture := base.get_texture(slot)
			if texture != null:
				found["texture %d" % slot] = texture
	elif material is ShaderMaterial:
		var shader_material := material as ShaderMaterial
		if shader_material.shader != null:
			for uniform in shader_material.shader.get_shader_uniform_list():
				var value: Variant = shader_material.get_shader_parameter(uniform.name)
				if value is Texture2D:
					found[str(uniform.name)] = value
	return found


func _check_budget(meshes: Array[MeshInstance3D]) -> void:
	var triangles := 0
	for mesh in meshes:
		for i in mesh.mesh.get_surface_count():
			var arrays := mesh.mesh.surface_get_arrays(i)
			var indices: Variant = arrays[Mesh.ARRAY_INDEX]
			if indices is PackedInt32Array and not (indices as PackedInt32Array).is_empty():
				triangles += (indices as PackedInt32Array).size() / 3
			else:
				triangles += (arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array).size() / 3
	facts.triangles = triangles
	var limit: Variant = spec.get("max_triangles")
	if limit != null and triangles > int(limit):
		add(FAIL, "budget", "%d triangles, over the %d budget" % [triangles, int(limit)])
	else:
		add(PASS, "budget", "%d triangles%s" % [triangles, "" if limit == null else " (budget %d)" % int(limit)])


func _check_blend_shapes(meshes: Array[MeshInstance3D], source_state: GLTFState) -> void:
	var imported := 0
	for mesh in meshes:
		if mesh.mesh is ArrayMesh:
			imported += (mesh.mesh as ArrayMesh).get_blend_shape_count()
	var in_file := 0
	if source_state != null:
		for gltf_mesh in source_state.get_meshes():
			if gltf_mesh.mesh != null:
				in_file += gltf_mesh.mesh.get_blend_shape_count()
	facts.blend_shapes = imported
	var expected: Variant = spec.get("blend_shapes")
	if in_file > 0 and imported == 0:
		add(FAIL, "blend_shapes", "the file has %d shape key(s) but none arrived as blend shapes" % in_file)
	elif expected != null and imported < int(expected):
		add(FAIL, "blend_shapes", "%d blend shape(s), expected at least %d (export with Shape Keys on)" % [imported, int(expected)])
	elif imported > 0 or expected != null:
		add(PASS, "blend_shapes", "%d blend shape(s)" % imported)


# --- Skeleton ------------------------------------------------------------------------------

func _check_skeletons(meshes: Array[MeshInstance3D], skeletons: Array[Skeleton3D]) -> void:
	var max_bones: Variant = spec.get("max_bones")
	if skeletons.is_empty():
		var skinned := meshes.filter(func(m: MeshInstance3D) -> bool: return m.skin != null)
		if not skinned.is_empty():
			add(FAIL, "skeleton", "%d skinned mesh(es) but no Skeleton3D in the scene" % skinned.size())
		elif max_bones != null:
			add(FAIL, "skeleton", "no Skeleton3D, but the spec expects a rig")
		return
	var used := {}
	var unbound: PackedStringArray = []
	for mesh in meshes:
		if mesh.skin == null:
			continue
		var skeleton := mesh.get_node_or_null(mesh.skeleton) as Skeleton3D
		if skeleton == null:
			unbound.append(str(mesh.name))
			continue
		for i in mesh.skin.get_bind_count():
			var bone := mesh.skin.get_bind_bone(i)
			if bone < 0:
				bone = skeleton.find_bone(mesh.skin.get_bind_name(i))
			if bone >= 0:
				used["%s/%d" % [skeleton.get_instance_id(), bone]] = true
	if not unbound.is_empty():
		add(FAIL, "skeleton", "skinned mesh(es) not bound to a Skeleton3D: %s" % ", ".join(unbound))
	var bone_total := 0
	var unused: PackedStringArray = []
	var control: PackedStringArray = []
	for skeleton in skeletons:
		bone_total += skeleton.get_bone_count()
		for bone in skeleton.get_bone_count():
			var bone_name := skeleton.get_bone_name(bone)
			if not used.has("%s/%d" % [skeleton.get_instance_id(), bone]) and skeleton.get_bone_children(bone).size() == 0:
				unused.append(bone_name)
			var lower := bone_name.to_lower()
			for word in CONTROL_WORDS:
				if lower.begins_with(word) or lower.ends_with(word) or lower.contains("_" + word) or lower.contains(word + "_") or lower.contains("." + word):
					control.append(bone_name)
					break
	facts.bones = bone_total
	if max_bones != null and bone_total > int(max_bones):
		add(FAIL, "skeleton", "%d bones, over the %d limit (export Deformation Bones Only?)" % [bone_total, int(max_bones)])
	else:
		add(PASS, "skeleton", "%d bone(s) in %d skeleton(s)%s" % [bone_total, skeletons.size(), "" if max_bones == null else " (limit %d)" % int(max_bones)])
	if not used.is_empty() and not unused.is_empty():
		add(WARN, "skeleton", "%d leaf bone(s) no skin uses (Deform off and Deformation Bones Only, unless they're sockets): %s" % [unused.size(), ", ".join(_first(unused, 8))])
	if not control.is_empty():
		add(WARN, "skeleton", "bones named like control/IK rig bones: %s" % ", ".join(_first(control, 8)))


# --- Facing --------------------------------------------------------------------------------

## Bone names tried, in order, for the front and the middle of the body.
const HEAD_BONES: Array[String] = ["head", "neck", "jaw"]
const HIP_BONES: Array[String] = ["pelvis", "hips", "hip", "spine", "root"]

## With spec.forward, the head must sit on the forward side of the hips. Godot's glTF import
## turns Blender's -Y forward into +Z; the kit's characters face -Z.
func _check_facing(root: Node, skeletons: Array[Skeleton3D]) -> void:
	var forward: Variant = spec.get("forward")
	if forward == null:
		return
	var sign := -1.0 if str(forward).begins_with("-") else 1.0
	var head := _bone_position(root, skeletons, spec.get("head_bones", HEAD_BONES))
	var hips := _bone_position(root, skeletons, spec.get("hip_bones", HIP_BONES))
	if head.is_empty() or hips.is_empty():
		add(WARN, "facing", "couldn't find head and hip bones to tell the facing (set head_bones / hip_bones in the spec)")
		return
	var dz: float = (head.position as Vector3).z - (hips.position as Vector3).z
	var faces := "+z" if dz > 0.0 else "-z"
	if absf(dz) < 0.01:
		add(WARN, "facing", "%s and %s are level in z; can't tell the facing" % [head.name, hips.name])
	elif signf(dz) != sign:
		add(FAIL, "facing", "faces %s (%s is %.2f m from %s in z), expected %s: turn it 180° (wrapper scene, or export with the other forward)" % [faces, head.name, dz, hips.name, forward])
	else:
		add(PASS, "facing", "faces %s (%s ahead of %s)" % [faces, head.name, hips.name])


func _bone_position(root: Node, skeletons: Array[Skeleton3D], names: Array) -> Dictionary:
	var root_inverse := _parent_inverse(root)
	for wanted in names:
		for skeleton in skeletons:
			for bone in skeleton.get_bone_count():
				var bone_name := skeleton.get_bone_name(bone)
				if bone_name.to_lower().begins_with(str(wanted).to_lower()):
					var at := root_inverse * skeleton.global_transform * skeleton.get_bone_global_rest(bone).origin
					return {"name": bone_name, "position": at}
	return {}


# --- Animations ----------------------------------------------------------------------------

func _check_animations(players: Array[AnimationPlayer], source_state: GLTFState) -> void:
	var clips := {}   # name -> [AnimationPlayer, Animation]
	for player in players:
		for clip_name in player.get_animation_list():
			if clip_name == "RESET":
				continue
			clips[clip_name] = [player, player.get_animation(clip_name)]
	var names: Array = clips.keys()
	names.sort()
	facts.animations = names
	var required: Array = spec.get("animations", [])
	_check_dropped_clips(clips, source_state)
	if clips.is_empty():
		if not required.is_empty():
			add(FAIL, "animations", "no animations imported; expected %s" % ", ".join(PackedStringArray(required)))
		return
	var missing: PackedStringArray = []
	for wanted in required:
		if not clips.has(str(wanted)):
			missing.append(str(wanted))
	if not missing.is_empty():
		add(FAIL, "animations", "missing clip(s) %s; imported: %s" % [", ".join(missing), ", ".join(PackedStringArray(names))])
	else:
		add(PASS, "animations", "%d clip(s): %s" % [names.size(), ", ".join(PackedStringArray(names))])
	var must_loop: Array = spec.get("loops", [])
	var must_not_loop: Array = spec.get("no_loops", [])
	for clip_name: String in names:
		var player: AnimationPlayer = clips[clip_name][0]
		var animation: Animation = clips[clip_name][1]
		var label := "animations/%s" % clip_name
		if animation.length <= 0.0 or animation.get_track_count() == 0:
			add(FAIL, label, "empty clip (length %.3f s, %d tracks)" % [animation.length, animation.get_track_count()])
			continue
		_check_tracks(player, animation, label)
		var loops := animation.loop_mode != Animation.LOOP_NONE
		var should_loop := must_loop.has(clip_name) or (must_loop.is_empty() and _sounds_cyclic(clip_name) and not must_not_loop.has(clip_name))
		if should_loop and not loops:
			var level := FAIL if must_loop.has(clip_name) else WARN
			add(level, label, "doesn't loop (name it '%s-loop' in Blender, or set Loop Mode in Advanced Import Settings)" % clip_name)
		elif must_not_loop.has(clip_name) and loops:
			add(FAIL, label, "loops, but the spec says it shouldn't")
		if loops or should_loop:
			_check_seam(player, animation, label)
		_check_root_motion(player, animation, label)


## Clips the file has that the import lost (all of them, with animation/import off).
func _check_dropped_clips(clips: Dictionary, source_state: GLTFState) -> void:
	if source_state == null:
		return
	var dropped: PackedStringArray = []
	for gltf_animation in source_state.get_animations():
		var original := gltf_animation.original_name if not gltf_animation.original_name.is_empty() else gltf_animation.resource_name
		if not original.is_empty() and not _has_clip(clips, original):
			dropped.append(original)
	if not dropped.is_empty():
		add(FAIL, "animations", "in the file but not imported: %s" % ", ".join(dropped))


func _has_clip(clips: Dictionary, original: String) -> bool:
	if clips.has(original):
		return true
	# Godot strips the -loop / _loop / -cycle import hints from the clip name.
	for suffix in ["-loop", "_loop", "-cycle", "_cycle"]:
		if original.to_lower().ends_with(suffix) and clips.has(original.substr(0, original.length() - suffix.length())):
			return true
	return false


func _sounds_cyclic(clip_name: String) -> bool:
	var lower := clip_name.to_lower()
	for word in CYCLIC_WORDS:
		if lower.contains(word):
			return true
	return false


## Every track must point at a node (and bone, for skeleton tracks) under the player's root.
func _check_tracks(player: AnimationPlayer, animation: Animation, label: String) -> void:
	var root := player.get_node_or_null(player.root_node)
	if root == null:
		add(FAIL, label, "AnimationPlayer root_node %s doesn't resolve" % player.root_node)
		return
	var broken: PackedStringArray = []
	for track in animation.get_track_count():
		var path := animation.track_get_path(track)
		var target := root.get_node_or_null(NodePath(path.get_concatenated_names()))
		if target == null:
			broken.append(str(path))
			continue
		var type := animation.track_get_type(track)
		var is_bone_track := type in [Animation.TYPE_POSITION_3D, Animation.TYPE_ROTATION_3D, Animation.TYPE_SCALE_3D]
		if is_bone_track and target is Skeleton3D and path.get_subname_count() > 0:
			if (target as Skeleton3D).find_bone(path.get_subname(0)) < 0:
				broken.append(str(path))
	if not broken.is_empty():
		add(FAIL, label, "%d track(s) point at nothing: %s" % [broken.size(), ", ".join(_first(broken, 5))])


## A loop whose last frame doesn't match its first hitches at the wrap.
func _check_seam(player: AnimationPlayer, animation: Animation, label: String) -> void:
	var worst_angle := 0.0
	var worst_angle_track := ""
	var worst_offset := 0.0
	var worst_offset_track := ""
	var end := animation.length
	for track in animation.get_track_count():
		if animation.track_get_key_count(track) < 2:
			continue
		match animation.track_get_type(track):
			Animation.TYPE_ROTATION_3D:
				var a := animation.rotation_track_interpolate(track, 0.0)
				var b := animation.rotation_track_interpolate(track, end)
				var angle := rad_to_deg(a.angle_to(b))
				if angle > worst_angle:
					worst_angle = angle
					worst_angle_track = str(animation.track_get_path(track))
			Animation.TYPE_POSITION_3D:
				var p := animation.position_track_interpolate(track, 0.0)
				var q := animation.position_track_interpolate(track, end)
				# Horizontal travel is root motion, not a seam; compare height only for those.
				var offset := absf(p.y - q.y) if _is_root_track(player, animation, track) else p.distance_to(q)
				if offset > worst_offset:
					worst_offset = offset
					worst_offset_track = str(animation.track_get_path(track))
	var problems: PackedStringArray = []
	if worst_angle > float(spec.seam_degrees):
		problems.append("%.1f° on %s" % [worst_angle, worst_angle_track])
	if worst_offset > float(spec.seam_metres):
		problems.append("%.3f m on %s" % [worst_offset, worst_offset_track])
	if problems.is_empty():
		add(PASS, label, "loop seam within %.1f° / %.2f m (worst %.2f°, %.3f m)" % [spec.seam_degrees, spec.seam_metres, worst_angle, worst_offset])
	else:
		add(WARN, label, "loop seam jumps %s: make the last key match the first (Cycles modifier, or copy key 1 to the end)" % "; ".join(problems))


func _is_root_track(player: AnimationPlayer, animation: Animation, track: int) -> bool:
	var path := animation.track_get_path(track)
	var root := player.get_node_or_null(player.root_node)
	if root == null or path.get_subname_count() == 0:
		return false
	var skeleton := root.get_node_or_null(NodePath(path.get_concatenated_names())) as Skeleton3D
	if skeleton == null:
		return false
	var bone := skeleton.find_bone(path.get_subname(0))
	return bone >= 0 and skeleton.get_bone_parent(bone) < 0


func _check_root_motion(player: AnimationPlayer, animation: Animation, label: String) -> void:
	for track in animation.get_track_count():
		if animation.track_get_type(track) != Animation.TYPE_POSITION_3D or not _is_root_track(player, animation, track):
			continue
		var start := animation.position_track_interpolate(track, 0.0)
		var stop := animation.position_track_interpolate(track, animation.length)
		var travel := Vector2(stop.x - start.x, stop.z - start.z).length()
		if travel > float(spec.seam_metres):
			add(WARN, label, "root bone travels %.2f m: root motion. Fine if the game extracts it, a rubber-band snap if not" % travel)
		return


# --- Report helpers ------------------------------------------------------------------------

func report_text(title: String) -> String:
	var lines := PackedStringArray()
	lines.append("Import check: %s" % title)
	for r in results:
		lines.append("  %s  %-24s %s" % [r.level, r.check, r.message])
	lines.append("%d passed, %d warnings, %d failed -> %s" % [count(PASS), count(WARN), count(FAIL), "FAIL" if failed() else "PASS"])
	return "\n".join(lines)


func report_dict(title: String) -> Dictionary:
	var size: Vector3 = facts.get("size", Vector3.ZERO)
	var safe_facts := facts.duplicate()
	safe_facts.erase("bounds")
	safe_facts["size"] = [size.x, size.y, size.z]
	return {"asset": title, "passed": not failed(), "counts": {"pass": count(PASS), "warn": count(WARN), "fail": count(FAIL)},
			"facts": safe_facts, "results": results}


static func _v(v: Vector3) -> String:
	return "(%.3f, %.3f, %.3f)" % [v.x, v.y, v.z]


static func _unique(items: PackedStringArray) -> PackedStringArray:
	var seen := {}
	var out := PackedStringArray()
	for item in items:
		if not seen.has(item):
			seen[item] = true
			out.append(item)
	return out


static func _first(items: PackedStringArray, limit: int) -> PackedStringArray:
	if items.size() <= limit:
		return items
	var out := items.slice(0, limit)
	out.append("… %d more" % (items.size() - limit))
	return out
