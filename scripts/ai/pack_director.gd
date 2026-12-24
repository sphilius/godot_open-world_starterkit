class_name PackDirector
extends CombatDirector
## Paces the wolves of the open valley. Two brains: this one knows where the player is and how
## much they've been through, the wolves only know what they sense themselves.
##
## • Pressure budget: every bite costs `bite_cost`, paid when the attack token is issued. The
##   budget refills at `refill_rate` a second, slower (× `mercy_refill`) for `mercy_time` after
##   the player is hurt or while they're low on health. An empty budget means the pack circles.
## • Tokens and ring: inherited from CombatDirector. One wolf commits, the others prowl.
## • Calls: after `quiet_time` with nobody hunting and the budget full, the nearest idle wolf
##   whose home is within `call_range` gets a rough hint (off by up to `call_error` m) and goes
##   to look. The hint never starts a chase: the wolf has to find the player with its own senses.
##
## Every Wolf under `pack` is wired to this director, including ones added later.

@export var pack: Node

@export_group("Pressure")
@export var max_pressure := 3.0
@export var bite_cost := 1.0
## Budget regained per second.
@export var refill_rate := 0.45
## Refill multiplier while the player deserves a breather.
@export_range(0.0, 1.0) var mercy_refill := 0.4
## Seconds of breather after the player is hurt.
@export var mercy_time := 3.0
## Below this share of health the breather lasts until the player recovers.
@export_range(0.0, 1.0) var low_health_ratio := 0.3

@export_group("Calls")
## Seconds without a hunt before a wolf is sent to look.
@export var quiet_time := 14.0
## Only wolves whose home is this close to the player are called (m).
@export var call_range := 32.0
## How wrong the hint can be (m). Keep it below the wolves' detection radius.
@export var call_error := 7.0

var pressure := 0.0
var _player: Node3D
var _player_health: HealthComponent
var _mercy_left := 0.0
var _quiet := 0.0


func _ready() -> void:
	pressure = max_pressure
	if pack:
		for child in pack.get_children():
			_adopt(child)
		pack.child_entered_tree.connect(_adopt)


func _physics_process(delta: float) -> void:
	_find_player()
	_mercy_left = maxf(_mercy_left - delta, 0.0)
	var rate := refill_rate * (mercy_refill if is_merciful() else 1.0)
	pressure = minf(pressure + rate * delta, max_pressure)
	if _enemies.is_empty():
		_quiet += delta
		if _quiet >= quiet_time and pressure >= max_pressure and not is_merciful():
			_quiet = 0.0
			call_wolf()
	else:
		_quiet = 0.0


## True while the player gets a breather: just hurt, or low on health.
func is_merciful() -> bool:
	if _mercy_left > 0.0:
		return true
	return is_instance_valid(_player_health) \
			and _player_health.current_health < _player_health.max_health * low_health_ratio


## A token also has to be paid for from the pressure budget.
func request_attack_token(enemy: Node3D) -> bool:
	if has_attack_token(enemy):
		return true
	if pressure < bite_cost or not super(enemy):
		return false
	pressure -= bite_cost
	return true


## Sends the nearest idle wolf to look near the player. Returns it, or null if none is in range.
func call_wolf() -> Wolf:
	if pack == null or not is_instance_valid(_player) \
			or (is_instance_valid(_player_health) and _player_health.is_dead):
		return null
	var nearest: Wolf = null
	var best := INF
	for child in pack.get_children():
		var wolf := child as Wolf
		if wolf == null or wolf.state != Wolf.State.WANDER \
				or wolf.home().distance_to(_player.global_position) > call_range:
			continue
		var distance := wolf.global_position.distance_to(_player.global_position)
		if distance < best:
			best = distance
			nearest = wolf
	if nearest:
		var angle := randf() * TAU
		var offset := Vector3(cos(angle), 0.0, sin(angle)) * randf() * call_error
		nearest.investigate(_player.global_position + offset)
	return nearest


func _adopt(node: Node) -> void:
	if node is Wolf:
		(node as Wolf).director = self


func _find_player() -> void:
	if is_instance_valid(_player):
		return
	_player = get_tree().get_first_node_in_group(&"player") as Node3D
	if _player == null:
		return
	_player_health = HealthComponent.resolve(_player)
	if _player_health and not _player_health.damaged.is_connected(_on_player_damaged):
		_player_health.damaged.connect(_on_player_damaged)


func _on_player_damaged(_hit: HitInfo) -> void:
	_mercy_left = mercy_time
