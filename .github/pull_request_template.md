<!--
Title: a Conventional Commit, e.g. "fix(app): keep the popover open after Install…".
It becomes the commit on dev and decides the next version (feat → minor, fix/perf → patch,
docs/ci/chore → none). See CONTRIBUTING.md.
-->

## What and why

<!-- What changes for the user (or the code), and why. Link the issue: "Fixes #12". -->

## Verified

<!--
Every claim this description and the docs you changed make, with how you checked it:
the command and what it printed, the file and line in the code, the Mac model and macOS version.
A sentence copied from another pull request, an issue or a tool's output is a claim to check, not a source.
-->

- [ ] `make test` passes (both packages)
- [ ] Tested on real hardware: <!-- e.g. MacBook Pro M1 Pro, macOS 27.2 — or "not needed" -->
- [ ] Screenshots of visible changes, light and dark (`PulseSnapshots`; `make readme-images` if the README shows it)
- [ ] Idle CPU unchanged for app changes (`PulseBench`, every closed phase under 1 %)

## Not verified

<!-- What you could not check, and why. "Nothing" is a valid answer; an empty section is not. -->

## Checklist

- [ ] One change per pull request, into `dev`
- [ ] Docs updated if needed (README, `docs/HELP.md`, `docs/ARCHITECTURE.md`, `docs/ROADMAP.md`); `make check-docs` passes
- [ ] Breaking change (config, command or script that stops working)? Then `!` in the title, e.g. `feat(cli)!: …`
