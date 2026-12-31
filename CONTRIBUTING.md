# Contributing to Pulse

Thanks for your interest in Pulse. This guide covers how changes flow from a branch to a release, what a pull request needs, and how to test a change that touches real hardware. [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) explains where the code of each part lives and why.

## In short

1. Branch from **`dev`**: `feat/…`, `fix/…`, `docs/…`, `ci/…`, `chore/…`.
2. Open a pull request **into `dev`**, titled like a commit: `fix(app): keep the popover open after Install…`.
3. CI must pass (the tests of both packages, skipped when only documentation changes, and the title check), and the maintainer reviews it. It is squash-merged: one commit on `dev`. These are the only tests the change gets: nothing runs them again after the merge.
4. When `dev` holds what the next version needs, the maintainer opens a pull request **from `dev` into `main`**. Merging it publishes the release.

Nobody pushes to `dev` or `main` directly.

## Branches

| Branch | Role | Receives | Merge method |
|---|---|---|---|
| `main` | Production: every commit is released or releasable | Pull requests from `dev` only | Merge commit |
| `dev` | Integration: the next release, tested together | Pull requests from feature branches | Squash |
| `feat/…`, `fix/…`, … | One change each, short-lived | Your commits | (deleted after the merge) |

Why these merge methods:

- **Squash into `dev`** turns each pull request into one commit whose message is the pull request's title. That commit is what the release reads to compute the version and write the notes (see [Versions](#versions)), so its title must follow the convention, and only the title matters.
- **Merge commit into `main`** keeps `main` on `dev`'s code. Each release adds one merge commit to `main`, and nothing else: its second parent is the head of `dev`, which the release uses to find the files the preview built. A rebase or squash would instead copy `dev`'s changes into new commits that `dev` never had, and every later release would merge the same changes twice, at the risk of conflicts.

After a release, `dev` already holds all of `main`'s code: there is nothing to sync back. GitHub still shows `dev` a few commits behind `main`: those are the release merge commits, which only `main` has, and they change no file. The release tags sit on those merge commits, so `git describe` on `dev` names an older tag. The release workflows read the tags from the merge with `main`, so the version they compute is right. Don't bring `main` back into `dev`: there is no code to bring, and a pull request into `dev` is squashed, so it would only add an empty commit.

A large change can be split into **stacked pull requests**: an integration branch (`feat/…`) with its own pull request into `dev`, and smaller pull requests into that branch. The tests and the title check run on those too, so each step is checked, but only `dev` requires them: a stacked pull request can be merged red, and the one into `dev` cannot.

## Pull request titles

The title of a pull request into `dev` becomes a commit on `dev`, so it follows [Conventional Commits](https://www.conventionalcommits.org/):

```
<type>(<optional scope>): <what changes, in the imperative, lower case>
```

| Type | Use it for | Effect on the next release |
|---|---|---|
| `feat` | Something new for the user | Minor version: 1.2.0 → 1.3.0 |
| `fix` | A bug fix the user can notice | Patch version: 1.2.0 → 1.2.1 |
| `perf` | Faster or lighter, same behaviour | Patch version |
| `docs` | Documentation only | None on its own |
| `ci`, `build` | Workflows, packaging, scripts | None on its own |
| `test`, `refactor`, `style`, `chore` | No user-visible change | None on its own |

- Add `!` after the type (`feat(cli)!: …`) for a change that breaks existing configs, commands or scripts. That makes the next version a major one. Only the title reaches the commit (the squash message is left empty), so say it in the title, not only in the description.
- Common scopes: `app`, `cli`, `daemon`, `engine`, `smc`, `readme`, `help`, `release`. Leave the scope out when nothing fits.
- A pull request that only touches docs or CI does not publish anything by itself. It ships with the next release that has a `feat`, `fix` or `perf`.

The **Pull request title** check fails until the title matches. Edit the title, and the check runs again.

## Versions

Pulse follows [semantic versioning](https://semver.org/). Nobody picks a version by hand: when `dev` is merged into `main`, `scripts/next-version.sh` reads the commits since the last `vX.Y.Z` tag and takes the biggest bump among them. Several `fix` pull requests merged into `dev` between two releases make a single patch release.

The version is never committed. `Sources/ProductIdentity/PulseVersion.swift` holds `0.0.0-dev`, and the release build writes the real number before compiling. A development build never offers an update and never replaces a released daemon.

## What a pull request needs

- **One change.** A fix and an unrelated refactor are two pull requests.
- **Tests** for any logic you add or change. Run both packages: `make test`.
- **Screenshots** for any visible change to the app, in light and dark mode. `swift run --package-path App PulseSnapshots <dir>` renders every screen with sample data; add a case there if your screen is new. If the change shows in the README, run `make readme-images`: it regenerates the README's screenshots in both appearances.
- **No regression in idle CPU.** For changes to the app's views or polling, run `swift run -c release --package-path App PulseBench 20`. Every "closed" phase must stay under 1 % CPU.
- **Docs** that follow the change: [README.md](README.md) for what users see first, [docs/HELP.md](docs/HELP.md) for what a setting does (its numbers are checked by `HelpDocumentTests`). The **Docs** check (`make check-docs`) runs every `pulse …` command the docs show against the CLI's own help, and follows every relative link and anchor. It cannot check what a sentence claims: say how you checked it in the pull request.
- **The hardware you tested on**, for anything that writes to the SMC (see below).
- **What you verified, and what you did not.** Each claim in the description and in the docs you changed comes with how it was checked: a command and its result, a file and line, a Mac. What could not be checked is listed as such. A sentence taken from another pull request or an issue is checked again, not copied.

The [pull request template](.github/pull_request_template.md) has a section for each.

## Testing on real hardware

Unit tests never touch the SMC: they run on fakes (`SampleService` in the app, a fake SMC backend in the daemon tests). CI machines have no fans to drive. A change to fan control therefore needs a run on a real Mac:

1. Build and install your version: `scripts/signing/make-identity.sh --dev` once (see [Signing](#signing)), then `make app`, open `dist/Pulse.app`, and **Install…** (or **Settings › Service › Restart** when its service already runs). For the CLI only: `swift build -c release && sudo .build/release/pulse service install`. Use that one too when Pulse is already installed in `/Applications`: macOS records one place for Pulse and refuses the service of a second copy ("Operation not permitted"). Uninstall the service in the installed Pulse first. If the refusal is already there, delete `dist/Pulse.app`, restart the Mac and wait a minute.
2. `pulse doctor --test-fans` checks that every fan obeys and hands them back.
3. `pulse stress <profile>` (or **Stress Test…** in the app) heats the Mac under a curve and shows how the fans respond.
4. `scripts/hardware-campaign.sh` runs the full campaign (install, profiles, sleep, `kill -9`, safety guard, reboot…) and writes a report in `docs/campaign/`.
5. `scripts/handback-check.sh` checks that the fans go back to macOS when the app quits or is killed, when the service is killed, and when it is uninstalled, and measures how long each takes.

Every fan write goes through the daemon's safety guard, stopping the daemon hands the fans back to macOS, and so does quitting the app (unless *Keep curves running when Pulse is closed* is on). Still, watch the temperatures while you test, and run `pulse fan auto` if anything looks wrong.

The daemon accepts writes from administrator accounts, whatever the build's signature. `scripts/install-check.sh` walks through the service's install, update and migration on a real Mac.

## Signing

Pulse has no Apple Developer ID. The app's service is installed with `SMAppService` and approved once by the user in **System Settings › Login Items**. macOS then pins the exact binary it approved, so that binary, `pulse-launcher`, never changes between releases: it copies the app's `pulsed` into a root-only directory, checks the copy's signature against one pinned certificate, and runs it. An updated `pulsed` runs without a new approval, and nothing else does.

| Build | Signed with | Launcher |
|---|---|---|
| Release (`make package`, the release preview) | **Pulse Code Signing**, the maintainer's self-signed certificate | `packaging/launcher/pulse-launcher`, committed, copied as is |
| Development, after `scripts/signing/make-identity.sh --dev` | **Pulse Development Signing**, made on your Mac (in `~/.config/pulse-signing/dev`) | built on your Mac for that certificate, never committed |
| Development, without it | ad hoc | none: the app can't install its service |

The scripts are in `scripts/signing/`: `make-identity.sh` creates an identity, `import-identity.sh` loads the release one into a temporary keychain, `build-launcher.sh` builds a launcher, `check-launcher.sh` checks the committed one (CI does on every pull request). Keys never enter the repository: `.gitignore` refuses `*.p12` and keychains.

Rebuilding the release launcher, or changing the certificate, makes every user approve the service again. Do it only on purpose. `build-launcher.sh --check` rebuilds the committed launcher and compares the bytes, with the toolchain and commit recorded in `packaging/launcher/BUILD-INFO`.

### One-time setup (maintainer)

Releases can't be built until this is done: the release preview fails with a message pointing here.

1. Create the release identity, once, on your Mac:

   ```console
   $ scripts/signing/make-identity.sh --release
   ```

   It writes `pulse-code-signing.p12`, its password and the public certificate to `~/.config/pulse-signing/release`, and prints the certificate's SHA-1. Back that folder up offline: losing the key means a new launcher, and one more approval for every user.
2. Add the repository secrets (**Settings › Secrets and variables › Actions**):

   ```console
   $ gh secret set SIGNING_P12 --repo fstormacq/pulse < <(base64 -i ~/.config/pulse-signing/release/pulse-code-signing.p12)
   $ gh secret set SIGNING_P12_PASSWORD --repo fstormacq/pulse < ~/.config/pulse-signing/release/pulse-code-signing.password
   ```

3. Build the release launcher, pinned to that certificate, and commit it in a pull request into `dev`:

   ```console
   $ scripts/signing/build-launcher.sh --release ~/.config/pulse-signing/release/pulse-code-signing.pem
   $ git add packaging/launcher && git commit -m "build(release): the stable service launcher"
   ```

4. Optionally, check a release build locally:

   ```console
   $ eval "$(SIGNING_P12_PASSWORD="$(cat ~/.config/pulse-signing/release/pulse-code-signing.password)" \
       scripts/signing/import-identity.sh ~/.config/pulse-signing/release/pulse-code-signing.p12 | sed 's/^/export /')"
   $ make package VERSION=9.9.9
   $ security delete-keychain "$PULSE_SIGNING_KEYCHAIN"
   ```

## Code style

- Swift 6 with strict concurrency, `swift-tools-version: 6.0`. Follow the style of the file you edit.
- Explain **why** in comments, not what. Keep comments up to date when you change the code next to them.
- Pulse started from [smctl](https://github.com/leaperone/smctl) but no longer merges it: change the inherited files when that gives the simplest code. [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md#relationship-with-smctl) explains how smctl changes are picked up.
- Product names and paths (CLI name, daemon label, config path, URLs) live only in `Sources/ProductIdentity/ProductIdentity.swift`.
- User-facing text is in English, short and concrete. The design notes in `docs/ROADMAP.md`, `docs/PLAN.md` and `docs/archive/` are in French; smctl's original notes in `docs/smctl/` are in Chinese.

## Reporting bugs

Open an [issue](https://github.com/fstormacq/pulse/issues/new/choose) with the output of `pulse doctor`. It lists the Mac, its fans and sensors, and the state of the service. For a fan that does not obey, add `pulse doctor --test-fans`.

## Releases (maintainer)

1. Make sure `dev` is green and holds what the release needs.
2. Open a pull request from `dev` into `main`. The **Release preview** check builds `Pulse-X.Y.Z.zip` and `pulse-cli-X.Y.Z-arm64.tar.gz` and prints the version and the checksums in the run's summary. It runs no tests: `dev` is already tested. When no release is due, it is skipped.
3. Merge it with **Create a merge commit**. The **Release** workflow then publishes those same files as the GitHub release, without rebuilding them, and updates the Homebrew tap [`fstormacq/homebrew-tap`](https://github.com/fstormacq/homebrew-tap). If it finds no preview (a merge forced past the checks), it fails, and `make release` is the way out.
4. For a first release, or to add an introduction to the notes, write `docs/release-notes/X.Y.Z.md` beforehand: the notes start with it.

`make release VERSION=X.Y.Z` does the same from a Mac, if the workflow is unavailable.

### Repository settings

These settings support the flow above; they are listed here so they can be checked or rebuilt.

- **General › Pull Requests**: allow merge commits and squash merging, not rebase merging; the commit title is the pull request's title and the message is left empty, for both. Automatically delete head branches (`dev` is protected from deletion by its ruleset, so merging `dev` into `main` keeps it).
- **Rules › Rulesets**:
  - `main`: require a pull request with 1 approval from a code owner, resolved conversations, the check *Release preview*, allowed merge method *Merge*; block force pushes and deletion.
  - `dev`: the same, with the checks *Test* and *Pull request title* instead, allowed merge method *Squash*, and branches required to be up to date before merging. The "up to date" rule is what lets nothing run after a merge: the tested code is exactly the code that lands.
  - Both: the maintainer may bypass, for pull requests only, to merge their own pull requests without a second reviewer.
- **Secrets › Actions**: `TAP_TOKEN`, a fine-grained token with *Contents: read and write* on `fstormacq/homebrew-tap` only, used by the release workflow to update the tap. `SIGNING_P12` (the release identity, base64) and `SIGNING_P12_PASSWORD`, used by the release preview to sign the build (see [Signing](#signing)).
- **CODEOWNERS** (`.github/CODEOWNERS`) requests the maintainer's review on every pull request.
