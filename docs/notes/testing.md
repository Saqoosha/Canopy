# Testing and CI

Condensed from CLAUDE.md. Full original text: `git show 3b6a198:CLAUDE.md`.

- **The probe writes real UserDefaults, `settings.json`, `no-folder/CLAUDE.md` and `~/.claude` fixtures; a trap mid-run can leave them dirty.** It runs fine from a Bash tool; silence means the env var did not reach the process.
- **`scripts/ci_mac.sh` must build Debug** (the probe is `#if DEBUG`; Release launches the app), signed with the development certificate on a dev Mac: an ad-hoc build raises a Keychain dialog on every run, and the probe waits on it.
- **`connectIfConfigured()` returns silently when `rosterEnabled` is off**, a shared `settings.json` flag read once at launch; no `Roster` log lines means disabled or never fired.
- **Extract CI counts with `awk`, last match.** `sed -n p` multi-line output makes `[ "$n" -lt … ]` exit 2, which `if` reads as false (floor silently passes); first match is forgeable because node's TAP reporter prefixes captured test output with `# `.
- **Node facts:** zero-test file exits 0 as `# pass 1`; `it.skip()` leaves `# pass`; GitHub `run:` is `bash -e` without `pipefail`.
- **Floors equal the current count on purpose.** Raise a floor only after rebasing onto `main`. If a merge conflicts on a floor, build the merged tree and write the measured count (neither side's number is right).
- **Local count below CI means a stale base** (a PR is checked merged with main); diff probe `PASS` names after fetching main.
- **The `test/` file-list check follows node's directory rule (`**/test/**/*.?(c|m)js`)**, only under `test/`, and cannot verify the two non-running lists.
- **Revert one fix at a time when mutation-testing; never use `git checkout -- <path>`** (detached HEAD writes main's copy over the branch; `cp` the file aside). A mutation proves nothing if it does not change behaviour for the fixture. Removing a size cap can hang instead of failing (an unbounded regex over 3 MB): `spawnSync`'s `timeout` sends SIGTERM, which a shim stuck in synchronous code never handles, so bound the run and be ready to `kill -9` the child.
- **Assertions against a live setting pass vacuously on the dev machine** (bypass-permissions opt-in is ON here). Force the state and restore it in `defer`, or, for a `CanopySettings` value, pick the fixture to differ from the live one instead: assigning a setting rewrites the `settings.json` the installed app shares.
- **"Set before the pane mounts" is testable without a window**: `withObservationTracking({ _ = store.panes }, onChange:)` fires inside `openInNewPane`, before the real mount; read the new session there (see the `tabs:` store case).
- **The Debug build did not reach a paired Mac** (its remote session never appeared, though the relay roster was watched). Cause unconfirmed (推測: the pairing password is the Release app's Keychain item). Mirror-pane behaviour has only been tested on a released build.
- **Fixtures derive constants (`SessionStore.paneAbsoluteCap`); grep the whole fixture for an old value.** Two retyped values stay: `0xFF8000` (`SessionActivity.asking.ledColor`) and `8765` (`MacroPadRemoteEndpoint.defaultPort`).
- **The canopy-bridge mod has its own tests**: `scripts/test_canopy_bridge.sh` runs `Resources/canopy-bridge/hooks/*.test.ts` with `claude plugin test` on a temp copy. Never point `claude plugin test` at `Resources/` itself: the CLI writes `tsconfig.json` and `.claude-plugin/types/` into the folder, which then ship in the bundle. CI has no `claude`, so these run locally only.
