extends "gs_combat_native_bodies.gd"
## Runs a manager's shots, damage and vitals in gs-sim's `GSSimWorld` (API 9) and raises the result here.
##
## The world traces, resolves and settles; [method raise] then rebuilds the [GSShot] and applies each hit to the
## script's own [GSHealth], so every signal, kill feed and HUD hangs where it always did. Whatever the world cannot
## know (an unknown trace, a game's own hook) is named by [method ready], and the caller keeps [method GSCombatManager.resolve_shot].
##
## Per tick: [method prepare], the exporter's `refresh()`, [method seat], `set_orders`, `turns()`, then [method ready],
## [method run] and one [method raise] per shot. Loaded by path: older pins do not have it.
##
## Differences from the script path: the shot rate limiter is not asked, and a target killed by script damage does not
## count as traded for a native shot that saw them alive.

const WORLD_API := 9
const PHYSICS_TRACE := preload("../trace/gs_trace_physics.gd")

## `(shooter, view_tick) -> PackedFloat64Array` rows `[id, feet xyz, crouch or -1]`; needed when the manager rewinds.
var shown: Callable = Callable()
## The [member GSDamageResolver.adjust] that [member standing] and [member calm] stand for; any other keeps the script.
var adjust_known: Callable = Callable()
## Trace scripts that trace as [GSTracePhysics] does, a `glass` property (GSMapGlassSight) included.
var known_traces: Array[Script] = []

## Counters: shots, hits and kills raised from the world, shots it handed back, and hits whose health differed.
var shots := 0
var hits := 0
var kills := 0
var handed_back := 0
var mismatches := 0
var mismatch := ""

var _rules_sent: Dictionary[String, Variant] = {}
var _materials: Array[StringName] = []
var _walls: GSPenetration = null
var _wall_materials: Dictionary = {}  # perf-lint: allow untyped_array a copy of GSPenetration's own untyped table
var _wall_ricochets: Array = []  # perf-lint: allow untyped_array a copy of GSPenetration's own list
var _wall_default := 0.0
var _space_key: Array[int] = []
## The tick's shots in gs-sim: their rounds sent, their rows raised.
var _rows: Object = ClassDB.instantiate(&"GSSimShotRows") if ClassDB.class_exists(&"GSSimShotRows") else null


## Takes [param sim_world]; false when it is too old for this.
func open(sim_world: Object) -> bool:
	reset()
	world = null
	if _rows == null or sim_world == null or not sim_world.has_method(&"set_space") or not sim_world.has_method(&"shots"):  # perf-lint: allow dynamic_call once per world
		return false
	world = sim_world
	_takes_guests = sim_world.has_method(&"set_guest")  # perf-lint: allow dynamic_call once per world
	_tells_stale = sim_world.has_method(&"stale_targets")  # perf-lint: allow dynamic_call once per world
	return true


## Forgets what was sent: the world was bound to another table, or the manager is a new one.
func reset() -> void:
	if world != null:
		for id in _guest_order:
			world.remove_guest(id)
	_guests.clear()
	_guest_order.clear()
	_sets_seen = -1
	_seats.clear()
	_order.clear()
	_rigs_owed = true
	_held = false
	_ask_all = true
	_types_sent = -1
	_scales = PackedFloat64Array()
	_rules_sent.clear()
	if _rows != null:
		_rows.reset()
	_space_key.clear()
	_walls = null


func bind(to: GSCombatManager) -> void:
	if to != manager:
		reset()
		manager = to


## The world put a fresh player in [param id]'s place: its target went with the old one.
func owe(id: int) -> void:
	var seat_of: Seat = _seats.get(id)
	if seat_of != null:
		seat_of.owed = true
		_held = false


## Before the exporter's refresh: the plain type is numbered with the weapons' own.
func prepare() -> void:
	if manager != null:
		defs.call(&"type_of", manager.damage_type(&""))  # perf-lint: allow dynamic_call once per tick; gs-weapon is reached by name


## Why this tick's shots stay in script, or "" when the world may run them: everything it reads is then sent.
## [param fired] is the world's own table; [param by_row] its row's index -> the [GSShot] made from it.
func ready(fired: PackedFloat64Array, by_row: Dictionary[int, GSShot]) -> String:
	_clear_rows()
	var why := _hooks()
	if why.is_empty():
		why = _send_bodies()
	if why.is_empty():
		why = _send_rounds(fired, by_row)
	if why.is_empty():
		why = _send_space()
	if why.is_empty():
		why = _send_rules()
	return why


## A hook of the game's that the world does not know.
func _hooks() -> String:
	if manager.pass_through_fn.is_valid():
		return "pass_through_fn is set"
	if manager.limb_target_fn.is_valid():
		return "limb_target_fn is set"
	if manager.rewind_fn.is_valid() and not shown.is_valid():
		return "rewind_fn is set and nothing says who was shown where"
	if manager.resolver.adjust.is_valid() and manager.resolver.adjust != adjust_known:
		return "resolver.adjust is not the known one"
	if not manager.is_authority:
		return "not the authority"
	var trace := manager.trace as GSTracePhysics
	if trace == null or (trace.get_script() != PHYSICS_TRACE and not known_traces.has(trace.get_script())):
		return "the map's trace is not a physics one"
	if trace._world == null or trace.material_shape_fn.is_valid() or not trace.exclude_rids.is_empty():
		return "the trace is unbound, names materials by shape or leaves bodies out"
	return ""


## Each weapon's rounds, and proof that no listener changed a shot since the world fired it.
func _send_rounds(fired: PackedFloat64Array, by_row: Dictionary[int, GSShot]) -> String:
	return _rows.send_rounds(self, world, fired, by_row, false)


func _send_space() -> String:
	var trace := manager.trace as GSTracePhysics
	var glass: Object = trace.get(&"glass")  # perf-lint: allow dynamic_call only a trace with glass has it, on a tick with a shot
	var panes: int = glass.glass_mask if glass != null else 0
	var pane_key := 0
	if panes != 0:
		pane_key = hash([glass.centre, glass.radius, glass.world_mask, glass.block_shots])  # perf-lint: allow alloc only a map with glass, on a tick with a shot
	var key: Array[int] = [trace.get_instance_id(), trace._world.get_instance_id(), trace.collision_mask, panes,  # perf-lint: allow alloc only on a tick with a shot
		manager.sheet_thickness.hash(), pane_key]
	if key == _space_key:
		return ""
	world.set_space(trace._world, trace.collision_mask, trace.collision_mask, _surface)
	if panes != 0 and not world.set_glass(glass.centre, glass.radius, panes, glass.world_mask, glass.block_shots):
		return "the map's glass was refused"
	world.set_shown(shown)
	_space_key = key
	return ""


## What a round meets in [param collider]: `[material, resistance, ricochet, sheet, pane]`. Asked once per collider.
func _surface(collider: Object) -> PackedFloat64Array:
	var trace := manager.trace
	var material: StringName = trace.material_fn.call(collider) if trace.material_fn.is_valid() else &""  # perf-lint: allow dynamic_call the trace's own hook, once per collider
	var number := _materials.find(material)
	if number < 0:
		number = _materials.size()
		_materials.append(material)
	var sheets := manager.sheet_thickness
	return PackedFloat64Array([float(number), _walls.resistance_of(material) if _walls != null else 0.0,  # perf-lint: allow alloc once per collider
		float(_walls != null and _wall_ricochets.has(String(material))),
		float(sheets.get(material, sheets.get(String(material), 0.0))),
		float(collider is Node and collider.has_method(&"hurt") and collider.has_method(&"is_broken"))])  # perf-lint: allow dynamic_call once per collider


func _send_rules() -> String:
	var rules := manager.rules
	var config := manager.config
	var sent: Dictionary[String, Variant] = {  # perf-lint: allow alloc only on a tick with a shot
		"friendly_fire": rules.friendly_fire, "friendly_scale": rules.friendly_scale, "friendly_reflect": rules.friendly_reflect,
		"pass_through_team_mate_at_muzzle": rules.pass_through_team_mate_at_muzzle, "pass_through_team_mates": rules.pass_through_team_mates,
		"self_damage": rules.self_damage, "hit_groups": rules.hit_groups and manager.resolver.hit_groups != null, "hitzones": rules.hitzones,
		"critical_headshots": rules.critical_headshots, "critical_chance": rules.critical_chance, "critical_scale": rules.critical_scale,
		"falloff": rules.falloff, "minimum": rules.minimum, "maximum": rules.maximum,
		"plain_type": int(defs.call(&"type_of", manager.damage_type(&""))), "damage_scale": config.damage_scale,  # perf-lint: allow dynamic_call only on a tick with a shot; gs-weapon is reached by name
		"lag_compensation": config.lag_compensation and manager.rewind_fn.is_valid() and manager.restore_fn.is_valid(),
		"max_rewind": config.max_rewind_sec() * float(config.tick_rate),
	}
	if sent == _rules_sent:
		return ""
	var plain: Dictionary = {}  # perf-lint: allow all the extension takes an untyped one; only when a rule changed
	plain.assign(sent)
	if not world.set_damage_rules(plain):
		return "the damage rules were refused"
	_rules_sent = sent
	return ""


## Runs the shots from row [param from] on. The row the script must resolve itself, or -1 when all are done.
func run(from: int) -> int:
	return _rows.run(self, world, from)


func _clear_rows() -> void:
	if _rows != null:
		_rows.clear()


## Row [param index]'s outcome on [param shot], applied and told as [method GSCombatManager.resolve_shot] does.
func raise(index: int, shot: GSShot) -> void:
	_rows.raise(self, index, shot)
