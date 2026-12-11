#!/usr/bin/env bash
# Checks a Blender-exported .glb/.gltf the way Godot 4 sees it after import: scale, up axis,
# pivot, leftover transforms, materials and textures, skeleton, blend shapes, animation clips,
# loops and loop seams. Prints a PASS/WARN/FAIL report and exits 1 if anything failed.
#
#   bash tools/import_check.sh <file.glb> [--spec=<spec.json>] [--json=<report.json>] [--strict]
#   bash tools/import_check.sh res://assets/characters/grunt/grunt.glb   # already in this project
#
# A file outside this project is copied (with its .import sidecar, if any, so your import
# settings apply; a .gltf brings its whole folder for the .bin and textures) into a scratch
# Godot project under $TMPDIR, imported headless with the real importer, then checked. The
# game project is never touched. Specs: tools/import_check/specs/*.json; details in
# tools/import_check/README.md.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
godot="${GODOT:-$(bash "$repo/tools/ci/install_godot.sh")}"

asset=""
args=()
for arg in "$@"; do
	case "$arg" in
		--spec=*) args+=("--spec=$(realpath "${arg#--spec=}")") ;;
		--json=*) out="${arg#--json=}"; args+=("--json=$(realpath -m "$out")") ;;
		--*) args+=("$arg") ;;
		*) asset="$arg" ;;
	esac
done
if [ -z "$asset" ]; then
	sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
	exit 2
fi

if [[ "$asset" == res://* ]]; then
	exec "$godot" --headless --path "$repo" --script res://tools/import_check/run.gd -- "$asset" "${args[@]}"
fi

src="$(realpath "$asset")"
[ -f "$src" ] || { echo "ERROR: $asset not found" >&2; exit 2; }
work="$(mktemp -d "${TMPDIR:-/tmp}/import_check.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/asset" "$work/tools/import_check"
cat > "$work/project.godot" <<'EOF'
config_version=5

[application]
config/name="import_check"
EOF
cp "$repo/tools/import_check/import_check.gd" "$repo/tools/import_check/run.gd" "$work/tools/import_check/"
name="$(basename "$src")"
case "${name,,}" in
	*.gltf) cp -r "$(dirname "$src")/." "$work/asset/" ;;
	*.glb) cp "$src" "$work/asset/"; [ -f "$src.import" ] && cp "$src.import" "$work/asset/" ;;
	*) echo "ERROR: expected a .glb or .gltf, got $name" >&2; exit 2 ;;
esac

# --import exits 0 even when an import fails; the checker reports a scene that won't load.
if ! "$godot" --headless --path "$work" --import >"$work/import.log" 2>&1; then
	echo "WARNING: Godot's import returned an error; log follows" >&2
fi
if grep -qE "^(ERROR|SCRIPT ERROR)" "$work/import.log"; then
	echo "Godot import errors:"
	grep -E -A1 "^(ERROR|SCRIPT ERROR)" "$work/import.log" | sed 's/^/  /'
fi
"$godot" --headless --path "$work" --script res://tools/import_check/run.gd -- "res://asset/$name" "${args[@]}"
