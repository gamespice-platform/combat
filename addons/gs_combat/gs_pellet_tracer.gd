class_name GSPelletTracer
extends RefCounted
## The hook for a game's own pellet tracer: extend it, override what differs and hand it to [method GSCombatManager.set_tracer].
##
## Without one the manager's pellets never leave native code; this class only names the three calls and their defaults.

var m: GSCombatManager = null

var _native: Object = ClassDB.instantiate(&"GSSimCombatShots") if ClassDB.class_exists(&"GSSimCombatShots") else null


func _init(manager: GSCombatManager) -> void:
	m = manager


## Called once a shot, inside its rewind and before the first pellet, by a manager about to trace [param _shot]. True when this
## tracer has read every registered set's pose for the shot: the manager then asks [method sets_near] which bodies can hold the
## muzzle and holds no bounds of its own. The script tracer reads poses ray by ray and says false.
func begin_shot(_shot: GSShot) -> bool:
	return false


## After a [method begin_shot] that returned true: append to [param _out] every registered set whose bounds sphere holds
## [param _point], in registration order. More sets than that are allowed (each is asked the exact question), fewer are not.
func sets_near(_point: Vector3, _out: Array[GSHitboxSet]) -> void:
	pass


## One pellet, walked natively: walls and (under [member GSCombatManager.penetration_players]) bodies it passes spend [param pen]'s power, damage falls with what is left.
# native-twin: GSSimCombatShots.trace_pellet
func trace_pellet(shot: GSShot, pellet: int, type: GSDamageType, pen: GSPenetration, excluded: Array) -> void:
	if _native != null:
		_native.call(&"trace_pellet", m, shot, pellet, type, pen, excluded)  # perf-lint: allow dynamic_call a native class reached by name
