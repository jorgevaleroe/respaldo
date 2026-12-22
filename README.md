<p align="center"><img src="docs/img/icono.png" alt="Respaldo icon" width="128"></p>

<h1 align="center">Respaldo</h1>
<p align="center"><b>English</b> · <a href="README.es.md">Español</a></p>

Classic backups for macOS: dated snapshots (not sync) of the folders you choose, stored in iCloud Drive, on a disk
or on a NAS, with optional encryption. Native Swift app, nothing else to install.

*“Respaldo” is Spanish for “backup”. The app's interface is currently **in Spanish only**.*

<p align="center"><img src="docs/img/panel-menu.png" alt="Respaldo main panel (Spanish interface)" width="440"></p>

> **Version 0.2.2, work in progress.** The engine has automated tests, but not every screen has been thoroughly
> tried. Don't make it your only copy of your data, and check now and then that you can restore.

## Features

- One full backup, then incrementals (only what changed).
- Every backup is verified (SHA-256 per file) before it counts.
- AES-256-GCM encryption with a password and a recovery key.
- Restore any point in time, always into a new folder.
- Optional replica to a second destination.
- Scheduling, pause on battery or limited network, weekly restore test.
- Never modifies your source folders or overwrites backups. At the destination it only removes its own old
  `.partial` leftovers and, in iCloud Drive, frees local space for backups already uploaded (they stay in iCloud).

## What is not copied

- **Excluded by default:** any folder named `node_modules`, `.venv`, `venv`, `__pycache__`, `Pods`, `.next`, `dist`,
  `build`, `.build`, `target`, `DerivedData`, `.gradle`, `.cache`, `.parcel-cache`, `.turbo` or `.Trash`, at any depth,
  and `.DS_Store` files. **Check the exclusions of each folder** if you keep your own files under those names.
- Finder tags, extended attributes, resource forks, ACLs and empty folders are not saved.

## Download

Requires **macOS 15 (Sequoia) or later**, Apple Silicon or Intel.

1. Download `Respaldo.zip` from [Releases](../../releases/latest), unzip it and move `Respaldo.app` to Applications.
2. The app is **not notarized by Apple**, so macOS blocks it the first time. Try to open it, then go to
   **System Settings → Privacy & Security** and click **Open Anyway**.

If you would rather not trust a binary, build it yourself.

## Build

With Apple's developer tools installed:

```sh
./build.sh      # creates build/Respaldo.app
swift test      # tests (some mount temporary disk images)
```

## Important

If you lose both the password **and** the recovery key, encrypted backups cannot be recovered.

## License

[GPL-3.0](LICENSE) © 2026 jorgevaleroe. No warranty of any kind.

Includes [zstd](https://github.com/facebook/zstd) 1.5.7 by Meta Platforms, under the [BSD license](Sources/CZstd/LICENSE).
