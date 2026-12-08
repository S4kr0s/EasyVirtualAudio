# EasyVirtualAudio

Menu-bar app (formerly DiscordAudioFix) (`App/`) plus a Core Audio driver (`Driver/`, libASPL in `Driver/vendor`) and a C engine (`Engine/`, `Shared/`). Apple Silicon, macOS 15+. GPL-3.0. Background: `README.md`; code rules: `CONTRIBUTING.md`.

- Build and test only through make: `make`, `make test` (47 tests; `FILTER=<suite>` for a subset), `make test-tsan`, `make driver-test`, `make swap-test`, `make release-test`, `make check-strings`. Output lives in `~/Library/Caches/EasyVirtualAudio/build`; never run plain `swift build` here (the make targets pass `--scratch-path`).
- Releases: `./build.sh --release` (Developer ID, .pkg, notarization, appcast); see `docs/RELEASING.md`. Rehearse with `--unsigned-pkg --skip-notarize` and throwaway Sparkle keys outside the repo. About, updates and diagnostics come from EasyKit 1.x (`App/UI/AppInfo.swift`); `make` embeds Sparkle.framework with EasyKit's `Scripts/embed-sparkle.sh`.
- `make install-driver`, `make install-app`, `make reset-tcc` change the system and ask for an admin password: run them only when Philipp asks.
- User-visible strings are localized (en, de); `make check-strings` and `LocalizationTests` check them. Rules: `CONTRIBUTING.md`.

## Tickets (tix)
Work is tracked in tix. Your ticket id is in your prompt.
- Start: `tix claim <id>`. Never work on a ticket you have not claimed.
- Plan gate: if `tix claim` says so, post your plan (Markdown checklist) with `tix plan <id> -f plan.md` before editing code and wait for approval (`tix plan <id> --wait` keeps waiting).
- Stuck on a question for Philipp: `tix status <id> "needs input" -m "<question>"`, then stop.
- Questions or information for Philipp go through `tix ask <id> "<question>"` (it waits for his answer; `--fyi` when none is needed), never only in the chat. For a decision between options add `--choice key:Label` per option and `--default key --timeout 3m`, so you never stall. When it says Philipp is in quiet hours, use a default or `--fyi` and keep going. Use "needs input" only when you cannot go on at all.
- Scope: finish the job properly. Fix the bugs and gaps you find in the code your ticket touches, and make nearby improvements that clearly help the product, as long as together they add less than about 30 minutes or 20% to the diff; list them in the PR under "Also fixed".
- Bug in another area, or bigger than that: `tix bug <id> "<short title>" -b "<what, where>"`.
- Idea you did not do: `tix suggest "<short title>" -b "<details>"`. Do not create tickets otherwise.
- Bugs and suggestions: keep the title short (one line, at most 80 characters) and put the details in the body (`-b`, or after a newline in the text).
- Acceptance criteria: before `tix done`, tick each one you met with `tix check <id> <n> -m "<evidence>"` (`tix check <id>` lists them).
- Finished: push, open a PR, `tix done <id> --pr <url>`. If it prints review findings, fix them, push, answer each blocking finding by its number (`tix respond <id> <n> fixed -m "<commit, evidence>"`, or `disputed -m "<reason, evidence>"`, or `asked <inbox-id>` after a `tix ask` about it), and run `tix done` again.
- Handoff: add `--handoff "## Done … ## Left … ## Gotchas … ## Commands that worked …"` to `tix done` or `tix release` (or run `tix handoff <id> -f <file>`), so the next run starts where you stopped.
- Philipp may message you from the dashboard: it arrives on your next `tix` call (on stderr, `Philipp (message): …`). Run `tix answers` at milestones (after planning, before a big refactor, before `tix done`) to pick up his answers and messages, and follow them.
- Other live runs in this project: `tix peers` (tickets, branches, areas they touch). Avoid duplicate work and edits to the same files.
- Durable project knowledge future agents need (general, not about this ticket): propose it with `tix note --project <K> "<note>"`.
- Cloud runs only: at each milestone `tix progress <id> "<one line, e.g. 3/5 tests pass>"`; before finishing, `tix usage <id> --in <n> --out <n>`.

<!-- etest:agents:begin -->
This repo's tests run on EasyTests, the home LAN's test runner (`etest`; `etest --help`). Suites (all Mac, no trigger yet):
  - `easyvirtualaudio.package`: `swift test` for the DAFTests package tests (Swift Testing)
  - `easyvirtualaudio.tsan`: the same tests under ThreadSanitizer
  - `easyvirtualaudio.driver`: `make driver-test`, the built HAL plug-in loaded in-process with a fake host
  - `easyvirtualaudio.swap`: `make swap-test`, driver replacement and rollback on a temporary HAL folder (no install, no coreaudiod restart)
  - `easyvirtualaudio.release`: `make release-test`, the release rehearsal (needs the Developer ID identity)
- `etest run <suite> --wait` from your checkout runs it on the right device against your working tree (uncommitted changes included) and prints the verdict. Prefer it to running the suite by hand.
- Exit codes: 0 pass · 1 test failure (yours to fix) · 2 infra (a device or tool problem, not your code: report it, don't change tests for it) · 3 still running after the wait (`etest wait <run>` picks it up again) · 4 over budget · 5 cancelled.
- After a failure: `etest log <run> [test]`, fix, then `etest rerun <run> --failed --wait`. `etest history <suite> [test]` shows whether a test is flaky or was already failing on main.
<!-- etest:agents:end -->
