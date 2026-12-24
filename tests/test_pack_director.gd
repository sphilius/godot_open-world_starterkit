extends "res://tests/test_case.gd"
## PackDirector: the pressure budget, the player's breather, rough calls, and one wolf biting at
## a time while the rest prowl.


func _pack() -> PackDirector:
	return world.get_node("PackDirector") as PackDirector


func test_bites_are_paid_for_from_the_pressure_budget() -> void:
	var director := PackDirector.new()
	director.max_attack_tokens = 5
	director.token_cooldown = 0.0
	director.max_pressure = 2.0
	add_to_stage(director)
	director.set_physics_process(false)                  # no refill
	var hunters: Array[Node3D] = []
	for i in 3:
		var hunter := Node3D.new()
		add_to_stage(hunter)
		hunters.append(hunter)
	check(director.request_attack_token(hunters[0]), "first bite refused with a full budget")
	check(director.request_attack_token(hunters[0]), "the holder lost its own token")
	check(director.request_attack_token(hunters[1]), "second bite refused")
	check_eq(director.pressure, 0.0, "budget after two bites")
	check(not director.request_attack_token(hunters[2]), "a bite was issued on an empty budget")
	director._physics_process(3.0)
	check(director.request_attack_token(hunters[2]), "the budget never refilled")


func test_hurting_the_player_slows_the_refill() -> void:
	await load_world()
	var director := _pack()
	await seconds(0.1)
	check(not director.is_merciful(), "breather with an unhurt player")
	director.pressure = 0.0
	director._physics_process(1.0)
	var normal := director.pressure
	var health := HealthComponent.resolve(player())
	health.damaged.emit(HitInfo.new(1.0, null))
	director.pressure = 0.0
	director._physics_process(1.0)
	check(director.is_merciful(), "no breather after a hit")
	check(director.pressure < normal * 0.6, "refill after a hit: %.2f, normal %.2f" % [director.pressure, normal])


func test_a_call_is_only_a_hint() -> void:
	await load_world()
	var director := _pack()
	var target := wolf("Wolf3")
	place_player_near(target, 20.0)                      # out of its senses (10 m), within call range
	await seconds(0.3)
	check_eq(director.call_wolf(), target, "the wolf called")
	check_eq(target.state, Wolf.State.WANDER, "state after a call: it hasn't sensed anyone")
	check(target._searching, "the called wolf isn't searching")
	var goal := target.agent.target_position - player().global_position
	goal.y = 0.0
	check(goal.length() <= director.call_error + 2.0, "the hint is %.1f m off" % goal.length())
	check(await wait_until(func() -> bool: return target.state == Wolf.State.CHASE, 14.0), "it never found the player itself")

	player().global_position = Vector3(0, 60, 400)
	check(director.call_wolf() == null, "a wolf was called from far outside its territory")


func test_one_wolf_bites_while_the_rest_prowl() -> void:
	await load_world()
	var director := _pack()
	var health := HealthComponent.resolve(player())
	health.max_health = 10000.0
	health.current_health = 10000.0
	var hunters: Array[Wolf] = [wolf("Wolf1"), wolf("Wolf2"), wolf("Wolf3")]
	place_player_near(hunters[2], 6.0)
	hunters[0].global_position = hunters[2].global_position + Vector3(2.0, 0.3, 0.0)
	hunters[1].global_position = hunters[2].global_position + Vector3(-2.0, 0.3, 0.0)
	var seen := {"most": 0, "bites": 0, "untokened": 0}
	var biting := {}
	var watch := func() -> bool:
		var now := 0
		for hunter in hunters:
			var bites := hunter.state == Wolf.State.BITE
			if bites:
				now += 1
				if not biting.get(hunter, false):
					seen["bites"] += 1
					if not director.has_attack_token(hunter):
						seen["untokened"] += 1
			biting[hunter] = bites
		seen["most"] = maxi(seen["most"], now)
		return seen["bites"] >= 3
	check(await wait_until(watch, 16.0), "only %d bites in 16 s from three wolves" % seen["bites"])
	check_eq(seen["most"], 1, "most wolves biting at once")
	check_eq(seen["untokened"], 0, "bites started without the token")
