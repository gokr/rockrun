# Releasing Rockrun

Checklist for cutting a Rockrun release (GitHub release + itch.io).
Last executed for 1.4.0 (2027-01-01).

## What a release consists of

| Artifact | Producer | Notes |
|---|---|---|
| git tag `vX.Y.Z` | `git tag -a` | pushed to `origin` |
| GitHub release | `gh release create` | body = the CHANGELOG section, assets = the packages |
| `build/Rockrun-X.Y.Z-linux-x86_64.AppImage` | `./makelinux.sh` | needs `appimagetool` |
| `build/Rockrun-X.Y.Z-windows-x86_64.zip` | `./makewindows.sh` (or the VM by hand) | needs `build/orx/orx.dll` |
| `build/Rockrun-X.Y.Z-mac.dmg` | `./makemac.sh` | only on a Mac; skipped elsewhere |
| itch.io channels | `./publish.sh gokra/rockrun` | `butler`, target `gokra/rockrun:linux|windows|mac` |

The version lives in `rockrun.nimble`; every script (`makelinux.sh`,
`makewindows.sh`, `makemac.sh`, `publish.sh`) greps it to name its
output, and `publish.sh` also passes it to butler as `--userversion`.
`rockrun.nimble` must carry the NEW version *before* any of them run.

## 1. Pre-flight

```bash
cd ~/git/rockrun
git status                                    # clean tree, on main
git fetch origin && git log --oneline v<last>..HEAD   # what is going out
```

Run the test suites (all must pass; never omit `-c test.ini`):

```bash
nimble test        # scripted in-engine startup test
nimble test_mp     # multiplayer startup test
nimble test_net    # loopback host+client smoke test
```

`nimble test_server` needs `build/server` (built by `nimble build_server`)
and is only worth running when the dedicated server changed.

## 2. Version bump

- `rockrun.nimble`: `version = "X.Y.Z"`. The repo has no 0.x/1.x rule
  documented beyond SemVer - 1.3.0 -> 1.4.0 for features, patch for
  fixes only.
- `CHANGELOG.md`:
  - rename `## [Unreleased]` to `## [X.Y.Z] - <date>` *and keep an empty
    `## [Unreleased]` heading above it for the next cycle;
  - add a one-paragraph summary line under the new heading (the release
    commit for 1.3.0 did this);
  - keep the link references at the bottom in sync: add
    `[X.Y.Z]: https://github.com/gokr/rockrun/compare/v<prev>...HEAD`
    (the newest version's link points at `HEAD`, older ones at their tag).
- Docs that describe the shipped feature set: `AGENTS.md` (layout, build,
  conventions), `README.md` (controls, building, distribution),
  `docs/MULTIPLAYER.md` when netplay changed.
- Regenerate the website: `python3 tools/genwebsite.py` rewrites
  `website/releases.html` (the release notes page, mirroring the changelog)
  and stamps the new version into `website/index.html`. `--check` reports
  whether the committed HTML is current - commit the result with the
  release.

The changelog section is also the GitHub release body, so make it
self-contained.

## 3. Build the packages

```bash
./makelinux.sh        # build/Rockrun-X.Y.Z-linux-x86_64.AppImage
./makewindows.sh      # build/Rockrun-X.Y.Z-windows-x86_64.zip
```

- **Linux**: `makelinux.sh` wants `appimagetool` in `PATH` and the release
  ORX lib at `$NORX_DIR/orx/code/lib/dynamic/liborx.so`
  (`NORX_DIR` defaults to `~/tankfeud/norx`). It builds the binary itself
  with `nim c -d:release` against `liborx`.
- **Windows**: `makewindows.sh` expects `build/orx/orx.dll` to already
  exist, stages the `enetnim` bindings from `~/git/enetnim` into
  `build/winbuild/` and then runs the build in a provisioned Vagrant VM
  (`vagrant provision --provision-with build-rockrun`, which executes
  `scripts/build-rockrun.bat`). Since networked multiplayer is part of the
  game the exe links **ENet** too, so the bat file also builds
  `libenet.a` in `C:\Users\vagrant\enet` (once per VM, from the 1.3.18
  tarball) and passes `ws2_32`/`winmm`/`iphlpapi`. Gotchas:
  - a fresh clone/worktree creates a *new* VM that has no Nim, no Git and
    no `C:\Users\vagrant\norx`; build from the VM that was provisioned once
    (the `scripts/windows-setup.bat` run described in README.md), i.e. from
    the long-lived `~/git/rockrun` checkout;
  - WinRM sessions do not inherit the interactive PATH, so the bat file
    sets Nim/Git/MinGW explicitly;
  - `nimble install -d -y` inside the VM fails (`git ls-files` exit 128)
    on a tree exported without `.git`; the bat file calls `nim c`
    directly instead;
  - the VM has 4 GB RAM, so gcc runs out of memory (`cc1.exe: out of
    memory`); `--parallelBuild:1` in the bat file is what makes it fit;
  - the strip step (`strip build/rockrun.exe`) shrinks the 18 MB debug
    exe to ~1.2 MB - it is part of the same bat file.
- **ENet on Windows** needs two fixes in the `enetnim` checkout
  (already committed): the include path `C:/Program Files/enet/include`
  must be quoted for gcc, and a bare `enet.lib` is resolved against the
  current directory, so `ENET_LIBDIR` has to be passed and `-lenet` used
  (`enetwrapper.nim`).
- **macOS**: `makemac.sh` only runs on a Mac. When there is no DMG no mac
  artifact is published and `publish.sh` reports it as skipped.

## 4. Commit, tag, push

```bash
git add rockrun.nimble CHANGELOG.md ...       # plus doc updates
git commit -m "release: X.Y.Z (<one-line summary>)"
git tag -a vX.Y.Z -m "Rockrun X.Y.Z"
git push origin main && git push origin vX.Y.Z
```

The tag must point at the commit that carries the bumped `rockrun.nimble`
so anyone checking out the tag can rebuild the same artifacts.

## 5. GitHub release

```bash
# body = the CHANGELOG section for this version
awk '/^## \[X\.Y\.Z\]/,/^## \[[0-9]/' CHANGELOG.md | sed '$d' > /tmp/notes.md
gh release create vX.Y.Z --title "Rockrun X.Y.Z" --notes-file /tmp/notes.md \
  build/Rockrun-X.Y.Z-linux-x86_64.AppImage \
  build/Rockrun-X.Y.Z-windows-x86_64.zip
```

(`--notes-file` is needed: the body is long Markdown. Add the DMG to the
asset list when there is one.)

## 6. itch.io

```bash
butler status gokra/rockrun    # before: last published versions
./publish.sh gokra/rockrun     # pushes every build/*X.Y.Z* it finds
butler status gokra/rockrun    # after: both channels on X.Y.Z
```

`publish.sh` uploads `build/Rockrun-X.Y.Z-<platform>.*` to
`gokra/rockrun:linux|windows|mac` with `--userversion X.Y.Z`; a missing
file is skipped, a missing *version* means it would silently republish
whatever version `rockrun.nimble` says. Credentials live in
`~/.config/itch/butler_creds` and the game must already exist on itch.
`butler upgrade` when it reports a new version (it works fine either way).

After both the GitHub release and the itch push, verify:

```bash
gh release view vX.Y.Z --json name,assets
butler status gokra/rockrun
```

## 7. Verify and post-release

- The AppImage cannot run the scripted startup test (the ORX bootstrap
  tries to `createDir("screenshots")` inside the read-only AppImage; the
  1.3.0 build already behaved this way). Verify the AppImage with `--help`
  and a normal launch instead; run the test suites against the plain
  `./rockrun` binary. For the Windows zip, run `rockrun.exe --help` from
  the VM against the unpacked build.
- The website: `releases.html` and the front-page version come from
  `tools/genwebsite.py` and are committed, so a push to `main` carries
  them; the container only needs the usual Arcane sync + build + redeploy
  (AGENTS.md) because a sync never rebuilds the image. The Download button
  still points at the itch page; no per-release website edit is needed
  beyond regenerating the two pages.
- Leave `## [Unreleased]` empty at the top of `CHANGELOG.md` for the next
  release cycle.
