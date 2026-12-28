class_name GSDamageResolver
extends RefCounted

## Turns a raw hit into the number that will actually be applied.
##
## Everything that scales damage happens here, in one order, once — so that a
## surprising final number can be explained by reading
## [code]damage.describe()["scales"][/code] rather than by tracing four call sites.
##
## [b]The order is deliberate and is not commutative with clamping.[/b] Falloff and
## hit groups are properties of the shot; team and self scales are properties of the
## rules; the clamp is last so a game's stated maximum is a real maximum rather than
## a number three later multipliers can exceed.

# No log channel: a pure function per hit. Every scale it applies is recorded on the
# damage itself, and GSCombatManager logs that record -- which is how a surprising
# number is explained, as the class docs say, rather than by a line per step.

var rules: GSDamageRules = null

var hit_groups: GSHitGroup = null

## id -> team. Returns an int; anything falsy means "no team", and two entities with
## no team are never team-mates — a free-for-all must not accidentally become a truce.
##
## Left unset, nobody is on a team and friendly fire never applies.
var team_of: Callable = Callable()

## Called after the standard rules and before clamping, with the [GSDamage].
##
## The extension point for a game mode's own arithmetic: a damage boost pickup, a
## round-start immunity, a mode where the leader takes double. Mutating
## [member GSDamage.amount] or calling [method GSDamage.refuse] both work.
var adjust: Callable = Callable()

## Per-entity immunity to whole damage kinds (a class that ignores falls). Null means none.
var immunity: GSDamageImmunity = null


var _sim: Object = ClassDB.instantiate(&"GSSimCombatShots") if ClassDB.class_exists(&"GSSimCombatShots") else null


static func with_rules(p_rules: GSDamageRules) -> GSDamageResolver:
	var resolver := GSDamageResolver.new()
	resolver.rules = p_rules
	resolver.hit_groups = GSHitGroup.defaults()
	return resolver


## Applies every rule to [param damage] and returns it.
##
## The same object comes back, mutated. A refusal is an outcome, not a failure — see
## [member GSDamage.refused].
func resolve(damage: GSDamage) -> GSDamage:
	if damage == null:
		return null

	if rules == null:
		rules = GSDamageRules.new()

	if _sim != null:
		_sim.call(&"judge", self, damage)  # perf-lint: allow dynamic_call a native class reached by name

	return damage


## Whether [param damage] is a critical hit under these rules. Pure: the same hit gives
## the same answer on every machine and every replay. Self and world damage never are.
func is_critical(damage: GSDamage) -> bool:
	if rules == null or damage.is_self_damage() or damage.attacker == 0:
		return false

	if rules.critical_headshots and damage.is_headshot():
		return true

	if rules.critical_chance <= 0.0:
		return false

	return critical_roll(damage) < rules.critical_chance


## A number in [0, 1) that is a function of the hit and nothing else.
static func critical_roll(damage: GSDamage) -> float:
	var key := "%d|%d|%d|%s" % [damage.attacker, damage.victim, damage.tick, damage.weapon_id]  # perf-lint: allow string_build the roll is the hash of this exact text (same on every build); only when criticals are on
	# The text's own hash, not hash() of an Array: a String's hash is its characters, which
	# is the same on every build of the engine the family runs.
	return float(key.hash() & 0xFFFFFF) / float(0x1000000)


## The damage an attacker takes back for hitting a team-mate, or null.
##
## Built from the resolved event rather than from the original, so a reflected hit
## reflects what actually landed. Deliberately not resolved again: running it back
## through [method resolve] would apply the friendly scale a second time, and would
## then be refused as self damage in any mode with self damage off.
func reflection(damage: GSDamage) -> GSDamage:
	if rules == null or rules.friendly_reflect <= 0.0:
		return null

	if damage.refused or damage.health_lost <= 0.0:
		return null

	if not _same_team(damage.attacker, damage.victim):
		return null

	if damage.is_self_damage():
		return null

	# A reflected hit is not reflected again, or it bounces between team mates until it is 0 or
	# someone dies. gs-sim's resolver does the same.
	if damage.context.has("reflected_from"):
		return null

	var back := GSDamage.make(
		damage.victim,
		damage.attacker,
		damage.health_lost * rules.friendly_reflect,
		damage.type
	)
	back.tick = damage.tick
	back.weapon_id = damage.weapon_id
	back.hit_group = GSHitGroup.GENERIC
	back.context["reflected_from"] = damage.victim
	return back


## Whether two entities are team-mates under [member team_of]. Never true for an entity and
## itself, for entity 0 (the world), or for two players with no team (team 0).
##
## Public because the manager asks it before a shot is traced, not only after a hit: see
## [method GSCombatManager.pass_through_sets].
func are_team_mates(a: int, b: int) -> bool:
	return _same_team(a, b)


func _same_team(a: int, b: int) -> bool:
	if a == 0 or b == 0 or a == b:
		return false

	if not team_of.is_valid():
		return false

	var team_a: Variant = team_of.call(a)  # perf-lint: allow dynamic_call the game's injected team lookup
	var team_b: Variant = team_of.call(b)  # perf-lint: allow dynamic_call the game's injected team lookup

	if typeof(team_a) != TYPE_INT or typeof(team_b) != TYPE_INT:
		return false

	# Team 0 is "no team". Two unassigned players in a free-for-all must not be
	# treated as allies, which is exactly what comparing zeroes would do.
	if int(team_a) == 0 or int(team_b) == 0:
		return false

	return int(team_a) == int(team_b)


func describe() -> Dictionary:
	return {
		"rules": rules.describe() if rules != null else {},
		"groups": Array(hit_groups.names()) if hit_groups != null else [],
		"teams": team_of.is_valid(),
		"adjust": adjust.is_valid(),
	}
