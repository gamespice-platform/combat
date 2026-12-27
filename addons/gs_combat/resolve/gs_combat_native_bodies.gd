extends RefCounted
## The bodies half of gs_combat_native_world.gd: who can be hit in gs-sim's `GSSimWorld`, with which boxes and vitals.
##
## What the world holds stays there: a rig, vitals and standing go over again only when they changed here or the world
## says its target was made anew. Sets that belong to no player of the table go over as guests, unrewound.

const SET_ROW := 20
const BOX_ROW := 24
const GUEST_ROW := 19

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
	## The rig's rows, kept until its set's revision moves.
	var rig_owed := true
	var rig_seen := -1
	var set_row := PackedFloat64Array()
	var box_rows := PackedFloat64Array()
	## The set is a plain [GSHitboxSet]: its revision tells every change.
	var stock := false
	## A box is off or hangs elsewhere: the world does not know such a rig.
	var misfit := false
	## Its place among the rigs, for a guest.
	var rig_at := -1
	## The world holds its vitals as of [member guard_seen], and its standing as [member stood].
	var told := false
	var guard_seen := -1
	var stood := PackedFloat64Array()

var world: Object = null
var manager: GSCombatManager = null
## The weapon exporter (gs_weapon_native_world.gd) and its defs: type and weapon numbers.
var exporter: Object = null
var defs: Object = null
## `(id) -> PackedFloat64Array [dealt, taken, safe, guarded until tick]`: what [member adjust_known] does, as numbers.
var standing: Callable = Callable()
## `() -> PackedInt64Array`: whose [member standing] may answer otherwise than when it was last asked, each named once.
## Unset, every target is asked on every tick with a shot.
var standing_moved: Callable = Callable()
## Nothing hurts anybody (warmup), and whether world damage goes through spawn protection.
var calm := false
var world_passes_guard := false
## The boxes' height at full crouch as a share of standing; NAN: they do not follow the crouch.
var crouch_ratio := NAN

var _seats: Dictionary[int, Seat] = {}
var _order := PackedInt64Array()
## Targets that are no players of the table (monsters, dummies), when the world takes such.
var _guests: Dictionary[int, Seat] = {}
var _guest_order := PackedInt64Array()
var _sets_seen := -1
var _ratio_sent := NAN
var _takes_guests := false
var _tells_stale := false
## gs-sim's `GSSimBodyTurns`, which reads how the bodies stand; null without the library.
var _turns: Object = ClassDB.instantiate(&"GSSimBodyTurns") if ClassDB.class_exists(&"GSSimBodyTurns") else null
## The manager's stamps as of the last look at every seat; [member _stamps_tell] when nothing can change behind them.
var _stamps_tell := false
## `_turns` holds every target as it was last looked at (gs-sim 133), so a tick on which none moved visits no seat.
var _held := false
var _held_targets := 0
var _holds: bool = _turns != null and _turns.has_method(&"hold")
## Every target is asked how it stands on the next tick with a shot.
var _ask_all := true
var _sets_stamp := -1
var _healths_stamp := -1
var _immunity: GSDamageImmunity = null
var _immunity_stamp := -1
var _rigs_owed := true
var _sets := PackedFloat64Array()
var _boxes := PackedFloat64Array()
var _ratios := PackedFloat64Array()
var _groups: Array[StringName] = [GSHitGroup.GENERIC, GSHitGroup.HEAD, GSHitGroup.CHEST, GSHitGroup.STOMACH, GSHitGroup.ARM,
	GSHitGroup.LEG, GSHitGroup.NECK, GSHitGroup.HAND, GSHitGroup.FOOT, GSHitGroup.KNEE]
var _group_index: Dictionary[StringName, int] = {}
var _scales := PackedFloat64Array()
var _types_sent := -1


## [member standing_moved] lost track of who moved: every target is asked again.
func ask_all() -> void:
	_ask_all = true


## After the exporter's refresh and before the orders: every entity's rig and target.
# native-twin: GSSimBodyTurns.still
func seat(ids: PackedInt64Array) -> void:
	if manager == null:
		return
	if ids != _order:
		_reseat(ids)
	if manager.sets_revision != _sets_seen:
		_reseat_guests()
	if not is_same(crouch_ratio, _ratio_sent):
		_owe_rigs()
	var quiet := _quiet()
	if quiet and _hold() and _turns.still(false):
		_send_types()
		return
	_held = false
	for id in _order:
		var s: Seat = _seats[id]
		if not quiet or not _settled(s):
			_look(s)
	for id in _guest_order:
		var s: Seat = _guests[id]
		if not quiet or not _settled(s):
			_look(s)
	if not quiet:
		_note_stamps()
	if _rigs_owed:
		_send_rigs()
	for i in _order.size():
		var s: Seat = _seats[_order[i]]
		if s.owed and s.health != null and s.set_node != null:
			s.told = false
			s.owed = not world.set_target(s.id, i, {"alive": s.health.alive}, s.immune)  # perf-lint: allow alloc only for a target that changed
	_send_guests()
	_send_types()


## Whether `_turns` holds every target as it stands here. Not while something is still to be sent, nor for a rig or an
## immunity that has to be looked at each tick.
func _hold() -> bool:
	if _held or not _holds or _rigs_owed:
		return _held and not _rigs_owed
	var healths: Array  # perf-lint: allow untyped_array only when a target changed; the native side takes a plain array
	var numbers := PackedInt64Array()
	_held_targets = 0
	if _hold_seats(_order, _seats, 0, healths, numbers) and _hold_seats(_guest_order, _guests, 1, healths, numbers):
		_held = _turns.hold(healths, numbers)
	return _held


# hot-script: only after a target changed
func _hold_seats(ids: PackedInt64Array, seats: Dictionary[int, Seat], guest: int, healths: Array, numbers: PackedInt64Array) -> bool:  # perf-lint: allow untyped_array only when a target changed
	for id in ids:
		var s := seats[id]
		if s.health == null or s.set_node == null:
			if guest != 0:
				return false
			healths.append(null)
			numbers.append_array([0, 0, 0, 0, 0])  # perf-lint: allow alloc only after a target changed
			continue
		if s.owed or s.rig_owed or not s.stock or s.misfit or not s.immune.is_empty():
			return false
		var asked := s.told and not (standing.is_valid() and s.stood.is_empty())
		healths.append(s.health)
		numbers.append_array([int(s.was_alive), s.rig_seen, s.owner_id, s.guard_seen if asked else -1, guest])  # perf-lint: allow alloc only after a target changed
		_held_targets += 1
	return true


## No set, health or immunity came, went or was written since [method _note_stamps].
func _quiet() -> bool:
	return (_stamps_tell and manager.sets_revision == _sets_stamp and manager.healths_revision == _healths_stamp
		and manager.resolver.immunity == _immunity and (_immunity == null or _immunity.revision == _immunity_stamp))


## Every seat was just looked at. A game's own manager or immunity may answer from elsewhere, so it is asked each tick.
func _note_stamps() -> void:
	_immunity = manager.resolver.immunity
	_immunity_stamp = _immunity.revision if _immunity != null else -1
	_sets_stamp = manager.sets_revision
	_healths_stamp = manager.healths_revision
	_stamps_tell = manager.get_script() == GSCombatManager and (_immunity == null or _immunity.get_script() == GSDamageImmunity)


## On a quiet tick, whether [method _look] would find nothing new about [param s].
func _settled(s: Seat) -> bool:
	return s.health != null and s.health.alive == s.was_alive and s.immune.is_empty() and _rig_unmoved(s)


## On a quiet tick, whether [method _rig_stands] would hold.
func _rig_unmoved(s: Seat) -> bool:
	return s.stock and is_instance_valid(s.set_node) and s.set_node.revision == s.rig_seen and is_instance_id_valid(s.owner_id)


func _owe_rigs() -> void:
	_held = false
	_ratio_sent = crouch_ratio
	_rigs_owed = true
	for id in _order:
		_seats[id].rig_owed = true


## The sets registered beside the table's players. One that left goes at once: its id may come back as another body.
func _reseat_guests() -> void:
	_sets_seen = manager.sets_revision
	if not _takes_guests:
		return
	var ids := PackedInt64Array()
	for id in manager._sets:
		if not _seats.has(id):
			ids.append(id)
	if ids == _guest_order:
		return
	var kept: Dictionary[int, Seat] = {}  # perf-lint: allow alloc only when a target came or went
	for id in ids:
		var s: Seat = _guests.get(id)
		if s == null:
			s = Seat.new()  # perf-lint: allow alloc only when a target came or went
			s.id = id
		kept[id] = s
	for id in _guest_order:
		if not kept.has(id):
			world.remove_guest(id)
	_guests = kept
	_guest_order = ids
	_rigs_owed = true


func _send_guests() -> void:
	for id in _guest_order:
		var s := _guests[id]
		if s.owed and not _rigs_owed and s.health != null and s.set_node != null:
			s.told = false
			s.owed = not world.set_guest(id, s.rig_at, _team_of(id), {"alive": s.health.alive}, s.immune)  # perf-lint: allow alloc only for a target that changed


func _team_of(id: int) -> int:
	var team_of := manager.resolver.team_of
	return int(team_of.call(id)) if team_of.is_valid() else 0  # perf-lint: allow dynamic_call the game's hook, for a guest that changed or on a tick with a shot


## Guests that came or went since [method seat]: a script turn killed one, or one appeared.
func _follow_guests() -> void:
	if manager.sets_revision == _sets_seen:
		return
	_reseat_guests()
	for id in _guest_order:
		_look(_guests[id])
	if _rigs_owed:
		_send_rigs()
	_send_guests()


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
	_sets_seen = -1
	_rigs_owed = true


## What of [param s] changed since it was sent.
func _look(s: Seat) -> void:
	var health := manager.health_of(s.id)
	if health != s.health:
		s.health = health
		s.owed = true
		# Who is asked how it stands goes over with the rigs.
		_rigs_owed = true
	if health != null:
		if health.alive and not s.was_alive:
			s.owed = true
		s.was_alive = health.alive
	if not _rig_stands(s):
		_rigs_owed = true
		s.rig_owed = true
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
	return set_node.revision == s.rig_seen and (owner.get_instance_id() if owner != null else 0) == s.owner_id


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
		_add_rig(_seats[id], crouch_ratio)
	for i in _guest_order.size():
		var s := _guests[_guest_order[i]]
		_add_rig(s, NAN)
		if s.rig_at != _order.size() + i:
			s.rig_at = _order.size() + i
			s.owed = true
	_rigs_owed = not world.set_rigs(_sets, _boxes, _ratios)
	if _turns != null:
		_send_turns()


## The bodies `GSSimBodyTurns` reads, in the rigs' order. A guest's own transform goes over whole, so it is never turned.
func _send_turns() -> void:
	_held = false
	var nodes: Array  # perf-lint: allow untyped_array only when a rig changed; the native side takes a plain array
	var upright := PackedByteArray()
	for id in _order:
		var s: Seat = _seats[id]
		nodes.append(s.set_node if s.health != null else null)
		upright.append(int(s.upright))
	for id in _guest_order:
		nodes.append(_guests[id].set_node)
		upright.append(1)
	if not _turns.set_bodies(nodes, upright):
		_turns = null


func _add_rig(s: Seat, ratio: float) -> void:
	if s.rig_owed:
		s.set_row.clear()
		s.box_rows.clear()
		_rig_rows(s, s.set_row, s.box_rows, ratio)
		s.rig_owed = false
	# The kept rows are unturned.
	s.turn = Basis.IDENTITY
	_sets.append_array(s.set_row)
	_boxes.append_array(s.box_rows)
	_ratios.append(ratio if is_finite(ratio) else 1.0)


## The rigs again when a body with boxes beside its axis faces elsewhere than it did when they were sent.
# native-twin: GSSimBodyTurns.turned
func _turn_rigs() -> bool:
	if _turns != null:
		var sets: PackedFloat64Array = _turns.turned(_sets)
		if sets.is_empty():
			return true
		_sets = sets
		return world.set_rigs(_sets, _boxes, _ratios)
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


func _rig_rows(s: Seat, sets: PackedFloat64Array, boxes: PackedFloat64Array, ratio: float) -> void:
	s.set_node = manager.hitboxes_of(s.id)
	s.boxes.clear()
	s.owner_id = 0
	s.misfit = false
	s.stock = false
	var at := sets.size()
	sets.resize(at + SET_ROW)
	sets[at] = float(s.id)
	_put_transform(sets, at + 7, Transform3D.IDENTITY)
	if s.set_node == null:
		return
	var owner := s.set_node.entity_owner()
	s.owner_id = owner.get_instance_id() if owner != null else 0
	s.boxes.assign(s.set_node.hitboxes())
	s.rig_seen = s.set_node.revision
	s.stock = s.set_node.get_script() == GSHitboxSet
	sets[at + 1] = float(s.boxes.size())
	sets[at + 2] = s.set_node.bounds_offset.x
	sets[at + 3] = s.set_node.bounds_offset.y
	sets[at + 4] = s.set_node.bounds_offset.z
	sets[at + 5] = s.set_node.bounds_radius
	_put_transform(sets, at + 7, s.set_node.transform)
	s.upright = _on_axis(s.set_node.transform) and is_zero_approx(Vector2(s.set_node.bounds_offset.x, s.set_node.bounds_offset.z).length())
	for box in s.boxes:
		s.upright = s.upright and box.shape != GSHitbox.Shape.BOX and _on_axis(box.transform)
		s.misfit = s.misfit or not box.enabled or box.get_parent() != s.set_node
		_box_row(box, boxes, ratio)


static func _on_axis(t: Transform3D) -> bool:
	return is_zero_approx(t.origin.x) and is_zero_approx(t.origin.z) and t.basis.y.is_equal_approx(Vector3.UP)


func _box_row(box: GSHitbox, boxes: PackedFloat64Array, ratio: float) -> void:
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
	if is_finite(ratio):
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


## Rigs as they stand now, and every target's vitals and standing.
func _send_bodies() -> String:
	_follow_guests()
	_ask_stale()
	if _turns != null and _turns.check() >= 0:
		return "a target's body is missing, leans or is scaled"
	var quiet := _quiet()
	if quiet and _tells_stale and _none_asked() and _hold() and _turns.still(true):
		_ask_moved()
		return _send_turned(_held_targets)
	var targets := 0
	for id in _order:
		var s: Seat = _seats[id]
		if s.set_node == null or s.health == null:
			continue
		var why := _send_body(s, quiet)
		if not why.is_empty():
			return why
		targets += 1
	for id in _guest_order:
		var s := _guests[id]
		if s.set_node == null or s.health == null:
			return "a hit box set without health"
		var why := _send_body(s, quiet)
		if not why.is_empty():
			return why
		targets += 1
	_ask_all = false
	return _send_turned(targets)


## The rest of [method _send_bodies], the same however the [param targets] were looked at.
func _send_turned(targets: int) -> String:
	if not _turn_rigs():
		return "the turned rigs were refused"
	if targets != manager._set_list.size():
		return "a hit box set that is not a player's"
	if not _pose_guests():
		return "a target that is no player was refused"
	world.set_calm(calm, world_passes_guard)
	return ""


## Whether [method _ask_moved] can stand for asking every target.
func _none_asked() -> bool:
	return not standing.is_valid() or (standing_moved.is_valid() and not _ask_all)


func _ask_moved() -> void:
	if not standing.is_valid():
		return
	var moved: PackedInt64Array = standing_moved.call()  # perf-lint: allow dynamic_call the game's hook, once on a tick with a shot
	for id in moved:
		var s := _seat_of(id)
		if s != null and s.set_node != null and s.health != null:
			_stand(s)


func _send_body(s: Seat, quiet: bool) -> String:
	if s.owed or not (_rig_unmoved(s) if quiet else _rig_stands(s)):
		return "a target changed within the tick"
	var why := _posed(s)
	if why.is_empty() and not _tell(s):
		return "a target was refused"
	return why


## Whose vitals the world lost or never had: a target made again there, whoever did it.
func _ask_stale() -> void:
	if not _tells_stale:
		return
	for id: int in world.stale_targets():
		var s := _seat_of(id)
		if s != null:
			s.told = false
			_held = false


func _seat_of(id: int) -> Seat:
	var s: Seat = _seats.get(id)
	return s if s != null else _guests.get(id)


## [param s]'s vitals and standing, when they are not what the world has. What the table or [method _pose_guests] carries
## (alive, health, armour, the last hurt) is not looked at.
func _tell(s: Seat) -> bool:
	if not _tells_stale or not s.told or s.guard_seen != s.health.guard_revision:
		_held = false
		if not _send_vitals_of(s):
			# The target is gone there: made again next tick.
			s.owed = true
			return false
		if not s.told:
			s.stood.clear()
		s.told = true
		s.guard_seen = s.health.guard_revision
	if standing.is_valid():
		_stand(s)
	return true


func _stand(s: Seat) -> void:
	var row: PackedFloat64Array = standing.call(s.id)  # perf-lint: allow dynamic_call the game's hook, only on a tick with a shot
	if not _tells_stale or row != s.stood:
		world.set_standing(s.id, row[0], row[1], row[2] != 0.0, int(row[3]))
		s.stood = row


## Where the guests stand and how they are.
func _pose_guests() -> bool:
	if _guest_order.is_empty():
		return true
	var rows := PackedFloat64Array()
	rows.resize(_guest_order.size() * GUEST_ROW)
	var at := 0
	for id in _guest_order:
		var s := _guests[id]
		rows[at] = float(id)
		if is_instance_valid(s.set_node) and is_instance_valid(s.health) and s.set_node.is_inside_tree():
			rows[at + 1] = float(_team_of(id))
			rows[at + 2] = float(s.set_node.enabled)
			rows[at + 3] = float(s.health.alive)
			rows[at + 4] = s.health.health
			rows[at + 5] = s.health.armour
			rows[at + 6] = float(s.health.last_damage_tick)
			_put_transform(rows, at + 7, s.set_node.global_transform)
		at += GUEST_ROW
	return world.pose_guests(rows) == _guest_order.size()


func _posed(s: Seat) -> String:
	# A guest may be alive and out of reach (burrowed, seated in a hull); a player may not.
	if s.set_node.enabled != s.health.alive and (s.set_node.enabled or not _guests.has(s.id)):
		return "a living target's zones are off, or a dead one's on"
	if s.misfit:
		return "a hit box is off or hangs elsewhere"
	return "" if _turns != null else _leaning(s)


# native-twin: GSSimBodyTurns.check
func _leaning(s: Seat) -> String:
	var root := s.set_node.get_parent() as Node3D
	if root == null:
		return "a hit box set without a body"
	var turn := root.global_basis
	if not (turn.y.is_equal_approx(Vector3.UP) and turn.is_conformal()):
		return "a target's body leans or is scaled"
	return ""


## [param id]'s health as the script has it, sent again after the script resolved a shot in between.
func send_vitals(id: int) -> bool:
	return _send_vitals_of(_seat_of(id))


func _send_vitals_of(s: Seat) -> bool:
	var h := s.health
	return world.set_vitals(s.id, PackedFloat64Array([h.health, h.max_health, h.overheal_cap, h.armour, h.max_armour,  # perf-lint: allow alloc only for a target whose rules changed
		float(h.alive), float(h.invulnerable), float(h.invulnerable_until_tick), float(h.cannot_die), h.last_stand_health,
		float(h.spawn_protection_ticks), float(h.regen_delay_ticks()), float(h.last_damage_tick), h.damage_taken]))


## Every target as the script has it, before the world goes on behind a shot the script resolved.
func resend_vitals() -> void:
	_follow_guests()
	_ask_stale()
	for id in _order:
		var s: Seat = _seats[id]
		if s.health != null and s.set_node != null:
			_tell(s)
	for id in _guest_order:
		var s := _guests[id]
		if s.health != null and s.set_node != null:
			_tell(s)
	_turn_rigs()
	_pose_guests()
