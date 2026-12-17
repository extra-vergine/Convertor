# How we work on Convertor

These rules are the same in every Capricorn Labs app repo (Drippy, Roomy, Vector, Inspector, Convertor,
Verbatim, Saltglass, FOREX hub). Only the app name and paths differ.

## Where things live

- The repo is checked out in René's iCloud project folder:
  `~/Library/Mobile Documents/com~apple~CloudDocs/Projects/Project 024 Convertor/Convertor/`.
  Never clone or build copies in `~/`, `~/Developer` or `Downloads`.
- Git's database is **outside iCloud** in `~/.convertor.git`. The repo's `.git` is a one-line file pointing there
  (`gitdir: /Users/rnessler/.convertor.git`). Don't replace it with a `.git` folder. A new clone is moved out with
  `git init --separate-git-dir ~/.<app>.git` run in the repo folder.
- Next to the repo, in the project folder: `Builds/` (release zips), `Branding/`, `Docs/` (material not in the repo)
  and `Inbox/` (screenshots and files for René). Build output never goes into iCloud.
- Convertor only: it is a Swift package, so never run a plain `swift build` in the repo (it would put `.build/` into
  iCloud); `scripts/mac.sh` builds into `~/Library/Developer/Xcode/DerivedData/Convertor-mac`. The bundled FFmpeg is
  built once into `~/Library/Developer/Convertor/ffmpeg` (`scripts/mac.sh ffmpeg`).

## Getting code to the Mac

- Work reaches the Mac only as GitHub branches and pull requests. No patch files, no zips.
- René uses GitHub Desktop (Fetch origin, Pull, switch branch).

## Building, testing, running (on the Mac, not on GitHub)

- `scripts/mac.sh build | test | run | install | release | ffmpeg | doctor` (see the top of the script).
- René builds in Xcode: open `Package.swift`, scheme **Convertor**, **My Mac**, ⌘R. For the finished app with its icon,
  resources and FFmpeg, use `scripts/mac.sh run`.
- A pull request is merged after `scripts/mac.sh build` and `scripts/mac.sh test` pass on the Mac with 0 warnings.
- No GitHub Actions for builds or releases. Releases are built, signed and zipped on the Mac
  (`scripts/mac.sh release`). Details: `docs/RELEASE.md`.
