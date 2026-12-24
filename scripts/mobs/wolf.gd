class_name Wolf
extends CharacterBody3D
## Wandering wolf mob driven by a NavigationAgent3D on the baked NavigationRegion3D.
##
## WANDER  : every `wander_interval` seconds, walk to a random navmesh point within
##           `wander_radius` of home.
## CHASE   : the player entered the detection Area3D (10 m), so run at them and stop at
##           `chase_stop_distance`. Leaving the area drops back to WANDER.
##           With a PackDirector, only the wolf holding its attack token closes in. The others
##           prowl at their ring slot and ask for the token once their cooldown is over.
## BITE    : in range, facing the player, cooldown ready. A telegraphed wind-up (it keeps
##           tracking the player), then a lunge while the jaw Hitbox is active (AttackData
##           `bite`). Hitting the wolf during the wind-up cancels the bite.
## STAGGER : a DamageReactionComponent stagger (a landed hit, a posture break, or its bite
##           getting parried): knockback, flinch. Then it resumes and aggros. Every hit flashes.
## DEAD    : lethal hit. Plays the death animation, disables collision, sinks and frees itself.

enum State { WANDER, CHASE, BITE, STAGGER, DEAD }

@export_group("Wander")
@export var wander_radius := 15.0
@export var wander_interval := 4.0
@export var walk_speed := 2.2

@export_group("Chase")
@export var run_speed := 6.5
@export var chase_stop_distance := 1.8
## Seconds between path updates toward the moving player.
@export var repath_interval := 0.25

@export_group("Bite")
## Damage, timing and lunge of the bite (resources/combat/wolf_bite.tres).
@export var bite: AttackData
## A bite starts when the wolf is within this distance of its stop line (m).
@export var bite_range_slack := 0.3
## Random pause between bites (s).
@export var bite_cooldown := Vector2(1.4, 2.2)
## A bite opening within this distance of where the player started a dodge offers a perfect dodge.
@export var strike_reach := 3.0

@export_group("Pack")
## Paces the pack's attacks. Without one, the wolf always closes in.
@export var director: PackDirector
## Speed while circling at the ring slot, and while following up a call (m/s).
@export var prowl_speed := 3.2

@export_group("Motion")
@export var acceleration := 14.0
@export var turn_speed := 8.0

@export_group("Death")
## Seconds the body lies still after the death animation before sinking away.
@export var corpse_linger := 1.5

const _FLASH_TIME := 0.08

static var _flash_material: StandardMaterial3D

@onready var agent: NavigationAgent3D = $NavigationAgent3D
@onready var detection: Area3D = $DetectionArea
@onready var health: HealthComponent = $HealthComponent
@onready var hurtbox: Hurtbox = $Hurtbox
@onready var posture: PostureComponent = $PostureComponent
@onready var reaction: DamageReactionComponent = $DamageReaction
@onready var model: Node3D = $Model
@onready var bite_hitbox: Hitbox = $BiteHitbox
@onready var anim: AnimationPlayer = $Model/AnimationPlayer

var state := State.WANDER
var _home := Vector3.ZERO
var _target: Node3D
var _target_health: HealthComponent
var _bite_time := 0.0
var _bite_offered := false                       # this bite already offered its perfect dodge
var _bite_cooldown_left := 0.0
var _wander_timer := 0.0
var _repath_timer := 0.0
var _searching := false                          # following up the director's hint
var _meshes: Array[Node] = []


func _ready() -> void:
	_home = global_position
	_wander_timer = randf() * wander_interval         # de-sync the pack
	floor_snap_length = 0.5
	_meshes = model.find_children("*", "MeshInstance3D")
	detection.body_entered.connect(_on_detection_entered)
	detection.body_exited.connect(_on_detection_exited)
	health.damaged.connect(_on_damaged)
	health.died.connect(_on_died)
	reaction.stagger_started.connect(_on_stagger_started)
	reaction.stagger_ended.connect(_on_stagger_ended)
	bite_hitbox.source = self
	anim.play(&"idle")


func _exit_tree() -> void:
	if _director():
		_director().unregister(self)


## Where the wolf lives: the centre of its wander area.
func home() -> Vector3:
	return _home


## Go and look around `point`. It's only a wander target: the wolf still has to sense the player.
func investigate(point: Vector3) -> void:
	if state != State.WANDER:
		return
	var map := agent.get_navigation_map()
	if NavigationServer3D.map_get_iteration_id(map) == 0:
		return
	agent.target_position = NavigationServer3D.map_get_closest_point(map, point)
	_searching = true
	_wander_timer = global_position.distance_to(point) / prowl_speed + 2.0


func _physics_process(delta: float) -> void:
	if not is_on_floor():
		velocity += get_gravity() * delta
	match state:
		State.WANDER:
			_tick_wander(delta)
		State.CHASE:
			_tick_chase(delta)
		State.BITE:
			_tick_bite(delta)
		State.STAGGER:
			pass                                       # DamageReaction brakes it and ends it
	move_and_slide()
	_update_animation()


# --- States ------------------------------------------------------------------------------

func _tick_wander(delta: float) -> void:
	_wander_timer -= delta
	if _wander_timer <= 0.0:
		_wander_timer = wander_interval
		_searching = false
		_pick_wander_point()
	_steer(prowl_speed if _searching else walk_speed, delta)


func _tick_chase(delta: float) -> void:
	if not is_instance_valid(_target) or (_target_health and _target_health.is_dead):
		_enter_wander()                              # target gone or defeated: lose interest
		return
	_bite_cooldown_left -= delta
	_repath_timer -= delta
	if _director() and not _may_attack():
		_prowl(delta)
		return
	if _repath_timer <= 0.0:
		_repath_timer = repath_interval
		agent.target_position = _target.global_position
	var to_target := _target.global_position - global_position
	to_target.y = 0.0
	var gap := to_target.length() - chase_stop_distance
	if gap <= bite_range_slack:
		_steer(0.0, delta)
		_face(to_target, delta)                      # hold ground, stare down the player
		var facing := -global_basis.z
		if _bite_cooldown_left <= 0.0 and bite and facing.dot(to_target.normalized()) > 0.8:
			_start_bite()
	else:
		# Arrival: cap speed so braking at `acceleration` ends exactly at the stop distance (v = √(2·a·d)).
		_steer(minf(run_speed, sqrt(2.0 * acceleration * gap)), delta)


## Holds the director's token, or gets it now: cooldown over and already on the ring.
func _may_attack() -> bool:
	if _director().has_attack_token(self):
		return true
	var offset := _target.global_position - global_position
	offset.y = 0.0
	return _bite_cooldown_left <= 0.0 and offset.length() <= _director().ring_radius + 1.5 \
			and _director().request_attack_token(self)


## No token: head for the ring slot, then stand there and stare the player down.
func _prowl(delta: float) -> void:
	var spot := _director().get_flank_position(self, _target)
	if _repath_timer <= 0.0:
		_repath_timer = repath_interval
		agent.target_position = spot
	var to_spot := spot - global_position
	to_spot.y = 0.0
	if to_spot.length() > agent.target_desired_distance + 0.2:
		_steer(run_speed if to_spot.length() > 5.0 else prowl_speed, delta)
	else:
		_steer(0.0, delta)
		_face(_target.global_position - global_position, delta)


func _start_bite() -> void:
	state = State.BITE
	_bite_time = 0.0
	_bite_offered = false
	bite_hitbox.begin(bite)
	anim.speed_scale = 1.0
	anim.play(bite.animation, 0.08)
	anim.seek(0.0, true)


func _tick_bite(delta: float) -> void:
	_bite_time += delta
	var t := _bite_time
	var lunge_end := bite.lunge_delay + bite.lunge_duration
	if t < bite.lunge_delay:
		_steer(0.0, delta)                           # wind-up: crouch and keep tracking the target
		if is_instance_valid(_target):
			var to_target := _target.global_position - global_position
			to_target.y = 0.0
			_face(to_target, delta)
	elif t < lunge_end:
		var forward := -global_basis.z
		velocity.x = forward.x * bite.lunge_speed
		velocity.z = forward.z * bite.lunge_speed
	else:
		_steer(0.0, delta)
	var active := t >= bite.active_start and t < bite.active_end
	if active and not bite_hitbox.is_active() and not _bite_offered:
		_bite_offered = true
		_offer_perfect_dodge()
		if state != State.BITE:
			return                                   # evaded: the stagger ended the bite
	bite_hitbox.set_active(active)
	if t >= bite.duration:
		_end_bite()
		state = State.CHASE


## As the bite opens, a player who started a dodge within `strike_reach` and is early in it
## perfect-dodges it (like EnemyCombatController), even when the dash already carried them clear.
func _offer_perfect_dodge() -> void:
	if not is_instance_valid(_target):
		return
	var combat := CombatStateMachine.find_on(_target)
	if combat == null:
		return
	var gap := combat.dodge_origin() - global_position
	gap.y = 0.0
	if gap.length() <= strike_reach:
		combat.try_perfect_dodge(self)


func _end_bite() -> void:
	bite_hitbox.set_active(false)
	_bite_cooldown_left = randf_range(bite_cooldown.x, bite_cooldown.y)
	if _director():
		_director().release_attack_token(self)         # back to the ring


func _enter_chase() -> void:
	state = State.CHASE
	_searching = false
	_repath_timer = 0.0
	if _director():
		_director().register(self)


## The director, or null once it's gone (the scene may free it first).
func _director() -> PackDirector:
	return director if is_instance_valid(director) else null


func _enter_wander() -> void:
	state = State.WANDER
	if _director():
		_director().unregister(self)                   # releases a held token too
	_target = null
	_target_health = null
	_wander_timer = 0.0                                # choose a fresh point right away


# --- Movement ----------------------------------------------------------------------------

func _pick_wander_point() -> void:
	var map := agent.get_navigation_map()
	if NavigationServer3D.map_get_iteration_id(map) == 0:
		return                                         # navmesh not baked yet
	var angle := randf() * TAU
	var radius := sqrt(randf()) * wander_radius        # sqrt → uniform over the disc
	var candidate := _home + Vector3(cos(angle) * radius, 0.0, sin(angle) * radius)
	agent.target_position = NavigationServer3D.map_get_closest_point(map, candidate)


## Accelerate toward the next path corner at `speed` (0 = brake).
func _steer(speed: float, delta: float) -> void:
	var desired := Vector3.ZERO
	if speed > 0.0 and not agent.is_navigation_finished():
		var to_next := agent.get_next_path_position() - global_position
		to_next.y = 0.0
		if to_next.length() > 0.05:
			desired = to_next.normalized() * speed
	var horizontal := Vector3(velocity.x, 0.0, velocity.z).move_toward(desired, acceleration * delta)
	velocity.x = horizontal.x
	velocity.z = horizontal.z
	if horizontal.length_squared() > 0.04:
		_face(horizontal, delta)


func _face(direction: Vector3, delta: float) -> void:
	if direction.length_squared() < 0.0001:
		return
	var yaw := atan2(-direction.x, -direction.z)     # model faces -Z
	rotation.y = lerp_angle(rotation.y, yaw, 1.0 - exp(-turn_speed * delta))


func _update_animation() -> void:
	if state == State.STAGGER or state == State.BITE:
		return
	var speed := Vector2(velocity.x, velocity.z).length()
	var next := &"idle"
	anim.speed_scale = 1.0
	if speed > 3.5:
		next = &"run"
		anim.speed_scale = clampf(speed / run_speed, 0.7, 1.3)
	elif speed > 0.3:
		next = &"walk"
		anim.speed_scale = clampf(speed / walk_speed, 0.6, 1.4)
	if anim.current_animation != next:
		anim.play(next, 0.2)


# --- Signals -----------------------------------------------------------------------------

func _on_detection_entered(body: Node3D) -> void:
	if body is PlayerController and state != State.DEAD:
		_target = body
		_target_health = HealthComponent.resolve(body)
		if state == State.WANDER:
			_enter_chase()


func _on_detection_exited(body: Node3D) -> void:
	if body == _target and state == State.CHASE:
		_enter_wander()


func _on_damaged(hit: HitInfo) -> void:
	if health.is_dead:
		return                                         # died() handles lethal hits
	if hit.source:
		_target = hit.source                           # getting hit always aggros
		_target_health = HealthComponent.resolve(hit.source)
	_flash()


func _on_stagger_started(type: StringName) -> void:
	if state == State.DEAD:
		return
	if state == State.BITE:
		_end_bite()                                    # interrupted mid-bite (or parried)
	elif _director():
		_director().release_attack_token(self)         # hit on the way in: someone else's turn
	state = State.STAGGER
	# One hurt clip for every type; the heavier ones play it slower.
	anim.speed_scale = 1.0 if type in [&"front", &"back", &"left", &"right"] else 0.5
	anim.play(&"hurt", 0.05)
	anim.seek(0.0, true)


func _on_stagger_ended() -> void:
	if state != State.STAGGER:
		return
	if is_instance_valid(_target):
		_enter_chase()
	else:
		_enter_wander()


func _on_died(_hit: HitInfo) -> void:
	state = State.DEAD
	reaction.clear()
	if _director():
		_director().unregister(self)
	bite_hitbox.set_active(false)
	remove_from_group(&"enemies")
	# Collision changes are deferred: we are inside the katana's physics callback.
	$CollisionShape3D.set_deferred(&"disabled", true)
	hurtbox.set_deferred(&"monitorable", false)
	detection.set_deferred(&"monitoring", false)
	set_physics_process(false)                         # no gravity, so the corpse can't fall through the world
	_flash()
	anim.speed_scale = 1.0
	anim.play(&"death", 0.1)
	var sink := create_tween().set_process_mode(Tween.TWEEN_PROCESS_PHYSICS)
	sink.tween_interval(anim.get_animation(&"death").length + corpse_linger)
	sink.tween_property(model, ^"position:y", -0.7, 1.2).set_trans(Tween.TRANS_SINE)
	sink.tween_callback(queue_free)


func _flash() -> void:
	if _flash_material == null:
		_flash_material = StandardMaterial3D.new()
		_flash_material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		_flash_material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		_flash_material.albedo_color = Color(1.0, 0.95, 0.9, 0.75)
	var previous: Array[Material] = []                     # e.g. the lock-on highlight
	for mesh: MeshInstance3D in _meshes:
		previous.append(mesh.material_overlay if mesh.material_overlay != _flash_material else null)
		mesh.material_overlay = _flash_material
	await get_tree().create_timer(_FLASH_TIME, true, false, true).timeout
	for i in _meshes.size():
		var mesh := _meshes[i] as GeometryInstance3D
		if not is_instance_valid(_meshes[i]) or mesh.material_overlay != _flash_material:
			continue
		# The lock-on highlight comes back only if the lock hasn't moved on during the flash.
		var lock_moved_on: bool = previous[i] != null and not mesh.has_meta(TargetingSystem.HIGHLIGHT_META)
		mesh.material_overlay = null if lock_moved_on else previous[i]
