extends RefCounted

## GameSpice Combat's API level. The rule for bumping it is on [GSAddonApi].
##
## LEVEL rises by one for anything a game could call that did not exist before. OLDEST is
## raised to LEVEL when something a game could have called is removed or changes meaning,
## because every pack built before that no longer compiles against this addon.

# 1: everything before this file existed.
# 2: GSDamageRules.pass_through_team_mate_at_muzzle, GSCombatManager.pass_through_fn and
#    pass_through_sets(), GSDamageResolver.are_team_mates(), GSHitboxSet.contains_point().
# 3: GSDamageRules.pass_through_team_mates, PASS_THROUGH_* and pass_through_level() /
#    set_pass_through_level(); GSCombatManager.CVAR_TEAMMATE_PASSTHROUGH, cvar_specs(),
#    bind_cvars() and set_cvar() (the mp_teammate_passthrough server cvar).
# 4: GSCombatManager.follow_cvars() (a client keeps the server's replicated cvars).
# 5: GSSentry (a deployable auto-turret: target choice, ammo, lifetime, placement check).
# 6: GSHitGroup.bind_cvars (the head, neck, stomach and leg multipliers as server cvars).
# 7: GSCombatManager.phase_timers, phase_us, PHASES and GSTrace.phase_timers, phase_us, PHASES: opt-in
#    sub-phase timings of resolve_shot and GSTrace.ray for a profiler.
#    GSTrace.hold_bounds/release_bounds, GSCombatManager.bounds_cache and its cvar sv_combat_bounds_cache.
# 8: GSCombatManager.set_tracer, GSPelletTracer.begin_shot and sets_near (a tracer that poses the whole shot at once).
# 9: GSHealth.regen_changed, regen_to() and regen_delay_ticks() (a native table owns and steps regeneration).
# 10: GSHealth.alive_changed (a native table holds who is alive and hears of every write).
# 11: GSHealth.protection_changed (a native table is told of protection instead of comparing it each tick).
# 12: resolve/gs_combat_native_world.gd (load by path): shots, damage and vitals in gs-sim GSSimWorld (API 9), raised here.
# 13: GSHealth.guard_revision, GSHitbox.altered, GSHitboxSet.revision and GSCombatManager.sets_revision (a native copy is
#     sent again only when one moved); the native world takes targets that are no players (gs-sim level 26).
# 14: GSCombatManager.healths_revision and GSDamageImmunity.revision (the native world looks a target up again only when one
#     moved); how the targets' bodies stand is read by gs-sim's GSSimBodyTurns (level 67).
# 15: gs_combat_native_world.gd `standing_moved` and `ask_all()`; a tick on which no target moved visits none (gs-sim
#     level 133, GSSimBodyTurns.hold and still).
# 16: a pane with shot(damage, point, direction, attacker) is given that by GSPelletTracer instead of hurt(damage, point,
#     &"bullet"): a loose prop needs the direction and the shooter. The native world's targets are gs-sim's GSSimBodySeats
#     (level 235).
# 17: GSTraceFlat.native is gone: its boxes are walked by gs-sim's GSSimFlatBvh only, and a direct edit of `boxes` that
#     changes their count is noticed by itself.
# 18: Gone with the move into GameSpice Sim (needs 1129): GSSpread.hash4 and unit, GSTrace.hold_bounds, release_bounds,
#     phase_us, phase_timers and PHASES, GSTraceFlat.world_rays.
const LEVEL := 18
const OLDEST := 18
