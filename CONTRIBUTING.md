# Contributing

Patches, bug reports, game notes, and questions are all welcome. You don't need to ask before fixing a bug or cleaning something up, just open a pull request. If you're thinking about a big change or a new subsystem, open an issue first so we can talk through it before you spend a bunch of time on it.

## Getting around

- [docs/development.md](docs/development.md) has the build steps, test commands, and architecture notes.
- `dm/games/` holds per-game profiles (`game.tsv`, `patches.py`, notes). Keep game-specific workarounds there instead of hardcoding title IDs in the host or graphics code.
- [AGENTS.md](AGENTS.md) is a quick map of where the main pieces live.

## Pull requests

Keep PRs focused on one thing when you can. A short description of what broke (or what you're adding) and how you tested it is plenty.

Before opening a PR, run whatever tests make sense for what you touched:

- Host tests: `make -C dm/host/tests GAME=04009570209F8000 run`
- Graphics tests (Apple silicon): `make -C dm/gfx/tests GAME=04009570209F8000 run`
- Python tools: `python3 -m unittest discover -s dm/tools/tests` (use the project venv, not macOS's `/usr/bin/python3`)

If you don't have a specific device or couldn't run part of the suite, just mention that in the PR.

If your change touches the shader chain tools, run `python3 dm/gfx/tools/dmsh_chain.py --header` and include the updated `dm/gfx/nvn/dmsh_chain.h`.

## Bug reports

Good bug reports help a lot even if you don't have a fix. Include your Mac or iPhone model, OS version, the game title ID and version, and what happened. Running `scripts/bug_report.py` will bundle the relevant logs for you.

## Don't commit game data

Never include game files, keys, NSP/NUP dumps, RomFS assets, or extracted shaders in PRs or issue attachments.
