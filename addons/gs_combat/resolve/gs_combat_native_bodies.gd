extends RefCounted
## The bodies half of gs_combat_native_world.gd: who can be hit in gs-sim's `GSSimWorld`, with which boxes and vitals.
##
## All of it is gs-sim's `GSSimBodySeats`, which reads the manager, the hooks and the figures below from here. What the
## world holds stays there: a rig, vitals and standing go over again only when they changed or the world says its target
## was made anew. Sets that belong to no player of the table go over as guests, unrewound.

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

## gs-sim's `GSSimBodySeats`; null without the library, and [method open] then refuses.
var _bodies: Object = ClassDB.instantiate(&"GSSimBodySeats") if ClassDB.class_exists(&"GSSimBodySeats") else null


## [member standing_moved] lost track of who moved: every target is asked again.
# native-twin: GSSimBodySeats.ask_all
func ask_all() -> void:
	if _bodies != null:
		_bodies.ask_all()


## After the exporter's refresh and before the orders: every entity's rig and target.
# native-twin: GSSimBodySeats.seat
func seat(ids: PackedInt64Array) -> void:
	_bodies.seat(self, ids)


## Rigs as they stand now, and every target's vitals and standing. Why the tick stays in script, or "".
func _send_bodies() -> String:
	return _bodies.send_bodies(self)


## [param id]'s health as the script has it, sent again after the script resolved a shot in between.
func send_vitals(id: int) -> bool:
	return _bodies.send_vitals(self, id)


## Every target as the script has it, before the world goes on behind a shot the script resolved.
func resend_vitals() -> void:
	_bodies.resend_vitals(self)
