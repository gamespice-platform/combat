class_name GSSpread
extends RefCounted

## Deterministic shot scatter.
##
## [b]Spread cannot come from [RandomNumberGenerator].[/b] A predicted shot is
## simulated twice — once on the firing client, once on the server — and once more
## for every reconciliation replay. Anything drawing from a stream produces a
## different pattern each time, so the client sees pellets go one way and the server
## resolves them going another, and the mismatch is a shotgun that visibly hits and
## does nothing.
##
## So the pattern is a pure function of the shot: entity, tick, shot index and pellet
## index in, two angles out. Same inputs, same pattern, on every machine and on every
## replay — and a game that wants a fixed pattern rather than a random one overrides
## it wholesale with [method fixed_cone].
##
## The hash is integer arithmetic throughout. Floating-point hashing would be
## reproducible in practice and unprovable in principle, which is not a trade worth
## making for the one place in a shooter where a mismatch is invisible until someone
## complains that a weapon "feels off".
##
## [b]The arithmetic is GameSpice Sim's[/b] (`gs-sim-weapon`, `shot.rs`), the same function the weapons call.
## Without the library both patterns are the aim direction.

static var _native: RefCounted = GSNativeHooks.make(&"GSSimCombatTrace", "shots do not scatter")


## Rotates [param direction] by a scatter of at most [param angle_degrees].
##
## The offset is uniform over the cone's solid angle, not over its radius — sampling
## the radius uniformly clusters pellets in the middle, which reads as a weapon that
## is more accurate than its stated spread and then abruptly is not.
# hot-script: hook the native shot path does this itself; the script is for an overridden trace or a direct call on an event. Per-tick work here: WRITE IT IN RUST.
static func cone(
	direction: Vector3,
	angle_degrees: float,
	entity: int,
	tick: int,
	shot: int,
	pellet: int
) -> Vector3:
	if _native == null:
		return direction
	return _native.call(&"cone", direction, angle_degrees, entity, tick, shot, pellet)  # perf-lint: allow dynamic_call one pellet for a script; a shot goes through GSShot.scatter


## A fixed pattern: [param pellet] of [param count] placed on a ring.
##
## For weapons whose spread should be learnable rather than random — which is most
## competitive shotguns. Still deterministic, and cheaper than the hash.
# hot-script: hook the native shot path does this itself; the script is for an overridden trace or a direct call on an event. Per-tick work here: WRITE IT IN RUST.
static func fixed_cone(
	direction: Vector3,
	angle_degrees: float,
	pellet: int,
	count: int
) -> Vector3:
	if _native == null:
		return direction
	# Pellet 0 is dead centre: a ring alone cannot hit a distant target.
	return _native.call(&"fixed_cone", direction, angle_degrees, pellet, count)  # perf-lint: allow dynamic_call one pellet for a script; a shot goes through GSShot.scatter
