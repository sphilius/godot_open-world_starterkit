# Import check: is this Blender export right in Godot?

Runs a `.glb` / `.gltf` through Godot 4's real importer, headless, and prints a PASS / WARN / FAIL
report. FAIL means the asset is broken or misses the spec; WARN means it's probably a Blender
export mistake worth a look. Exit code 1 on any FAIL (or any WARN with `--strict`), so it can gate CI.

```
bash tools/import_check.sh path/to/wolf.glb --spec=tools/import_check/specs/wolf.json
bash tools/import_check.sh path/to/prop.glb --json=/tmp/prop_report.json --strict
bash tools/import_check.sh res://assets/characters/grunt/grunt.glb      # already in this project
# the scene the game instances, when an inherited wrapper turns or scales the GLB:
bash tools/import_check.sh res://assets/characters/wolf_pipeline/wolf_pipeline_model.tscn \
    --source=res://assets/characters/wolf_pipeline/wolf_pipeline.glb --spec=tools/import_check/specs/wolf.json
```

Size, pivot and facing include the root's own transform, so a wrapper's turn and scale count.
Check the raw GLB to judge the Blender export, the wrapper to judge what the game gets.

A file outside the project is copied, with its `.import` sidecar if it has one (so your import
settings apply), into a scratch Godot project in `$TMPDIR`, imported, checked, and deleted. The
game project is never touched. About 4 s per asset after Godot is installed.

## What it checks

| Check | FAIL when | WARN when |
|---|---|---|
| `load` | the scene doesn't load, or has no mesh | |
| `transforms` | | a mesh, armature or group node keeps a rotation or a non-1 scale (Ctrl+A not applied, wrong up axis) |
| `scale` | height is outside `spec.height`, or z length outside `spec.length` | no spec, and the largest side is under 5 cm or over 30 m (centimetre export) |
| `pivot` | | lowest point isn't on y = 0, or the origin isn't centred under the model in x/z |
| `up_axis` | the model sits mostly below the floor; with `spec.upright`, height is its smallest side | |
| `facing` | with `spec.forward`, the head bone is on the wrong side of the hips (Blender -Y lands on Godot +Z; the kit faces -Z) | no head or hip bone to tell |
| `materials` | a surface has no material; surface count ≠ `spec.surfaces` | a plain white untextured material (a custom node chain that didn't export) |
| `textures` | a texture doesn't load; the file has images but no material got one | |
| `budget` | triangles over `spec.max_triangles` | |
| `skeleton` | bones over `spec.max_bones`; a skinned mesh isn't bound to a Skeleton3D | leaf bones no skin uses, or bones named like IK/control bones (Deform off, export Deformation Bones Only) |
| `blend_shapes` | the file has shape keys but none were imported; fewer than `spec.blend_shapes` | |
| `animations` | a `spec.animations` clip is missing; a clip in the file wasn't imported | |
| `animations/<clip>` | empty clip; a track points at a missing node or bone; a `spec.loops` clip doesn't loop; a `spec.no_loops` clip loops | a clip named like a cycle (walk, run, idle…) doesn't loop; a loop's last frame doesn't match its first (seam over 4° / 2 cm); the root bone travels (root motion) |

## Specs

A spec is a JSON object; every key is optional. See `specs/wolf.json`.

| Key | Meaning |
|---|---|
| `height` | `[min, max]` metres, rest pose |
| `length` | `[min, max]` metres along z. Size against the game's collision (hurtbox, capsule), not real life |
| `forward` | `"-z"` or `"+z"`: the way the head must point. `head_bones` / `hip_bones` override the bone names it looks for |
| `upright` | `true` for things that stand (people, trees, doors): fails if lying down |
| `surfaces` | exact surface count |
| `max_triangles`, `max_bones`, `blend_shapes` | budgets and minimums |
| `animations` | clips that must exist |
| `loops`, `no_loops` | clips that must / mustn't loop. With `loops` given, only those are checked for looping |
| `seam_degrees`, `seam_metres`, `floor_tolerance`, `centre_tolerance`, `min_size`, `max_size`, `transform_epsilon` | tolerances (defaults in `import_check.gd`) |

## The export checklist it automates

From the Blender → glTF → Godot 4 checklist. Automated items are checked here; the rest still
need eyes in Blender.

- Apply rotation and scale; origin at the base centre → `transforms`, `scale`, `pivot`, `up_axis`
- Remove unused material slots → `materials` (`spec.surfaces`)
- Principled BSDF with image textures; pack images → `materials` (white), `textures`
- Control and IK bones Deform off, Deformation Bones Only → `skeleton`
- Shape keys exported → `blend_shapes`
- Each clip its own Action, not lost → `animations` (dropped clips)
- Looping clips named `-loop` → `animations/<clip>` loop and seam checks
- Body bounce on the hips, not the root → root-motion warning
- Not checked: modifiers applied, cel shading rebuilt in Godot, alpha clip on foliage, Closest
  sampling on palette textures, baked high-poly detail.

Clips have one track per *moving* bone (Godot drops still ones), so fewer tracks than bones is
normal and isn't checked. Blender palette values are linear; Godot's albedo shows the sRGB value
(0.42 → 0.68). Both render the same.

## Using the checker from GDScript

```gdscript
const ImportCheck := preload("res://tools/import_check/import_check.gd")
var check := ImportCheck.new({"height": [1.6, 2.1]}).run(scene_root_in_tree)
print(check.report_text("grunt.glb"))
```

`tests/test_import_check.gd` covers each check.
