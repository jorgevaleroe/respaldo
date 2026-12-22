<p align="center"><img src="docs/img/icono.png" alt="Respaldo icon" width="128"></p>

<h1 align="center">Respaldo</h1>
<p align="center"><b>English</b> · <a href="README.es.md">Español</a></p>

<p align="center"><b>Backups for your Mac, verified and encrypted, on your own iCloud or disk.</b></p>

<p align="center"><a href="https://github.com/jorgevaleroe/respaldo/actions/workflows/ci.yml"><img src="https://github.com/jorgevaleroe/respaldo/actions/workflows/ci.yml/badge.svg" alt="Tests"></a> <a href="https://github.com/jorgevaleroe/respaldo/releases/latest"><img src="https://img.shields.io/github/v/release/jorgevaleroe/respaldo" alt="Release"></a> <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0-blue" alt="GPL-3.0"></a></p>

<p align="center"><a href="https://github.com/jorgevaleroe/respaldo/releases/latest/download/Respaldo.zip"><b>⬇ Download for macOS 15+</b></a></p>

<p align="center"><img src="docs/img/panel-menu.png" alt="Main panel with three protected folders" width="440"></p>

*“Respaldo” is Spanish for “backup”. The app's interface is currently **in Spanish only**.*

> **Work in progress.** The engine has automated tests, but not every screen has been thoroughly tried. Don't make it
> your only copy of your data, and check now and then that you can restore.

## Why Respaldo

- **Backup, not sync.** Dated snapshots: deleting a file today doesn't delete it from yesterday's backup.
- **Verified.** Every backup is read back and checked file by file (SHA-256) before it counts.
- **Yours.** No account and no server of ours. It writes to your iCloud Drive, disk or NAS.
- **Careful.** Your folders are only read. Backups are never overwritten.

## See it

*Screens captured from the app with sample data.*

| 1. Choose what to protect | 2. Watch it work | 3. Get files back |
|:---:|:---:|:---:|
| <img src="docs/img/asistente.png" alt="Setup assistant" width="260"> | <img src="docs/img/progreso.png" alt="Backup in progress" width="260"> | <img src="docs/img/restaurar.png" alt="Restore window" width="260"> |

## Features

- One full backup, then incrementals (only what changed).
- AES-256-GCM encryption with a password and a recovery key.
- Restore any point in time, or just the files you search for, always into a new folder.
- Optional replica to a second destination.
- Scheduling, pause on battery or limited network, weekly restore test.
- At the destination it only removes its own old `.partial` leftovers and, in iCloud Drive, frees local space for
  backups already uploaded (they stay in iCloud).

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

## Feedback and contributing

- **Something broke?** [Report a bug](../../issues/new?template=bug.yml).
- **Missing something?** [Suggest an idea](../../issues/new?template=idea.yml).
- **A question?** Ask in [Discussions](../../discussions).
- **Want to send code?** Read [CONTRIBUTING](CONTRIBUTING.md). English or Spanish, both are welcome.

## License

[GPL-3.0](LICENSE) © 2026 jorgevaleroe. No warranty of any kind.

Includes [zstd](https://github.com/facebook/zstd) 1.5.7 by Meta Platforms, under the [BSD license](Sources/CZstd/LICENSE).

[CHANGELOG](CHANGELOG.md)
