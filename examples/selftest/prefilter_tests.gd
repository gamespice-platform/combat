extends "res://examples/selftest/manager_tests.gd"

## The spatial prefilter in GSTrace.ray and GSCombatManager.pass_through_sets must change nothing:
## random worlds and shots, new code against a verbatim copy of the code it replaced.


## GSTrace.ray as it was before the inline bounds test: may_be_hit alone rejects.
func _ref_ray(trace: GSTrace, from: Vector3, direction: Vector3, max_distance: float, sets: Array[GSHitboxSet]) -> GSHitbox.Hit:
	var world := trace._world_ray(from, direction, max_distance)

	if world.ok():
		world.blocked = true

	var limit := world.distance if world.ok() else max_distance
	var best := world

	for set_node in sets:
		if set_node == null or not is_instance_valid(set_node):
			continue

		if not set_node.may_be_hit(from, direction, limit):
			continue

		if trace._is_excluded(set_node):
			continue

		var hit := set_node.intersect_ray(from, direction, limit)

		if not hit.ok():
			continue

		if hit.distance > limit:
			continue

		if best.ok() and hit.distance >= best.distance:
			continue

		best = hit
		limit = hit.distance

	if best.ok() and not best.blocked and best.distance > GSTrace.WALL_RECHECK_MIN:
		var back := trace._world_ray(best.point, -direction, best.distance - GSTrace.WALL_RECHECK_MIN)
		if back.ok():
			back.blocked = true
			back.inside_start = true
			back.distance = best.distance - back.distance
			best = back

	return best


## GSCombatManager.pass_through_sets as it was before the inline bounds test.
func _ref_pass_through_sets(m: GSCombatManager, shot: GSShot) -> Array[GSHitboxSet]:
	var out: Array[GSHitboxSet] = []

	if shot == null:
		return out

	var use_rule := m.rules != null and m.rules.pass_through_team_mate_at_muzzle
	var everywhere := m.rules != null and m.rules.pass_through_team_mates and m.resolver != null

	if not m.pass_through_fn.is_valid() and not everywhere and (not use_rule or m.resolver == null):
		return out

	for set_node in m._set_list:
		if set_node == null or not is_instance_valid(set_node):
			continue

		if not everywhere and not set_node.contains_point(shot.origin):
			continue

		var entity_id := m._entity_id_of(set_node.entity_owner())

		if entity_id == shot.attacker:
			continue

		var passes := false

		if everywhere and m.resolver.are_team_mates(shot.attacker, entity_id):
			passes = true
		elif everywhere and not set_node.contains_point(shot.origin):
			continue
		elif m.pass_through_fn.is_valid():
			passes = bool(m.pass_through_fn.call(shot, set_node, entity_id))
		elif use_rule and m.resolver != null:
			passes = m.resolver.are_team_mates(shot.attacker, entity_id)

		if passes:
			out.append(set_node)

	return out


func _hit_key(hit: GSHitbox.Hit) -> String:
	return "%s|%s|%s|%s|%s|%s|%s" % [
		hit.distance, hit.point, hit.normal, hit.hitbox.get_instance_id() if hit.hitbox != null else 0,
		hit.entity.get_instance_id() if hit.entity != null else 0, hit.blocked, hit.inside_start,
	]


func _unit(rng: RandomNumberGenerator) -> Vector3:
	var v := Vector3(rng.randf_range(-1.0, 1.0), rng.randf_range(-0.5, 0.5), rng.randf_range(-1.0, 1.0))
	return v.normalized() if v.length() > 0.01 else Vector3.FORWARD


func _test_trace_prefilter() -> void:
	_section("the spatial prefilter changes no ray and no pass-through set")

	var rules := GSDamageRules.new()
	var flat := GSTraceFlat.with_floor(0.0)
	flat.add_box(AABB(Vector3(-4.0, 0.0, -30.0), Vector3(8.0, 3.0, 0.5)))
	flat.add_box(AABB(Vector3(10.0, 0.0, -5.0), Vector3(0.5, 3.0, 12.0)))
	var manager := _make_manager(flat, rules)
	var teams := {}
	manager.resolver.team_of = func(id: int) -> int: return int(teams.get(id, 0))

	var rng := RandomNumberGenerator.new()
	rng.seed = 91731
	var bodies := 70

	for i in range(bodies):
		var body := _make_player(Vector3(rng.randf_range(-25.0, 25.0), 0.0, rng.randf_range(-25.0, 25.0)))
		body.rotation = Vector3(rng.randf_range(-0.4, 0.4), rng.randf_range(0.0, TAU), rng.randf_range(-0.4, 0.4))
		body.scale = Vector3(rng.randf_range(0.6, 1.7), rng.randf_range(0.6, 1.7), rng.randf_range(0.6, 1.7))
		var set_node := _hitboxes_of(body)
		set_node.bounds_radius = rng.randf_range(0.3, 3.0)
		set_node.bounds_offset = Vector3(rng.randf_range(-0.5, 0.5), rng.randf_range(0.0, 1.5), rng.randf_range(-0.5, 0.5))
		set_node.enabled = rng.randf() > 0.1
		set_node.register_with(manager, i + 2)
		teams[i + 2] = rng.randi_range(0, 3)

		# A box freed under a set, and now and then every box: both are pruned lazily.
		var kept := set_node.hitboxes().duplicate()
		var freed := rng.randf()
		if freed < 0.1:
			for box in kept:
				box.free()
		elif freed < 0.25:
			kept[rng.randi_range(0, kept.size() - 1)].free()

	teams[1] = 1
	var sets: Array[GSHitboxSet] = manager._set_list
	var trials := 600
	var ray_diff := 0
	var held_diff := 0
	var ray_hits := 0
	var ray_walls := 0

	for t in range(trials):
		var from := Vector3(rng.randf_range(-28.0, 28.0), rng.randf_range(0.2, 2.2), rng.randf_range(-28.0, 28.0))

		# Often start inside some body's bounds, the case where the sphere test says "maybe".
		if t % 3 == 0:
			var host := _hitboxes_of(_players[rng.randi_range(0, _players.size() - 1)])
			from = host.bounds_centre() + _unit(rng) * rng.randf_range(0.0, host.bounds_radius * 1.3)

		var direction := _unit(rng)
		var reach := rng.randf_range(2.0, 90.0)
		manager.trace.exclude = [] if t % 2 == 0 else [_players[t % _players.size()]]
		var got := manager.trace.ray(from, direction, reach, sets)
		var want := _ref_ray(manager.trace, from, direction, reach, sets)

		if _hit_key(got) != _hit_key(want):
			ray_diff += 1
		# The same ray with the bounds read once (sv_combat_bounds_cache): disabled sets, freed boxes and all.
		manager.trace.hold_bounds(sets)
		var held := manager.trace.ray(from, direction, reach, sets)
		manager.trace.release_bounds()
		if _hit_key(held) != _hit_key(want):
			held_diff += 1
		if want.ok():
			ray_hits += 1
			if want.blocked:
				ray_walls += 1

	manager.trace.exclude = []
	_check(ray_diff == 0, "%d random rays return exactly what the unfiltered walk returned" % trials, "%d differ" % ray_diff)
	_check(held_diff == 0, "and the same %d with held bounds (hold_bounds)" % trials, "%d differ" % held_diff)
	_check(ray_hits > 100 and ray_walls > 20 and ray_hits - ray_walls > 30, "and the rays cover bodies and walls", "%d hits, %d walls" % [ray_hits, ray_walls])

	_prefilter_pass_through(manager, rules, rng, trials)

	_done()


## pass_through_sets at levels 0, 1 and 2, and with a pass_through_fn, against the unfiltered walk.
func _prefilter_pass_through(manager: GSCombatManager, rules: GSDamageRules, rng: RandomNumberGenerator, trials: int) -> void:
	var levels_diff := [0, 0, 0]
	var nonempty := 0

	for level in [0, 1, 2]:
		rules.set_pass_through_level(level)
		for t in range(trials):
			var shot := _rifle_shot(1 if t % 4 != 0 else 2, 100, 1)
			var host := _hitboxes_of(_players[rng.randi_range(0, _players.size() - 1)])
			shot.origin = host.bounds_centre() + _unit(rng) * rng.randf_range(0.0, host.bounds_radius * 1.5) if t % 2 == 0 \
				else Vector3(rng.randf_range(-28.0, 28.0), 1.4, rng.randf_range(-28.0, 28.0))
			var got := manager.pass_through_sets(shot)
			var want := _ref_pass_through_sets(manager, shot)

			if got != want:
				levels_diff[level] += 1
			if not want.is_empty():
				nonempty += 1

	_check(levels_diff[0] == 0 and levels_diff[1] == 0 and levels_diff[2] == 0, "pass_through_sets agrees at levels 0, 1 and 2 on %d shots each" % trials, str(levels_diff))
	_check(nonempty > 50, "and some of those shots pass through bodies", str(nonempty))

	_prefilter_posed_tracer(manager, rules, rng, trials)

	rules.set_pass_through_level(0)
	manager.pass_through_fn = func(_s: GSShot, set_node: GSHitboxSet, id: int) -> bool: return id % 2 == 0 and set_node.enabled
	var fn_diff := 0
	for t in range(trials):
		var shot := _rifle_shot(1, 100, 1)
		var host := _hitboxes_of(_players[rng.randi_range(0, _players.size() - 1)])
		shot.origin = host.bounds_centre() + _unit(rng) * rng.randf_range(0.0, host.bounds_radius * 1.5)
		if manager.pass_through_sets(shot) != _ref_pass_through_sets(manager, shot):
			fn_diff += 1
	manager.pass_through_fn = Callable()
	_check(fn_diff == 0, "and with a pass_through_fn in place of the team rule", "%d differ" % fn_diff)


## Worker threads meeting a stale hierarchy together (bot sight jobs on a fresh level) must build it once.
func _test_flat_trace_threads() -> void:
	_section("flat trace: threads that meet an unbuilt hierarchy")
	var bad := 0
	for _round in 20:
		var trace := GSTraceFlat.with_floor(0.0)
		for b in 60:
			trace.add_box(AABB(Vector3(b * 3.0, 0.0, 0.0), Vector3(1.0, 2.0, 1.0)))
		var tasks: Array[int] = []
		var seen: Array[int] = []
		seen.resize(8)
		for k in 8:
			tasks.append(WorkerThreadPool.add_task(func() -> void:
				# Same answer on every thread: the first box is hidden behind its neighbour.
				seen[k] = 1 if trace.line_of_sight(Vector3(-5.0, 1.0, 0.5), Vector3(100.0, 1.0, 0.5)) else 0
			))
		for id in tasks:
			WorkerThreadPool.wait_for_task_completion(id)
		for v in seen:
			if v != 0:
				bad += 1
	_check(bad == 0, "20 levels, 8 threads each calling line_of_sight on an unbuilt trace: no crash, every answer blocked")
	_done()


## A tracer that says it posed the shot and names only the sets round the muzzle: what [method GSCombatManager.set_tracer] is for.
class PosedTracer extends GSPelletTracer:
	var asked := 0
	var excluded_seen: Array = []

	func begin_shot(_shot: GSShot) -> bool:
		return true

	func sets_near(point: Vector3, out: Array[GSHitboxSet]) -> void:
		asked += 1
		for set_node in m._set_list:
			if is_instance_valid(set_node) and not set_node.bounds_centre().distance_to(point) > set_node.bounds_radius:
				out.append(set_node)

	func trace_pellet(shot: GSShot, pellet: int, type: GSDamageType, pen: GSPenetration, excluded: Array) -> void:
		excluded_seen = excluded.duplicate()
		super(shot, pellet, type, pen, excluded)


## Levels 0, 1 and 2 through [method GSCombatManager.resolve_shot]: the same bodies left out and the same impacts either way.
func _prefilter_posed_tracer(manager: GSCombatManager, rules: GSDamageRules, rng: RandomNumberGenerator, trials: int) -> void:
	var tracer := PosedTracer.new(manager)
	var differ := 0
	var passed := 0
	for level in [0, 1, 2]:
		rules.set_pass_through_level(level)
		for t in range(trials):
			var shot := _rifle_shot(1, 100, 1)
			var host := _hitboxes_of(_players[rng.randi_range(0, _players.size() - 1)])
			shot.origin = host.bounds_centre() + _unit(rng) * rng.randf_range(0.0, host.bounds_radius * 1.5)
			shot.pellets = [_unit(rng)] as Array[Vector3]
			var expected: Array = manager.pass_through_sets(shot)
			var shooter := manager.hitboxes_of(shot.attacker)
			if shooter != null:
				expected.push_front(shooter)
			manager.set_tracer(null)
			manager.resolve_shot(shot)
			var want := shot.impacts.duplicate()
			manager.set_tracer(tracer)
			manager.resolve_shot(shot)
			if tracer.excluded_seen != expected or shot.impacts != want:
				differ += 1
			if expected.size() > 1:
				passed += 1
	manager.set_tracer(null)
	_check(differ == 0 and passed > 50, "a tracer that poses the shot leaves out the same bodies and hits the same points on %d shots" % (trials * 3),
		"%d differ, %d with bodies passed" % [differ, passed])
	_check(tracer.asked == trials * 2, "and is asked for the bodies round the muzzle except under the broad rule", str(tracer.asked))
	_check(not manager.set_tracer(PosedTracer.new(null)), "a tracer made for another manager is refused", "")
