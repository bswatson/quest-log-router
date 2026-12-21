# Changelog

## Unreleased

- Fixed: an item that also drops from a world boss (Show Me the Money!, from Azuregos as well as dungeon
  bosses) sent you to the world boss. A level 63 elite is a raid's work, even with group quests
  allowed: the route only goes to the mobs you can take on.
- A quest whose work needs an item you've put in your bank (Seeping Corruption's vials) starts with a
  stop at a banker to take it out, before going out to do it.
- Fixed: the Ahn'Qiraj War Effort's quests (The Horde Needs Your Help!) were suggested, though they
  aren't given on WoW Forever.

- Fixed: a stop where a quest giver stands beside a flight path you don't have yet was shown as
  "Learn the flight path", as if the route sent you across the map for it. The quest now heads the
  stop, and learning the flight path is what you do while there.
- A flight path the route has you learn counts from then on: a later trip back to it flies there
  instead of walking from the last flight path you had (Thunder Bluff back to Valormok, in Azshara).
- Quests picked up for your dungeon run, and the ones that open its quests, say so ("for Blackmaw
  Hold") in the guide and the plan.
- Fixed: follow-up quests whose work is inside a dungeon (Egg Freezing, Bijou's Belongings, Disharmony
  of Fire) were routed to the dungeon entrance as if done outside. They're picked up and noted, like
  dungeon quests already in your log.
- Fixed: a dungeon boss that Questie places with real coordinates could send you to a meaningless
  spot outside (Show Me the Money! in Silithus). Every spawn in a dungeon now maps to its entrance.
- Fixed: hearthing home to another continent was timed and shown as a six-minute boat ride, and a
  hearthstone bound right after a loading screen could be filed under the zone you'd just left.
- The debug log (`/qlr log`) is kept in its own saved file by a small companion addon, Quest Log
  Router (debug log), loaded only while the log is on. Your settings file stays small, so login,
  /reload and logout don't slow down as the log grows. A log in your settings moves there on login.

- Fixed: with the Dungeon Journal, dungeons it names differently from Questie (Sunken Temple, Lower
  and Upper Blackrock Spire, Hall of Thanes) had no Plan run or Map button in Goals, so you couldn't
  plan a run there.
- "Where next" counts the quests already in your log: each in the zone where its work is left (or its
  dungeon), with no giver to walk to, and a complete one just for its hand-in. Each entry says how
  many are in your log.
- "Where next" is worked out at your level, from where you are now, instead of the level the route
  ends at. It's worked out again when your quest log changes or a quest in it is complete.
- `/qlr debug` shows how "Where next" adds up: what it was worked out from, and each zone's and
  dungeon's quests with their hand-in XP, kill XP and time, plus quests in your log it didn't count
  and why.
- "Where next" lists every zone with quests left for you, not just the top three, and can be sorted
  by XP an hour, total XP, level or number of quests. Each zone shows the XP it holds in all next to
  its XP an hour. The zone you're in is listed too, marked "you're here".
- Dungeons are listed in "Where next" as their own entries, with the dungeon quests you can pick up
  for them (wherever their givers are; a dungeon you skipped isn't listed). With the Dungeon Journal
  or Attune, dungeons are split the way they're run: Lower and Upper Blackrock Spire are separate. A
  dungeon counts 45 minutes for the run (three hours for Blackrock Depths, an hour and a half for
  Lower Blackrock Spire and Scholomance, 55 minutes for Upper Blackrock Spire, an hour for each Dire
  Maul wing and Stratholme's living side) plus the trips to its givers, and a group of five's share
  of the kill XP. A zone no longer counts dungeon quests picked up there.
- Shift-click a zone or dungeon in "Where next" to leave it off the list (say, a zone with one quest
  left). Left off ones are listed at the bottom with a Bring back button.
- It counts every quest from green up to orange. Red quests, ones you can't pick up yet, and ones
  that will be grey at the level it plans for (where your route ends) are left out.
- A zone's XP an hour now counts walking between its quest givers, objectives and hand-ins, trips
  out of the zone for work or a hand-in elsewhere, and getting there. Sorting by XP/h follows the
  number shown.
- Dungeons you've cleared are now recognised: Quest Log Router reads the final-boss kills the Dungeon
  Journal records for your character, so the Dungeons tab marks them "cleared" and the dungeon pick
  passes over a cleared dungeon with no quests left for you. Before, it asked the Dungeon Journal for a
  function it doesn't have, so nothing ever counted as cleared.
- Without TomTom installed, the "TomTom arrow" setting no longer cuts your Shortest Path Forever route
  down to one stop. Shortest Path Forever stands in for TomTom when it isn't installed, and the waypoint
  Quest Log Router set there replaced the whole route. Only the real TomTom gets a waypoint now.
- Complete quests whose hand-in is a short walk away (up to 400 yd) are now handed in before the route
  leaves, with any follow-up from the same NPC. Standing in Thunder Bluff with Un'Goro Soil done, the
  route flew to Feralas first and only came back for it 36 stops later, because the total distance came
  out about even either way.
- `/qlr debug` names the zone the plan starts from and how far that is from you.
- Reads Questie's quest database the new way QuestieDB 1.1.12 asks addons to (by name, instead of
  through a shared global that is going away), so a later QuestieDB won't tell you to update
  Quest Log Router. Older Questie versions keep working.

## 1.2.0

- Time estimates are closer to real play. Checked against a week of play, the plan's times ran about
  a third short, almost all of it in ground travel. Walking or riding between stops now counts at
  1.7 times a straight run, and Quest Log Router learns your own pace from the walks between quests
  you take and hand in (`/qlr pace` shows it, `/qlr pace reset` forgets it). Flights, boats and
  hearthstones are timed as before.
- "Next level in" blends your recent XP rate (now the last three hours of play, after 30 minutes)
  with the plan's, yours at most half, so a run of hand-ins no longer makes it jump. Standing in one
  spot for more than two minutes with nothing happening no longer counts as play.
- The plan's ground speed is the speed you move at most of the time, not the fastest seen, so a
  moment of a speed boost doesn't make every walk look shorter.
- Fixed an error when the game hides your AFK flag from addons.
- The AddOns list shows the Quest Log Router book icon instead of a question mark.
- A dungeon run you chose now starts with the quests that open its quests: hand-ins in your log and
  the follow-ups after them come before the entrance, so you go in with its quests in your log
  (Krol'dok Stronghold: Carving a Path and Break Their Chains, then Bring Me His Head, then A Token of
  Vengeance and It Is Time, Brother... for Eye of Mugg). For dungeons new in Forever, whose chains the
  Dungeon Journal doesn't list, the quest database's prerequisites are used, and the Dungeons tab shows
  the next step for them too.
- A follow-up that needs two of your quests handed in (Bring Me His Head) is planned after both.
- Dead, the route no longer sends you to hand in quests: its first stop is getting back to your body
  ("Run back to your corpse", or "Release your spirit, or wait for a resurrection" before you release),
  and as a ghost the rest of the route is planned from your corpse, not the graveyard. The guide,
  arrows and TomTom point at the corpse until you're alive again.
- /qlr debug shows a stop on another continent as "across the sea by boat or zeppelin" instead of
  "50000 yd from the last stop".
- Quests given out where you hand in a bounty are picked up before you go after it, when their work is
  in the same place. Taking WANTED: Andre Firebeard in Gadgetzan used to send you to the pirate cove for
  Andre, then to Steamwheedle Port to hand him in and pick up Southsea Shakedown, Stoley's Shipment and
  Pirate Hats Ahoy!, then back to the cove for those. Now Steamwheedle Port comes first and the cove is
  one trip.

## 1.1.0

- No more routes through zones far above your level: a walk that would cross one (Redridge to Badlands
  through Burning Steppes at level 40) flies around it on flight paths you know, or the stop warns you
  to go around. Flight paths in such zones are no longer added as stops to learn on the way.
- A stop right next to you is no longer put off because the last plan started somewhere else: on a
  long route, the planner kept its old first stop (Kargath) even when that meant crossing the zone and
  coming back for a hand-in 200 yd away (Martek the Exiled).
- Your Hearthstone is part of the route: when it's ready, the plan uses it if that saves real travel
  or lets you hand in a batch of finished quests sooner and free quest log room (a stop says "Hearth to
  Rog'mar"). It learns where your hearthstone goes when you bind at an innkeeper or land from a hearth,
  and until then uses a flight path of the same name. An option turns it off.
- A quest held back because the item it needs comes from a quest you hid now says so (Cyclonian:
  "Essence of the Exile comes from Essence of the Exile, which you hid"), instead of "no known way".
- A flight path you don't have is learned at the first chance that costs next to nothing: standing next
  to Gorrik at Kargath, it's the first stop, not saved for a later pass through Kargath.
- Escort quests are planned as one piece, pickup to hand-in, so the route weighs where they start and
  where they end together (Jom-jom's Escape: pick it up, walk Jom-jom to Bolder'ok, then hand in there
  along with Land of Giants). "Help ... reach" and "...'s Escape" objectives now count as escorts.
- A quest left out because its work is inside a dungeon now names the dungeon ("done in Scarlet
  Monastery: Beginnings of the Undead Threat"), not only the objective.

## 1.0.0

First public release.

- Plans the quests in your log that you can actually finish, in the order that saves the most travel
  (flight paths, boats and zeppelins included), and suggests quests worth picking up on the way.
- Judges every objective: mob level and elites, drop rates, gathering skills, vendors, crafting, the
  Auction House, and items in your bags, bank and mailbox.
- Plans quests that provide items for other quests (including turn-in-only repeatable quests) and
  counts what you already carry.
- Rare drops (like Infused Burning Gems) are farmed a share at a time at the stops near their mobs,
  finished at the last of them, instead of in one long grind.
- Shift-click a quest to skip it for 30 minutes (an escort whose NPC isn't there) or never see it
  again; bring it back from the Plan tab, `/qlr unskip`, or the settings.
- Debug snapshots, the debug log and the error log record the version (and commit) they came from.
- `/qlr bug` (or *Report a bug* in the window) builds a bug report to paste into the GitHub issue form.
  Only the version and what you wrote go in unless you tick diagnostics (game and addon details,
  recent errors, your route), and your character's name only if you tick that too.
- Escort quests are done straight after you pick them up, with nothing planned in between.
- Hand-ins and quest givers in zones whose mobs are 4+ levels above you wait under Not now (towns
  with a flight master are fine).
- Quests picked up or handed in, and quest items or other objectives, where you're standing come first.
- Kodo Roundup is planned as five round trips to Smeed, handed in straight after the last kodo.
- A target button (with a key binding) for your next stop's quest giver, hand-in NPC or mobs; right-click
  targeting in the window works with the game's cast-on-key-down setting.
- Going back into a camp of mobs counts extra, so the route does everything at a camp in one visit
  and finishes the camp you're standing in first.
- Item objectives say which mobs drop them.
- A stop at your class trainer when there are new abilities to learn.
- Plan a run of a dungeon (Dungeons tab, Plan run): its quests worth doing, the chains that open more,
  then its entrance. Quests too low to be worth it are left out.
- The top of the Plan tab lists the other dungeons at your level you haven't cleared (from the
  Dungeon Journal) instead of the next new dungeon.
- The route is shown whole across continents, with each sea crossing marked, and guided that way.
- A new look: the planner (Route, Goals, Quest log, Where next, Settings, with a detail pane) for
  deciding, and the guide (your next stop, its tasks and progress, the target button) for playing.
- Never run a dungeon: it's no longer suggested, and its quests and the chains leading to them are
  left out. Bring it back from Goals or the Quest log.
- An item is looked for where it really drops: the mob that drops just it (each Exile's charm) rather
  than mobs that drop many quest items rarely, or the best drop rate.
- Counts XP at the level you'll be for each hand-in and reorders around level-ups for more XP an hour.
- Quest log room tracked along the whole route; dungeon quests only use room once you get there.
- Dungeons tab (the dungeon to run now, everything near your level) and Attunements tab.
- Pick up for later, abandon advice, `/qlr why`, `/qlr debug`, and a settings panel.
- Only Questie is required; Shortest Path Forever, Forever Dungeon Journal, Attune, Auctionator,
  Syndicator, Pawn, GearQuest Forever and TomTom are optional enhancements.
