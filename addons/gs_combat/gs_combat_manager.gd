@tool
class_name GSCombatManager
extends GSCombatBase

## Resolves shots into damage. The server-side half of GameSpice Combat.
##
## The shooter runs on both ends and this only where the game is authoritative, so a client
## can predict its own fire without ever deciding who dies.
##
## No autoload: it registers in [GSRegistry] under [constant SERVICE]; a server and a client
## in one process need two, told apart by [member service_scope].
##
## [codeblock]
## var manager := GSCombatManager.new()
## manager.trace = GSTraceFlat.with_floor(0.0)
## manager.rules = GSDamageRules.strict()
## add_child(manager)
##
## # Every entity that can be shot.
## hitbox_set.register_with(manager, player_id)
## manager.register_health(player_id, health)
##
## # Every shot the game's shooter produced, on the server.
## manager.resolve_shot(shot, client_view_tick)
## [/codeblock]

# Loaded by path, not named: the tracer and the cvars name this class back, and a script loop
# keeps every script in it in memory for good (Godot 4.7).
const _TRACER_PATH := "res://addons/gs_combat/gs_pellet_tracer.gd"
const _CVARS_PATH := "res://addons/gs_combat/gs_combat_cvars.gd"

var _tracer: RefCounted = null
# The sets a tracer that posed the shot says can hold the muzzle, reused shot to shot.
var _near_sets: Array[GSHitboxSet] = []
var _cvars: RefCounted = null
# The trace exclusion lists [method _trace_shot] and [method _apply_splash] refill per shot instead of building new ones.
var _shot_exclude: Array = []  # perf-lint: allow untyped_array the pellet tracer extends its copy with panes as well as hitbox sets
var _splash_exclude: Array = []  # perf-lint: allow untyped_array assigned to the untyped GSTrace.exclude

## Microseconds per part of [method resolve_shot], summed while [member phase_timers] is on (a profiler's switch;
## off, each part costs one branch). [member GSTrace.phase_us] splits [code]pellets[/code] further.
const PHASES: Array[StringName] = [
	&"validate", &"origin", &"rewind", &"exclude", &"pellets", &"splash", &"restore", &"damages", &"emit",
]
static var phase_us := PackedInt64Array([0, 0, 0, 0, 0, 0, 0, 0, 0])
## Read by a profiler, never by the game: timings on, [member phase_us] grows.
static var phase_timers := false


func _init() -> void:
	_tracer = load(_TRACER_PATH).new(self)
	_cvars = load(_CVARS_PATH).new(self)


func _ready() -> void:
	if Engine.is_editor_hint():
		return

	var res := setup()

	if not res.ok:
		GSLog.result(CHANNEL, "combat setup", res)


func _exit_tree() -> void:
	if _registered_name != &"":
		GSRegistry.unregister_instance(_registered_name, self)
		_registered_name = &""


## Builds everything that was left null and registers the service.
##
## Safe to call twice; the second call rebuilds nothing that already exists.
func setup() -> GSResult:
	if config == null:
		config = GSCombatConfig.new()

	if load_layered_config:
		var loaded := config.load_layered(config_file)
		if not loaded.ok:
			return loaded.wrap("Could not load the combat configuration.")

	var valid := config.validate()

	var cfg_limbs := GSAddonConfig.load_dir("gs-combat")
	if cfg_limbs.ok and limb_min_damage.is_empty():
		var v: Variant = GSAddonConfig.get_value(cfg_limbs.value, "limb_min_damage", {})
		if v is Dictionary:
			limb_min_damage = v

	if not valid.ok:
		return valid

	if rules == null:
		rules = GSDamageRules.new()

	if resolver == null:
		resolver = GSDamageResolver.with_rules(rules)
	else:
		resolver.rules = rules
		if resolver.hit_groups == null:
			resolver.hit_groups = GSHitGroup.defaults()

	if cfg_limbs.ok and resolver.hit_groups != null:
		var zones: Variant = GSAddonConfig.get_value(cfg_limbs.value, "hit_groups", {})
		if zones is Dictionary:
			var _n := resolver.hit_groups.apply_dict(zones)

	if trace == null:
		GSLog.warn(
			CHANNEL,
			"no trace backend; every shot will pass through world geometry"
		)
		trace = GSTraceFlat.new()

	if not damage_types.has(config.default_damage_type):
		register_damage_type(GSDamageType.make(config.default_damage_type, "Bullet"))

	if register_service:
		_registered_name = (
			GSRegistry.scoped_name(SERVICE, service_scope)
			if service_scope != &""
			else SERVICE
		)
		GSRegistry.register(_registered_name, self)

	if is_authority and not rewind_fn.is_valid() and config.lag_compensation:
		# Not an error (a listen server may not need it), but "on" must not read as "happening".
		GSLog.info(
			CHANNEL,
			"lag compensation is enabled but no rewind function is wired; "
			+ "shots resolve against the present"
		)

	return GSResult.success(null)


# --- Resolution ------------------------------------------------------------

## Traces a shot, applies its damage, and returns it with the outcome filled in.
##
## [param view_tick] is the tick the shooter was looking at (their tick minus latency and
## interpolation delay). -1 resolves against the present: right for server-made shots, wrong
## for a client's. The rewind is restored on every path out, or the world stays in the past.
func resolve_shot(shot: GSShot, view_tick: float = -1.0) -> GSShot:
	if shot == null:
		return shot

	var lap := Time.get_ticks_usec() if phase_timers else 0
	var refusal := _validate_shot(shot)
	lap = _lap(0, lap)

	if refusal != "":
		_shots_refused += 1
		shot_refused.emit(shot, refusal)
		return shot

	_correct_origin(shot)
	lap = _lap(1, lap)

	var rewound := _begin_rewind(shot, view_tick)
	lap = _lap(2, lap)

	# Nothing between here and _end_rewind may return early.
	lap = _trace_shot(shot, lap)

	if shot.splash_radius > 0.0:
		_apply_splash(shot)
	lap = _lap(5, lap)

	_end_rewind(rewound)
	lap = _lap(6, lap)

	if is_authority:
		_apply_damages(shot)
	lap = _lap(7, lap)

	_shots_resolved += 1

	if config.trace_shots:
		for damage in shot.damages:
			GSLog.debug(CHANNEL, "damage", damage.describe())

	shot_resolved.emit(shot)
	_lap(8, lap)
	return shot


## Adds the time since [param since] to [member phase_us][[param phase]] and returns now; 0 while [member phase_timers] is off.
static func _lap(phase: int, since: int) -> int:
	if not phase_timers:
		return 0
	var now := Time.get_ticks_usec()
	phase_us[phase] += now - since
	return now


func _validate_shot(shot: GSShot) -> String:
	if config.reject_future_ticks and shot.tick < 0:
		return "negative tick"

	if _shot_limiter == null:
		_shot_limiter = GSRateLimiter.new(
			config.shots_per_second, config.shots_per_second
		)

	if not _shot_limiter.allow(shot.attacker):
		return "shot rate exceeded"

	var health := health_of(shot.attacker)

	if health != null and not health.alive:
		return "shooter is dead"

	return ""


## Relocates a shot whose muzzle is too far from the believed shooter position. Relocated,
## not refused: a legitimate origin is a tick ahead by construction.
func _correct_origin(shot: GSShot) -> void:
	if not _origins.has(shot.attacker):
		return

	var believed: Vector3 = _origins[shot.attacker]
	var error := believed.distance_to(shot.origin)

	if error <= config.max_origin_error:
		return

	if GSLog.enabled(GSLog.Level.DEBUG, CHANNEL):
		GSLog.debug(CHANNEL, "shot origin relocated", {"entity": shot.attacker, "error": error})  # perf-lint: allow alloc relocated shots only, behind GSLog.enabled
	shot.origin = believed


func _begin_rewind(shot: GSShot, view_tick: float) -> bool:
	if not config.lag_compensation or view_tick < 0.0:
		return false

	if not rewind_fn.is_valid() or not restore_fn.is_valid():
		return false

	var oldest := float(shot.tick) - config.max_rewind_sec() * float(config.tick_rate)
	var clamped := maxf(view_tick, oldest)

	rewind_fn.call(clamped)  # perf-lint: allow dynamic_call the game's injected rewind, once per shot
	_rewinds += 1
	return true


func _end_rewind(rewound: bool) -> void:
	if rewound and restore_fn.is_valid():
		restore_fn.call()  # perf-lint: allow dynamic_call the game's injected restore, once per shot


## Returns the phase clock after the pellets (see [method _lap]).
func _trace_shot(shot: GSShot, lap: int = 0) -> int:
	var type := shot.damage_type if shot.damage_type != null else damage_type(&"")

	var shooter := hitboxes_of(shot.attacker)
	var excluded := _shot_exclude
	excluded.clear()
	if shooter != null:
		excluded.append(shooter)
	# Inside the rewind, so "holds the muzzle" uses the positions the rays test against.
	var posed: bool = not shot.deferred and _tracer.begin_shot(shot)
	if posed and not (rules != null and rules.pass_through_team_mates):
		_near_sets.clear()
		_tracer.sets_near(shot.origin, _near_sets)
		_append_pass_through(shot, excluded, _near_sets)
	else:
		_append_pass_through(shot, excluded, _set_list)
	trace.exclude = excluded
	lap = _lap(3, lap)

	shot.impacts.clear()
	shot.penetrations.clear()
	shot.ricochets.clear()

	if shot.deferred:
		# Deferred: an entity with a lifetime, not resolved here; only the endpoint is recorded.
		for direction in shot.pellets:
			shot.impacts.append(shot.origin + direction * shot.max_range)
		return _lap(4, lap)

	var pen: GSPenetration = null
	if penetration_enabled and shot.penetration != null and shot.penetration.enabled():
		pen = shot.penetration.duplicate_scaled(penetration_scale)
		if not pen.enabled():
			pen = null

	# Nothing moves a set between here and the restore: every ray of every pellet can share one read of the bounds.
	if bounds_cache and not posed:
		trace.hold_bounds(_set_list)
	for pellet in range(shot.pellets.size()):
		_trace_pellet(shot, pellet, type, pen, excluded)
	trace.release_bounds()

	trace.exclude = excluded
	return _lap(4, lap)


## Trace pellets with [param tracer], a [GSPelletTracer] made for this manager, from the next shot; null goes back to the script
## tracer. False when it is made for another manager, and nothing changes. Typed loosely for the script loop [constant _TRACER_PATH] avoids.
func set_tracer(tracer: RefCounted) -> bool:
	if tracer == null:
		_tracer = load(_TRACER_PATH).new(self)
		return true
	if tracer.get(&"m") != self or not tracer.has_method(&"begin_shot"):  # perf-lint: allow dynamic_call once per swap, never per shot
		return false
	_tracer = tracer
	return true


## One pellet: walls and (under [member penetration_players]) bodies it passes spend [param pen]'s power, damage falls with what is left.
func _trace_pellet(shot: GSShot, pellet: int, type: GSDamageType, pen: GSPenetration, excluded: Array) -> void:  # perf-lint: allow untyped_array passes the untyped exclusion list (sets and panes) to the tracer
	_tracer.trace_pellet(shot, pellet, type, pen, excluded)


## True when [param hit] is a wall this round bounces off: [member ricochet_enabled], a listed material, a shallow enough angle.
func _ricochets_off(hit: GSHitbox.Hit, direction: Vector3, pen: GSPenetration, bounces: int) -> bool:
	if not ricochet_enabled or pen == null or bounces >= pen.max_ricochets or hit.normal.length_squared() < 0.25:
		return false
	var grazing := rad_to_deg(asin(clampf(absf(direction.dot(hit.normal)), 0.0, 1.0)))
	return pen.ricochets(hit.material, grazing)


func _set_of(entity: Node) -> GSHitboxSet:
	for set_node in _set_list:
		if set_node != null and is_instance_valid(set_node) and set_node.entity_owner() == entity:
			return set_node
	return null


## The hitbox sets [param shot] passes through: a team-mate's that already holds its muzzle
## and, under [member GSDamageRules.pass_through_team_mates], every team-mate's.
##
## Lives here, not in the trace or hitbox: only the manager has the attacker, the victim's id and the resolver's team_of together.
## Public for anything tracing outside [method resolve_shot]: pass the result as [member GSTrace.exclude] alongside the shooter.
func pass_through_sets(shot: GSShot) -> Array[GSHitboxSet]:
	var out: Array[GSHitboxSet] = []  # perf-lint: allow alloc public copy for outside tracers; the per-shot path appends into the reused list
	_append_pass_through(shot, out, _set_list)
	return out


## [method pass_through_sets] appended to [param out] (the per-shot path fills the reused exclusion list, no new array), asking
## only [param sets]: all of them, or those a tracer says can hold the muzzle.
func _append_pass_through(shot: GSShot, out: Array, sets: Array[GSHitboxSet]) -> void:  # perf-lint: allow untyped_array takes the typed public list and the untyped trace exclusion list
	if shot == null:
		return

	var use_rule := rules != null and rules.pass_through_team_mate_at_muzzle
	# The broad rule goes to the resolver whatever pass_through_fn says: that callable replaces the muzzle question only.
	var everywhere := rules != null and rules.pass_through_team_mates and resolver != null

	if not pass_through_fn.is_valid() and not everywhere and (not use_rule or resolver == null):
		return

	var muzzle := shot.origin

	for set_node in sets:
		if set_node == null or not is_instance_valid(set_node):
			continue

		# Without the broad rule only a body holding the muzzle can pass: ask that first, it is cheap.
		# The bounds sphere of contains_point inline, same arithmetic: nearly every body is far from the muzzle,
		# and only a near one is asked the exact question (once, whichever branch needs it).
		var holds := false
		if not (set_node.global_transform * set_node.bounds_offset).distance_to(muzzle) > set_node.bounds_radius:
			holds = set_node.contains_point(muzzle)

		if not everywhere and not holds:
			continue

		var entity_id := _entity_id_of(set_node.entity_owner())

		# The shooter's own set is excluded by the caller already; asking the policy about
		# it would only invite a callable that returns false to shoot yourself.
		if entity_id == shot.attacker:
			continue

		var passes := false

		if everywhere and resolver.are_team_mates(shot.attacker, entity_id):
			passes = true
		elif everywhere and not holds:
			continue
		elif pass_through_fn.is_valid():
			passes = bool(pass_through_fn.call(shot, set_node, entity_id))  # perf-lint: allow dynamic_call the game's pass-through policy, only for a body near the muzzle
		elif use_rule and resolver != null:
			passes = resolver.are_team_mates(shot.attacker, entity_id)

		if passes:
			out.append(set_node)
			if config != null and config.trace_shots:
				GSLog.debug(CHANNEL, "shot passes through a team-mate or a body at the muzzle", {  # perf-lint: allow alloc debug-only, behind config.trace_shots
					"attacker": shot.attacker, "entity": entity_id,
				})


# --- Server settings -------------------------------------------------------

## The cvar an operator sets to decide whether shots pass through team-mates. Values are
## [GSDamageRules]' PASS_THROUGH_* levels: 0 never (a team-mate is hit and blocks like
## anybody), 1 at the muzzle (the default), 2 always (team-mates never block a shot).
const CVAR_TEAMMATE_PASSTHROUGH := "mp_teammate_passthrough"

## 1 lets a shooter damage a team-mate, 0 refuses it. The default is whatever the game's [member rules] say when the cvar binds, so binding it changes no game's behaviour until an operator sets it.
const CVAR_FRIENDLY_FIRE := "mp_friendlyfire"

## 1 makes neck, hand and foot zones of their own with their own multipliers, 0 folds them into chest, arm and leg ([GSHitzone]).
const CVAR_HITZONES := "mp_hitzones"

const CVAR_PENETRATION := "sv_penetration"
const CVAR_PENETRATION_SCALE := "sv_penetration_scale"
const CVAR_PENETRATION_PLAYERS := "sv_penetration_players"
const CVAR_RICOCHET := "sv_ricochet"

## 1 reads each hitbox set's bounds centre once a shot ([method GSTrace.hold_bounds]), 0 once a ray; the hits are the same, it is the A/B switch.
const CVAR_BOUNDS_CACHE := "sv_combat_bounds_cache"


## The cvars [method bind_cvars] registers, as data, for a host that registers them its own way.
func cvar_specs() -> Array[Dictionary]:
	return _cvars.specs()


## Registers this manager's server cvars through [param add] and keeps [member rules] in
## step with them. Call it on the authoritative manager, after it has its [member rules].
##
## [param add] is a server module's `add_cvar` (so the module unregisters them when it
## unloads) or anything with its signature: `(name, default, description, flags) -> cvar`.
## Returns the cvars it made.
##
## [b]Duck-typed, because GameSpice Server is not a dependency of this addon[/b]; the same shape
## as GameSpice NPC AI's `GSNpcAiSkill.bind_cvars`. A cvar needs a `changed(old, new)` signal and
## a `get_string()`; a range is used when it offers one.
##
## [b]Live:[/b] a change writes through to [member rules], which the resolver shares, so the
## next shot uses it. [b]The current value is read back after registering[/b], because a
## cvar set before this ran (argv, a config executed early, the deploy's content.yml) already
## holds the operator's value.
##
## [b]Pass GameSpice Server's FLAG_REPLICATED in [param flags][/b], and have each client's manager
## [method follow_cvars] its link: the value then reaches every client, which predicts its
## tracers and impacts under the server's rule rather than its own default.
func bind_cvars(add: Callable, flags: int = 0) -> Array:
	var made: Array = []

	for spec in cvar_specs():
		var cvar_name: String = spec["name"]
		var made_cvar: Variant = add.call(
			cvar_name, String(spec["value"]), String(spec["description"]), flags
		)

		if not (made_cvar is Object) or made_cvar == null:
			continue

		var cv := made_cvar as Object

		if spec.has("min") and cv.has_method(&"with_range"):
			cv.call(&"with_range", float(spec["min"]), float(spec["max"]))

		if cv.has_signal(&"changed"):
			cv.connect(&"changed", _on_cvar_changed.bind(cvar_name))

		if cv.has_method(&"get_string"):
			set_cvar(cvar_name, String(cv.call(&"get_string")))

		made.append(cv)

	return made


## Applies one of [method cvar_specs]' cvars by name. Returns false for a name that is not
## this manager's or a value that is not a number.
func set_cvar(cvar_name: String, value: String) -> bool:
	return _cvars.apply(cvar_name, value)


func _on_cvar_changed(_old: String, new_value: String, cvar_name: String) -> void:
	var _applied := set_cvar(cvar_name, new_value)


## Keeps a client's [member rules] on the server's values of [method cvar_specs]' cvars, as
## [param source] reports them: GameSpice Server's `GSClientLink`, or anything with a
## `replicated_cvar(name, fallback) -> String` and a `replicated_cvar_changed(name, value)`
## signal. Applies what the source already holds, then every change. True when it is
## following.
##
## [b]Why a client needs the server's level at all.[/b] Damage is only the server's, but a
## client traces its own shots for tracers, impacts and hit markers. Left at the default 1
## against a server on 0 or 2, the predicted tracer stopped in a team-mate the server's shot
## went through, or went through one the server's shot hit: every shot near a friend drew
## somewhere it did not land.
##
## [b]Duck-typed, like [method bind_cvars][/b]: this addon names nothing outside GameSpice Core. A
## source without the method or the signal (an older shell's link) is refused and the
## manager keeps its default, which is what every client did before. Calling it again with
## the same source is harmless; a manager rebuilt with the world needs it called again.
func follow_cvars(source: Object) -> bool:
	if source == null or not is_instance_valid(source):
		return false
	if not source.has_method(&"replicated_cvar") or not source.has_signal(&"replicated_cvar_changed"):
		GSLog.debug(CHANNEL, "cvar source cannot replicate; keeping this manager's own rules", {
			"source": source.get_class(),
		})
		return false

	for spec in cvar_specs():
		var cvar_name: String = spec["name"]
		var held := String(source.call(&"replicated_cvar", cvar_name, ""))
		if held != "":
			var _applied := set_cvar(cvar_name, held)

	if not source.is_connected(&"replicated_cvar_changed", _on_replicated_cvar):
		source.connect(&"replicated_cvar_changed", _on_replicated_cvar)

	return true


func _on_replicated_cvar(cvar_name: String, value: String) -> void:
	for spec in cvar_specs():
		if String(spec["name"]) == cvar_name:
			var _applied := set_cvar(cvar_name, value)
			return


func _apply_splash(shot: GSShot) -> void:
	var type := shot.splash_type

	if type == null:
		type = shot.damage_type if shot.damage_type != null else damage_type(&"")

	# Splash originates where the shot actually landed, not at the muzzle. With no
	# impacts — a projectile, which has not landed yet — there is nothing to splash.
	if shot.impacts.is_empty():
		return

	var centre: Vector3 = shot.impacts[0]
	var shooter := hitboxes_of(shot.attacker)

	_splash_exclude.clear()
	if shooter != null and not shot.splash_hurts_owner:
		_splash_exclude.append(shooter)
	trace.exclude = _splash_exclude

	var caught := trace.sphere_overlap(centre, shot.splash_radius, _set_list, true)

	for set_node in caught:
		var victim := _entity_id_of(set_node.entity_owner())

		if victim == 0:
			continue

		var closest := set_node.closest_point(centre)
		var distance := centre.distance_to(closest)
		var amount := shot.splash_at(distance) * config.damage_scale

		if amount <= 0.0:
			continue

		var damage := GSDamage.make(shot.attacker, victim, amount, type)
		damage.point = closest
		damage.direction = (closest - centre).normalized()
		# Distance is already spent on the splash falloff; feeding it to the damage
		# type's falloff as well would apply two curves to one number.
		damage.distance = 0.0
		damage.hit_group = GSHitGroup.GENERIC
		damage.weapon_id = shot.weapon_id
		damage.tick = shot.tick

		shot.damages.append(resolver.resolve(damage))

	_splash_exclude.clear()


func _apply_damages(shot: GSShot) -> void:
	# Iterated by index and appended to inside the loop: a reflection is a new damage
	# event that must itself be applied, and it belongs to the same shot.
	var index := 0

	while index < shot.damages.size():
		var damage: GSDamage = shot.damages[index]
		index += 1

		if damage.refused:
			continue

		var health := health_of(damage.victim)

		if health == null:
			continue

		health.apply(damage)

		if damage.refused:
			continue

		damage_applied.emit(damage)  # perf-lint: allow emit_in_loop one signal per applied damage is the public contract (kill feed, scoreboard order)
		_emit_limb_hit(damage)

		if damage.lethal:
			entity_killed.emit(damage.victim, damage)  # perf-lint: allow emit_in_loop one signal per kill is the public contract

		var back := resolver.reflection(damage)

		if back != null:
			shot.damages.append(back)


## The limb threshold for [param limb]: its own entry, else `default`, else 0.
func limb_threshold(limb: StringName) -> float:
	return float(limb_min_damage.get(String(limb), limb_min_damage.get(limb, limb_min_damage.get("default", 0.0))))  # perf-lint: allow dynamic_call limb_min_damage is a Dictionary (declared in the base): a hash lookup


func _emit_limb_hit(damage: GSDamage) -> void:
	if damage.limb == &"" or damage.amount < limb_threshold(damage.limb):
		return

	var entity: Node = damage.context.get("entity", null)  # perf-lint: allow dynamic_call hash lookup on GSDamage.context (a Dictionary), not a method call

	if entity == null or not is_instance_valid(entity):
		return

	var impulse := damage.direction * damage.amount
	limb_hit.emit(entity, damage.limb, damage.point, damage.amount, impulse)

	if limb_target_fn.is_valid():
		var target: Object = limb_target_fn.call(entity)  # perf-lint: allow dynamic_call the game's injected limb lookup, once per qualifying limb hit
		# Prefer the tagged limb: re-resolving it from geometry can name another where hitboxes overlap.
		if target != null and target.has_method(&"hit_limb"):  # perf-lint: allow dynamic_call duck-typed limb target (gs-npc is never imported), once per limb hit
			target.call(&"hit_limb", damage.limb, damage.point, damage.amount, impulse)  # perf-lint: allow dynamic_call duck-typed limb target (gs-npc is never imported)
		elif target != null and target.has_method(&"hit"):  # perf-lint: allow dynamic_call duck-typed limb target (gs-npc is never imported)
			target.call(&"hit", damage.point, damage.amount, impulse)  # perf-lint: allow dynamic_call duck-typed limb target (gs-npc is never imported)


## Applies a damage event that did not come from a weapon.
##
## Fall damage, drowning, a kill command, a scripted trap. Goes through the resolver
## and the same signals, so a kill feed and a scoreboard do not need a second path.
func apply_damage(damage: GSDamage) -> GSDamage:
	if damage == null:
		return null

	if damage.type == null:
		damage.type = damage_type(&"")

	resolver.resolve(damage)

	if not is_authority or damage.refused:
		return damage

	var health := health_of(damage.victim)

	if health == null:
		damage.refuse("no health registered for victim %d" % damage.victim)  # perf-lint: allow string_build refusal path only
		return damage

	health.apply(damage)

	if damage.refused:
		return damage

	damage_applied.emit(damage)

	if damage.lethal:
		entity_killed.emit(damage.victim, damage)

	return damage


## An explosion with no weapon behind it. A barrel, a mine, a falling ceiling.
func explode(
	centre: Vector3,
	radius: float,
	damage_amount: float,
	attacker: int = 0,
	type: GSDamageType = null,
	tick: int = 0
) -> Array[GSDamage]:
	var out: Array[GSDamage] = []

	if type == null:
		type = damage_type(&"")

	trace.exclude = []

	for set_node in trace.sphere_overlap(centre, radius, _set_list, true):
		var victim := _entity_id_of(set_node.entity_owner())

		if victim == 0:
			continue

		var closest := set_node.closest_point(centre)
		var distance := centre.distance_to(closest)
		var amount := damage_amount * (1.0 - clampf(distance / maxf(0.001, radius), 0.0, 1.0))

		if amount <= 0.0:
			continue

		var damage := GSDamage.make(attacker, victim, amount * config.damage_scale, type)
		damage.point = closest
		damage.direction = (closest - centre).normalized()
		damage.hit_group = GSHitGroup.GENERIC
		damage.tick = tick

		out.append(apply_damage(damage))

	return out


## The entity id registered for the node a hit reported (a hitbox's owner), 0 when none.
func entity_id_of(node: Node) -> int:
	return _entity_id_of(node)


func _entity_id_of(node: Node) -> int:
	if node == null:
		return 0

	return int(_owner_ids.get(node.get_instance_id(), 0))


# --- Advancing -------------------------------------------------------------

## Advances regeneration on every registered [GSHealth].
##
## Not automatic: a predicted entity is ticked by the simulation loop, and doing it
## here as well would run it twice at two different rates.
func tick(current_tick: int, delta: float) -> void:
	for key in _healths.keys():
		var health: GSHealth = _healths[key]
		if health != null and is_instance_valid(health):
			health.tick(current_tick, delta)


# --- Diagnostics -----------------------------------------------------------

func describe() -> Dictionary:
	return {
		"authority": is_authority,
		"entities": _sets.size(),
		"healths": _healths.size(),
		"resolved": _shots_resolved,
		"refused": _shots_refused,
		"registrations_refused": _registrations_refused,
		"rewinds": _rewinds,
		"lagcomp": config.lag_compensation and rewind_fn.is_valid(),
		"trace": trace.describe() if trace != null else {},
		"rules": rules.describe() if rules != null else {},
	}


func describe_lines() -> PackedStringArray:
	var out := PackedStringArray()
	out.append("combat  %s  %d entities" % [
		"authority" if is_authority else "client", _sets.size()
	])
	out.append("shots   %d resolved, %d refused" % [_shots_resolved, _shots_refused])
	out.append("lagcomp %s (%d rewinds)" % [
		"on" if config.lag_compensation and rewind_fn.is_valid() else "off",
		_rewinds,
	])
	return out
