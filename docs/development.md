# Developing Quest Log Router

Quest Log Router is plain Lua 5.1. Almost all of it runs outside the game against stubbed WoW and Questie
APIs, so most changes can be checked in a second before you log in.

## Setup

On macOS:

```sh
brew install luajit luarocks
luarocks --lua-version=5.1 install luacheck
```

On Linux: `apt install luajit luarocks`, then the same `luarocks` line.

Keep the clone in the game's `Interface/AddOns/QuestLogRouter` folder, or symlink it there, so `/reload` in
game picks up your edits.

The debug log (`/qlr log`) lives in its own small load-on-demand addon, `QuestLogRouter_Log/`, so its
saved file stays apart from your settings. The release ZIP puts it beside `QuestLogRouter` in AddOns; with a
symlinked clone, link it too:

```sh
ln -s "$PWD/QuestLogRouter_Log" "/Applications/World of Warcraft/_forever_/Interface/AddOns/QuestLogRouter_Log"
```

Then install the git hooks once:

```sh
make hooks
```

They keep `Core/DevBuild.lua` on the commit you're at, so `/qlr debug`, `/qlr errors` and bug reports
from a development copy say which commit they came from. Releases don't use that file: the packager
stamps the version into `Core/Version.lua` and the TOC instead.

For editor support, open the folder in VS Code and install the recommended extensions (Lua language
server, WoW API annotations, EditorConfig). `.vscode/tasks.json` has Test, Lint and Check tasks.

## Everyday commands

| Command | What it does |
| --- | --- |
| `make check` | Lint, then every test. Run it before you push. |
| `make lint` | `luacheck .` with the settings in `.luacheckrc` |
| `make test` | `./tests/run.sh`: every `tests/*_test.lua`, then the load test again with only Questie |
| `make package` | Builds the release ZIP into `.release/` with the BigWigs packager, without uploading |
| `LUA=lua5.1 make test` | The tests with PUC Lua 5.1 instead of LuaJIT |

## Tests

Each file in `tests/` is a standalone script run from the addon folder (`luajit tests/planner_test.lua`).
It prints `ok`/`FAIL` per check, ends with `ALL PASSED` or `N FAILED`, and exits non-zero on failure.

- `planner_test.lua`: route ordering scenarios for `Core/Planner.lua`.
- `recommender_test.lua`: what gets planned, suggested or held back, including routes replayed from
  real play.
- `load_test.lua`: loads every file in TOC order against stubbed WoW, Questie and optional addon
  APIs, and drives slash commands and UI. Run a second time with `QUESTLOGROUTER_MINIMAL=1` (only Questie).
- `perf_test.lua`: time budgets for planning large logs.

A new file in `Core/`, `Data/` or `UI/` must also be added to `QuestLogRouter.toc`; `load_test.lua` loads in
TOC order, so a missing entry shows up there. Add a scenario to the matching test when you fix a bug.

## Lint

`.luacheckrc` lists every WoW API global and other addon Quest Log Router reads. When luacheck reports
`(W113) accessing undefined variable`, add the name to `read_globals` (or to `globals` if Quest Log Router
writes it). The `files[...]` entries at the bottom are warnings that were already in the code; fix
them and remove the entry rather than adding new ones.

## Continuous integration

`.github/workflows/ci.yml` runs on every push and pull request:

1. **luacheck** over the addon.
2. **tests** with LuaJIT.
3. **package**: the BigWigs packager builds the ZIP without uploading. Download it from the run's
   *Artifacts* to try a build in game.

Dependabot keeps the pinned action versions current.

## Errors and bug reports

- Lua errors inside Quest Log Router are caught and kept in the error log (`UI/ErrorLog.lua`, `/qlr errors`)
  with the version they came from, instead of interrupting play.
- `/qlr debug` copies everything behind the current plan.
- Players report bugs through the issue forms in `.github/ISSUE_TEMPLATE/`.

## Commits and changelog

`CHANGELOG.md` is written by hand and becomes the release notes. Add a line under the next version
for anything players will notice, in plain words.

## Pull requests

See [CONTRIBUTING.md](../CONTRIBUTING.md). Contributions are GPL-3.0, like the rest of Quest Log Router. The
pull request template asks for the issue, the change, `make check`, and what you tried in game.
