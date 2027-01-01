extends RefCounted
## The tick of every `GSHealth`, by gs-sim's GSSimHealths: one call for all of them. Load it by path.

# Names no class of this addon: GSHealth preloads this file, and a script loop is never freed.
static var _native: RefCounted = GSNativeHooks.make(&"GSSimHealths", "health does not regenerate")


## Regenerates every health in [param healths] (any key to `GSHealth`). One whose class overrides `tick` is ticked by it.
# native-twin: GSSimHealths.tick
static func tick(healths: Dictionary, current_tick: int, delta: float) -> void:  # perf-lint: allow untyped_array the owner's own table, one a tick
	if _native != null:
		_native.call(&"tick", healths, current_tick, delta)  # perf-lint: allow dynamic_call one a tick, for every health


## [method tick], and tells [param combat] where each player's movement state stands. [param players] is keyed as
## [param healths] is, and [param table] (GameSpice Entity's table) has the entity id of each key.
# native-twin: GSSimHealths.tick_players
static func tick_players(healths: Dictionary, players: Dictionary, combat: Node, table: Object, current_tick: int, delta: float) -> void:  # perf-lint: allow untyped_array the game's own tables, one a tick
	if _native != null:
		_native.call(&"tick_players", healths, players, combat, table, current_tick, delta)  # perf-lint: allow dynamic_call one a tick, for every player


## One health's stock tick, for a caller that has only the one.
# native-twin: GSSimHealths.tick_one
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func tick_one(health: Node, current_tick: int, delta: float) -> void:
	if _native != null:
		_native.call(&"tick_one", health, current_tick, delta)  # perf-lint: allow dynamic_call only for a health ticked by itself
