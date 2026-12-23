extends RefCounted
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
const FIRED := 44
const HURT := 26
const MARK := 21
const SET_ROW := 20
const BOX_ROW := 24
const PHYSICS_TRACE := preload("../trace/gs_trace_physics.gd")
## Native refusal codes, as [method GSDamage.refuse] words them; 2 and 5 are finished in [method _refusal].
const REFUSALS: PackedStringArray = ["", "no damage type", "immune to ", "self damage is off", "friendly fire is off",
	"below the minimum of ", "refused by the game", "no health", "victim is already dead", "victim is invulnerable", "spawn protection"]

## What the world holds for one entity.
class Seat extends RefCounted:
	var id := 0
	var set_node: GSHitboxSet = null
	var boxes: Array[GSHitbox] = []
	var owner_id := 0
	var health: GSHealth = null
	var was_alive := false
	var immune := PackedInt64Array()
	var owed := true
	## Every box is round about the body's upright axis, so where the body faces moves none of them.
	var upright := false
	## Where the body faced when its rig was sent: the world poses a set at the feet, with no turn of its own.
	var turn := Basis.IDENTITY

var world: Object = null
var manager: GSCombatManager = null
## The weapon exporter (gs_weapon_native_world.gd) and its defs: type and weapon numbers.
var exporter: Object = null
var defs: Object = null
## `(shooter, view_tick) -> PackedFloat64Array` rows `[id, feet xyz, crouch or -1]`; needed when the manager rewinds.
var shown: Callable = Callable()
## `(id) -> PackedFloat64Array [dealt, taken, safe, guarded until tick]`: what [member adjust_known] does, as numbers.
var standing: Callable = Callable()
## The [member GSDamageResolver.adjust] that [member standing] and [member calm] stand for; any other keeps the script.
var adjust_known: Callable = Callable()
## Nothing hurts anybody (warmup), and whether world damage goes through spawn protection.
var calm := false
var world_passes_guard := false
## Trace scripts that trace as [GSTracePhysics] does, a `glass` property (GSMapGlassSight) included.
var known_traces: Array[Script] = []
## The boxes' height at full crouch as a share of standing; NAN: they do not follow the crouch.
var crouch_ratio := NAN

## Counters: shots, hits and kills raised from the world, shots it handed back, and hits whose health differed.
var shots := 0
var hits := 0
var kills := 0
var handed_back := 0
var mismatches := 0
var mismatch := ""

var _seats: Dictionary[int, Seat] = {}
var _order := PackedInt64Array()
var _rigs_owed := true
var _sets := PackedFloat64Array()
var _boxes := PackedFloat64Array()
var _ratios := PackedFloat64Array()
var _groups: Array[StringName] = [GSHitGroup.GENERIC, GSHitGroup.HEAD, GSHitGroup.CHEST, GSHitGroup.STOMACH, GSHitGroup.ARM,
	GSHitGroup.LEG, GSHitGroup.NECK, GSHitGroup.HAND, GSHitGroup.FOOT, GSHitGroup.KNEE]
var _group_index: Dictionary[StringName, int] = {}
var _scales := PackedFloat64Array()
var _types_sent := -1
var _rules_sent: Dictionary[String, Variant] = {}
var _materials: Array[StringName] = []
var _walls: GSPenetration = null
var _wall_materials: Dictionary = {}  # perf-lint: allow untyped_array a copy of GSPenetration's own untyped table
var _wall_ricochets: Array = []  # perf-lint: allow untyped_array a copy of GSPenetration's own list
var _wall_default := 0.0
var _space_key: Array[int] = []
var _pens: Dictionary[int, PackedFloat64Array] = {}
var _zones: Dictionary[int, PackedFloat64Array] = {}
var _hurts := PackedFloat64Array()
var _marks := PackedFloat64Array()
var _hurt_at: Dictionary[int, int] = {}
var _mark_at: Dictionary[int, int] = {}
var _dead: Dictionary[int, bool] = {}


## Takes [param sim_world]; false when it is too old for this.
func open(sim_world: Object) -> bool:
	reset()
	world = null
	if sim_world == null or not sim_world.has_method(&"set_space") or not sim_world.has_method(&"shots"):  # perf-lint: allow dynamic_call once per world
		return false
	world = sim_world
	return true


## Forgets what was sent: the world was bound to another table, or the manager is a new one.
func reset() -> void:
	_seats.clear()
	_order.clear()
	_rigs_owed = true
	_types_sent = -1
	_scales = PackedFloat64Array()
	_rules_sent.clear()
	_pens.clear()
	_zones.clear()
	_space_key.clear()
	_walls = null
	_clear_rows()


func bind(to: GSCombatManager) -> void:
	if to != manager:
		reset()
		manager = to


## The world put a fresh player in [param id]'s place: its target went with the old one.
func owe(id: int) -> void:
	var seat_of: Seat = _seats.get(id)
	if seat_of != null:
		seat_of.owed = true


## Before the exporter's refresh: the plain type is numbered with the weapons' own.
func prepare() -> void:
	if manager != null:
		defs.call(&"type_of", manager.damage_type(&""))  # perf-lint: allow dynamic_call once per tick; gs-weapon is reached by name


## After the exporter's refresh and before the orders: every entity's rig and target.
func seat(ids: PackedInt64Array) -> void:
	if manager == null:
		return
	if ids != _order:
		_reseat(ids)
	for id in _order:
		var s: Seat = _seats[id]
		_look(s)
	if _rigs_owed:
		_send_rigs()
	for id in _order:
		var s: Seat = _seats[id]
		if s.owed and s.health != null and s.set_node != null:
			s.owed = not world.set_target(id, _order.find(id), {"alive": s.health.alive}, s.immune)  # perf-lint: allow alloc only for a target that changed
	_send_types()


func _reseat(ids: PackedInt64Array) -> void:
	var kept: Dictionary[int, Seat] = {}  # perf-lint: allow alloc only when somebody joined or left
	for id in ids:
		var s: Seat = _seats.get(id)
		if s == null:
			s = Seat.new()  # perf-lint: allow alloc only when somebody joined or left
			s.id = id
		s.owed = true
		kept[id] = s
	_seats = kept
	_order = ids.duplicate()  # perf-lint: allow alloc only when somebody joined or left
	_rigs_owed = true


## What of [param s] changed since it was sent.
func _look(s: Seat) -> void:
	var health := manager.health_of(s.id)
	if health != s.health:
		s.health = health
		s.owed = true
	if health != null:
		if health.alive and not s.was_alive:
			s.owed = true
		s.was_alive = health.alive
	if not _rig_stands(s):
		_rigs_owed = true
		s.owed = true
	var immune := _immune(s.id)
	if immune != s.immune:
		s.immune = immune
		s.owed = true


func _rig_stands(s: Seat) -> bool:
	var set_node := manager.hitboxes_of(s.id)
	if set_node != s.set_node:
		return false
	if set_node == null:
		return true
	var owner := set_node.entity_owner()
	return set_node.hitboxes().size() == s.boxes.size() and (owner.get_instance_id() if owner != null else 0) == s.owner_id


func _immune(id: int) -> PackedInt64Array:
	var out := PackedInt64Array()
	var immunity := manager.resolver.immunity
	if immunity == null:
		return out
	for kind: StringName in immunity.kinds_of(id):
		out.append(-1 if kind == GSDamageImmunity.ALL else int(defs.call(&"type_of", manager.damage_type(kind))))  # perf-lint: allow dynamic_call only for an entity with immunities
	return out


func _send_rigs() -> void:
	_sets.clear()
	_boxes.clear()
	_ratios.clear()
	for id in _order:
		_rig_rows(_seats[id], _sets, _boxes)
		_ratios.append(crouch_ratio if is_finite(crouch_ratio) else 1.0)
	_rigs_owed = not world.set_rigs(_sets, _boxes, _ratios)


## The rigs again when a body with boxes beside its axis faces elsewhere than it did when they were sent.
func _turn_rigs() -> bool:
	var turned := false
	for i in _order.size():
		var s: Seat = _seats[_order[i]]
		if s.set_node == null or s.health == null or s.upright:
			continue
		var turn := (s.set_node.get_parent() as Node3D).global_basis
		if turn != s.turn:
			s.turn = turn
			_put_transform(_sets, i * SET_ROW + 7, Transform3D(turn, Vector3.ZERO) * s.set_node.transform)
			turned = true
	return not turned or world.set_rigs(_sets, _boxes, _ratios)


func _rig_rows(s: Seat, sets: PackedFloat64Array, boxes: PackedFloat64Array) -> void:
	s.set_node = manager.hitboxes_of(s.id)
	s.boxes.clear()
	s.owner_id = 0
	s.turn = Basis.IDENTITY
	var at := sets.size()
	sets.resize(at + SET_ROW)
	sets[at] = float(s.id)
	_put_transform(sets, at + 7, Transform3D.IDENTITY)
	if s.set_node == null:
		return
	var owner := s.set_node.entity_owner()
	s.owner_id = owner.get_instance_id() if owner != null else 0
	s.boxes.assign(s.set_node.hitboxes())
	sets[at + 1] = float(s.boxes.size())
	sets[at + 2] = s.set_node.bounds_offset.x
	sets[at + 3] = s.set_node.bounds_offset.y
	sets[at + 4] = s.set_node.bounds_offset.z
	sets[at + 5] = s.set_node.bounds_radius
	_put_transform(sets, at + 7, s.set_node.transform)
	s.upright = _on_axis(s.set_node.transform) and is_zero_approx(Vector2(s.set_node.bounds_offset.x, s.set_node.bounds_offset.z).length())
	for box in s.boxes:
		s.upright = s.upright and box.shape != GSHitbox.Shape.BOX and _on_axis(box.transform)
		_box_row(box, boxes)


static func _on_axis(t: Transform3D) -> bool:
	return is_zero_approx(t.origin.x) and is_zero_approx(t.origin.z) and t.basis.y.is_equal_approx(Vector3.UP)


func _box_row(box: GSHitbox, boxes: PackedFloat64Array) -> void:
	var b := boxes.size()
	boxes.resize(b + BOX_ROW)
	boxes[b] = float(box.shape)
	boxes[b + 1] = box.radius
	boxes[b + 2] = box.height
	boxes[b + 3] = box.half_extents.x
	boxes[b + 4] = box.half_extents.y
	boxes[b + 5] = box.half_extents.z
	boxes[b + 6] = box.damage_scale
	boxes[b + 7] = float(box.precedence)
	boxes[b + 8] = float(_group_number(box.effective_group()))
	boxes[b + 9] = NAN
	boxes[b + 10] = NAN
	if is_finite(crouch_ratio):
		# The standing figures, noted once: a box read while its owner crouches is already short.
		if not box.has_meta(&"stand_y"):
			box.set_meta(&"stand_y", box.position.y)
			box.set_meta(&"stand_h", box.height)
		boxes[b + 9] = float(box.get_meta(&"stand_y"))
		boxes[b + 10] = float(box.get_meta(&"stand_h"))
	_put_transform(boxes, b + 11, box.transform)


static func _put_transform(out: PackedFloat64Array, at: int, t: Transform3D) -> void:
	for row in 3:
		out[at + row * 3] = t.basis.x[row]
		out[at + row * 3 + 1] = t.basis.y[row]
		out[at + row * 3 + 2] = t.basis.z[row]
		out[at + 9 + row] = t.origin[row]


func _group_number(group: StringName) -> int:
	if _group_index.is_empty():
		for i in _groups.size():
			_group_index[_groups[i]] = i
	if not _group_index.has(group):
		_group_index[group] = _groups.size()
		_groups.append(group)
	return _group_index[group]


## The damage types and the hit groups' scales. The exporter sends them too, so it is told the scales.
func _send_types() -> void:
	var groups := manager.resolver.hit_groups
	var scales := PackedFloat64Array()
	if groups != null:
		for group in groups.names():
			_group_number(StringName(group))  # perf-lint: allow alloc once per tick, one per hit group
		for group in _groups:
			scales.append(groups.multiplier(group))
	var known: int = defs.types.size()
	if known == _types_sent and scales == _scales:
		return
	exporter.hit_groups = scales
	if world.set_damage_types(defs.type_rows(), scales):
		_types_sent = known
		_scales = scales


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


## Rigs as they stand now, and every target's vitals and standing.
func _send_bodies() -> String:
	var targets := 0
	for id in _order:
		var s: Seat = _seats[id]
		if s.set_node == null or s.health == null:
			continue
		if s.owed or not _rig_stands(s):
			return "a target changed within the tick"
		var why := _posed(s)
		if not why.is_empty():
			return why
		targets += 1
		if not send_vitals(s.id):
			return "a target was refused"
		if standing.is_valid():
			var row: PackedFloat64Array = standing.call(id)  # perf-lint: allow dynamic_call the game's hook, only on a tick with a shot
			world.set_standing(id, row[0], row[1], row[2] != 0.0, int(row[3]))
	if not _turn_rigs():
		return "the turned rigs were refused"
	if targets != manager._set_list.size():
		return "a hit box set that is not a player's"
	world.set_calm(calm, world_passes_guard)
	return ""


func _posed(s: Seat) -> String:
	var root := s.set_node.get_parent() as Node3D
	if root == null:
		return "a hit box set without a body"
	var turn := root.global_basis
	if not (turn.y.is_equal_approx(Vector3.UP) and turn.is_conformal()):
		return "a target's body leans or is scaled"
	if s.set_node.enabled != s.health.alive:
		return "a living target's zones are off, or a dead one's on"
	for box in s.boxes:
		if not box.enabled or box.get_parent() != s.set_node:
			return "a hit box is off or hangs elsewhere"
	return ""


## [param id]'s health as the script has it, sent again after the script resolved a shot in between.
func send_vitals(id: int) -> bool:
	var h: GSHealth = _seats[id].health
	return world.set_vitals(id, PackedFloat64Array([h.health, h.max_health, h.overheal_cap, h.armour, h.max_armour,  # perf-lint: allow alloc only on a tick with a shot
		float(h.alive), float(h.invulnerable), float(h.invulnerable_until_tick), float(h.cannot_die), h.last_stand_health,
		float(h.spawn_protection_ticks), float(h.regen_delay_ticks()), float(h.last_damage_tick), h.damage_taken]))


func resend_vitals() -> void:
	for id in _order:
		if _seats[id].health != null and _seats[id].set_node != null:
			send_vitals(id)


## Each weapon's rounds, and proof that no listener changed a shot since the world fired it.
func _send_rounds(fired: PackedFloat64Array, by_row: Dictionary[int, GSShot]) -> String:
	var seen: Dictionary[int, PackedFloat64Array] = {}  # perf-lint: allow alloc only on a tick with a shot
	for index in by_row:
		var shot := by_row[index]
		var at := index * FIRED
		if shot.deferred or shot.tick < 0:
			return "a round that flies"
		if not _as_fired(fired, at, shot):
			return "a listener changed the shot"
		var believed: Vector3 = manager._origins.get(shot.attacker, shot.origin)
		if believed.distance_to(shot.origin) > manager.config.max_origin_error:
			return "a shot from somewhere else than its shooter"
		var pen := _pen_of(shot)
		if pen != null and not _same_walls(pen):
			return "a round with its own table of materials"
		var weapon := int(fired[at + 2])
		var row := _pen_row(pen)
		if seen.has(weapon) and seen[weapon] != row:
			return "two kinds of round from one weapon in a tick"
		seen[weapon] = row
		var zones := _zone_row(pen)
		if _pens.has(weapon) and _pens[weapon] == row and _zones[weapon] == zones:
			continue
		if not world.set_rounds(weapon, row, zones, false):
			return "a weapon's rounds were refused"
		_pens[weapon] = row
		_zones[weapon] = zones
	return ""


static func _as_fired(fired: PackedFloat64Array, at: int, shot: GSShot) -> bool:
	return shot.attacker == int(fired[at]) \
		and shot.origin.is_equal_approx(Vector3(fired[at + 6], fired[at + 7], fired[at + 8])) \
		and is_equal_approx(shot.damage, fired[at + 12]) and is_equal_approx(shot.max_range, fired[at + 14]) \
		and shot.pellets.size() == int(fired[at + 26]) - int(fired[at + 25]) \
		and is_equal_approx(shot.splash_radius, fired[at + 17]) and is_equal_approx(shot.splash_damage, fired[at + 18])


func _pen_of(shot: GSShot) -> GSPenetration:
	var pen := shot.penetration
	if pen == null or not manager.penetration_enabled or not pen.enabled():
		return null
	pen = pen.duplicate_scaled(manager.penetration_scale)
	return pen if pen.enabled() else null


## Resistances are the world's per surface: the first round's table is everybody's.
func _same_walls(pen: GSPenetration) -> bool:
	if _walls == null:
		_walls = pen
		_wall_materials = pen.materials.duplicate()  # perf-lint: allow alloc once per manager
		_wall_ricochets = Array(pen.ricochet_materials)  # perf-lint: allow alloc once per manager
		_wall_default = pen.default_resistance
		_space_key.clear()
		return true
	return pen.default_resistance == _wall_default and pen.materials == _wall_materials and Array(pen.ricochet_materials) == _wall_ricochets  # perf-lint: allow alloc once per shot that goes through walls


func _pen_row(pen: GSPenetration) -> PackedFloat64Array:
	if pen == null:
		return PackedFloat64Array()
	return PackedFloat64Array([pen.power, pen.max_depth, pen.body_cost, pen.speed, pen.reference_speed, pen.min_damage,  # perf-lint: allow alloc once per shot
		float(pen.max_passes), pen.ricochet_angle, pen.ricochet_keep, float(pen.max_ricochets),
		float(manager.ricochet_enabled), float(manager.penetration_players)])


func _zone_row(pen: GSPenetration) -> PackedFloat64Array:
	var out := PackedFloat64Array()
	if pen == null:
		return out
	for group in _groups:
		var zone := group if manager.rules.hitzones else GSHitzone.coarse(group)
		out.append(float(pen.body_zones.get(zone, pen.body_zones.get(String(zone), 1.0))))
	return out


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
	var stop: int = world.shots(from)
	_hurts = world.hurts()
	_marks = world.marks()
	_hurt_at.clear()
	_mark_at.clear()
	for at in range(_hurts.size() - HURT, -1, -HURT):
		_hurt_at[int(_hurts[at])] = at
	for at in range(_marks.size() - MARK, -1, -MARK):
		_mark_at[int(_marks[at])] = at
	for index in world.refused():
		_dead[index] = true
	if stop >= 0:
		handed_back += 1
	return stop


func _clear_rows() -> void:
	_hurts.clear()
	_marks.clear()
	_hurt_at.clear()
	_mark_at.clear()
	_dead.clear()


## Row [param index]'s outcome on [param shot], applied and told as [method GSCombatManager.resolve_shot] does.
func raise(index: int, shot: GSShot) -> void:
	var m := manager
	if _dead.has(index):
		m._shots_refused += 1
		m.shot_refused.emit(shot, "shooter is dead")
		return
	_raise_marks(index, shot)
	var native_lost := PackedFloat64Array()
	var at: int = _hurt_at.get(index, _hurts.size())
	while at < _hurts.size() and int(_hurts[at]) == index:
		shot.damages.append(_damage_at(at, shot))
		native_lost.append(_hurts[at + 22])
		at += HURT
	# By index over what the world settled: a reflection is a row of its own there.
	for i in native_lost.size():
		_apply(shot.damages[i], native_lost[i])
	m._shots_resolved += 1
	shots += 1
	if m.config.trace_shots:
		for damage in shot.damages:
			GSLog.debug(m.CHANNEL, "damage", damage.describe())
	m.shot_resolved.emit(shot)


func _apply(damage: GSDamage, native_lost: float) -> void:
	if damage.refused:
		return
	var m := manager
	var health := m.health_of(damage.victim)
	if health == null:
		return
	health.apply(damage)
	if damage.refused or absf(damage.health_lost - native_lost) > 0.01:
		mismatches += 1
		mismatch = "%d on %d: world %.3f, script %.3f %s" % [damage.attacker, damage.victim, native_lost, damage.health_lost, damage.refusal]  # perf-lint: allow string_build only when the two disagree
	if damage.refused:
		return
	hits += 1
	m.damage_applied.emit(damage)
	m._emit_limb_hit(damage)
	if damage.lethal:
		kills += 1
		m.entity_killed.emit(damage.victim, damage)


func _damage_at(at: int, shot: GSShot) -> GSDamage:
	var r := _hurts
	var damage := GSDamage.make(int(r[at + 1]), int(r[at + 2]), r[at + 3], defs.type_at(int(r[at + 4])))
	damage.hit_group = _groups[int(r[at + 5])]
	damage.point = Vector3(r[at + 6], r[at + 7], r[at + 8])
	damage.direction = Vector3(r[at + 9], r[at + 10], r[at + 11])
	damage.distance = r[at + 12]
	damage.weapon_id = shot.weapon_id
	damage.tick = int(r[at + 14])
	damage.critical = r[at + 15] != 0.0
	if r[at + 16] > 0.0:
		damage.context["penetrated"] = int(r[at + 16])
		damage.context["wallbang"] = r[at + 17] != 0.0
	if r[at + 18] != 0.0:
		damage.context["ricochet"] = int(r[at + 18])
	if r[at + 19] != 0.0:
		damage.context["reflected_from"] = int(r[at + 19])
	if r[at + 25] != 0.0:
		damage.context["traded"] = true
	var box := int(r[at + 24])
	var s: Seat = _seats.get(damage.victim)
	if box >= 0 and s != null and box < s.boxes.size():
		_name_box(damage, s.boxes[box])
	var code := int(r[at + 20])
	if code > 0:
		damage.refuse(_refusal(code, damage))
	return damage


static func _name_box(damage: GSDamage, box: GSHitbox) -> void:
	damage.limb = box.limb
	damage.context["entity"] = box.resolve_owner()
	var hit := GSHitbox.Hit.new()  # perf-lint: allow alloc one per body a shot met
	hit.point = damage.point
	hit.hitbox = box
	hit.group = damage.hit_group
	hit.limb = box.limb
	GSHitzone.annotate(damage, hit, damage.direction)


func _refusal(code: int, damage: GSDamage) -> String:
	var said := REFUSALS[mini(code, REFUSALS.size() - 1)]
	if code == 2 and damage.type != null:
		return said + String(damage.type.id)  # perf-lint: allow string_build refusal path only
	if code == 5:
		return said + "%.1f" % manager.rules.minimum  # perf-lint: allow string_build refusal path only
	return said


func _v(at: int) -> Vector3:
	return Vector3(_marks[at], _marks[at + 1], _marks[at + 2])


## Impacts, walls gone through and ricochets, and the trace's observers told what flew.
func _raise_marks(index: int, shot: GSShot) -> void:
	var trace := manager.trace
	var flight := Flight.new(shot, trace.ray_observer)
	var at: int = _mark_at.get(index, _marks.size())
	while at < _marks.size() and int(_marks[at]) == index:
		var e := at + 1
		var pellet := int(_marks[e + 1])
		match int(_marks[e]):
			1:
				shot.impacts.append(_v(e + 2))
				flight.met(pellet, _v(e + 2))
			3:
				shot.penetrations.append({"pellet": pellet, "material": _materials[int(_marks[e + 14])], "thickness": _marks[e + 15],  # perf-lint: allow alloc one per wall gone through
					"cost": _marks[e + 16], "entry": _v(e + 2), "exit": _v(e + 5), "entry_normal": _v(e + 8), "exit_normal": _v(e + 11),
					"sheet": _marks[e + 17] != 0.0})
			4:
				shot.ricochets.append({"pellet": pellet, "material": _materials[int(_marks[e + 14])], "point": _v(e + 2),  # perf-lint: allow alloc one per ricochet
					"normal": _v(e + 5), "angle": _marks[e + 15], "direction": _v(e + 8)})
				flight.turned(pellet, _v(e + 2), _v(e + 8))
		at += MARK
	flight.done()
	if shot.splash_radius > 0.0 and not shot.impacts.is_empty() and trace.sphere_observer.is_valid():
		trace.sphere_observer.call(shot.impacts[0], shot.splash_radius)  # perf-lint: allow dynamic_call the trace's own hook, once per explosive shot


## A shot's pellets as `ray_observer` hears them: one ray each, and one more per ricochet.
class Flight extends RefCounted:
	var _shot: GSShot
	var _tell: Callable
	var _pellet := -1
	var _from := Vector3.ZERO
	var _along := Vector3.ZERO
	var _far := 0.0

	func _init(shot: GSShot, tell: Callable) -> void:
		_shot = shot
		_tell = tell

	func met(pellet: int, point: Vector3) -> void:
		_to(pellet)
		_far = _from.distance_to(point)

	func turned(pellet: int, point: Vector3, along: Vector3) -> void:
		_to(pellet)
		_far = _from.distance_to(point)
		_say()
		_from = point
		_along = along
		_far = _shot.max_range

	func done() -> void:
		_to(_shot.pellets.size())

	func _to(pellet: int) -> void:
		while _pellet < pellet:
			if _pellet >= 0:
				_say()
			_pellet += 1
			if _pellet < _shot.pellets.size():
				_from = _shot.origin
				_along = _shot.pellets[_pellet]
				_far = _shot.max_range

	func _say() -> void:
		if _tell.is_valid():
			_tell.call(_from, _along, _far)  # perf-lint: allow dynamic_call the trace's own hook, once per pellet
