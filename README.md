<div align="center">

  <img src="fastlane/metadata/android/en-US/images/featureGraphic.png" alt="Scripta — Your notes. Your device." width="100%" />

  <h1>Scripta</h1>

  <h3>A calmer place for your notes.</h3>

  <p>Local-first Markdown writing for Android, iOS, Linux, Windows and macOS.<br />
  <sub>No account · No telemetry · Works offline · Optional self-hosted sync</sub></p>

  <p>
    <a href="https://f-droid.org/packages/cc.poppi.scripta/"><img src="https://f-droid.org/badge/get-it-on.png" alt="Get it on F-Droid" height="64" /></a>
    <a href="https://github.com/rizzonicola/Scripta/releases/latest"><img src="https://img.shields.io/badge/Download-GitHub%20Releases-0B3B3F?style=for-the-badge&logo=github&logoColor=white" alt="Download from GitHub Releases" height="64" /></a>
  </p>

  <p>
    <a href="https://github.com/rizzonicola/Scripta/releases/latest"><img src="https://img.shields.io/github/v/release/rizzonicola/Scripta?style=flat-square&color=00806E" alt="Latest release" /></a>
    <a href="https://flutter.dev"><img src="https://img.shields.io/badge/Flutter-3.50.3-02569B?style=flat-square&logo=flutter&logoColor=white" alt="Flutter 3.50.3" /></a>
    <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPLv3-blue?style=flat-square" alt="GPLv3 license" /></a>
  </p>

  <p>
    <a href="#-screenshots">Screenshots</a> ·
    <a href="#-why-scripta">Why Scripta</a> ·
    <a href="#-download-and-install">Download</a> ·
    <a href="#-optional-self-hosted-sync">Sync</a> ·
    <a href="#-privacy-and-contact">Privacy</a>
  </p>

</div>

---

**Scripta** is an open-source Markdown notebook built for people who want their writing to feel immediate and stay theirs. Notes open instantly, save locally, and remain fully available offline. There is no account, no feed, no telemetry — and synchronization is optional, self-hosted, and entirely under your control.

Write in clean Markdown on any screen, then switch to a beautifully typeset reading view when it is time to review, study, or simply enjoy what you wrote.

| 🔒 **Local-first** | 🖋️ **Markdown** | 🎨 **8 themes** | 📱 **5 platforms** |
|:---:|:---:|:---:|:---:|
| SQLite on your device, fully offline | Editor + typeset reading view | Dark, light and Warm Paper | Android, iOS and desktop |

---

## 📸 Screenshots

<p align="center">
  <a href="assets/readme/desktop-reading.webp"><img src="assets/readme/desktop-reading.webp" width="49%" alt="Desktop reading view with folders, note list, formatted Markdown and outline" /></a>
  <a href="assets/readme/desktop-editor.webp"><img src="assets/readme/desktop-editor.webp" width="49%" alt="Desktop Markdown editor in the Warm Paper theme" /></a>
</p>

<p align="center"><sub>Desktop: the formatted reading view and the Markdown editor.</sub></p>

<p align="center">
  <a href="docs/screenshots/framed/1.png"><img src="docs/screenshots/framed/1.png" width="23%" alt="Your notes. Your device." /></a>
  <a href="docs/screenshots/framed/3.png"><img src="docs/screenshots/framed/3.png" width="23%" alt="A beautiful reading view" /></a>
  <a href="docs/screenshots/framed/6.png"><img src="docs/screenshots/framed/6.png" width="23%" alt="Eight color themes" /></a>
  <a href="docs/screenshots/framed/7.png"><img src="docs/screenshots/framed/7.png" width="23%" alt="Warm Paper, easy on the eyes" /></a>
</p>

<p align="center"><sub>Android: local-first notes, the reading view and eight color themes. <a href="docs/screenshots/framed">See all screenshots</a> · <a href="docs/screenshots/unframed">Unframed originals</a></sub></p>

---

## ✨ Why Scripta

| 🔒 Your words, your device | 🖋️ Markdown without the friction |
|:---|:---|
| Everything is stored locally in SQLite and works offline. No account is required, and there is no analytics, advertising or Google Play Services. | A focused editor with a smart toolbar, formatting shortcuts and a rendered reading view that makes long notes a pleasure to revisit. |
| **📱 One app, every screen** | **🔄 Sync only if you want it** |
| A three-pane desktop workspace, a comfortable tablet layout and a single-pane mobile experience — all from the same native Flutter codebase. | Connect Scripta to your own [self-hosted server](https://github.com/rizzonicola/Scripta-backend) for multi-device sync. No hosted service, no lock-in. |

---

## 🖋️ Writing and reading

- **Markdown-first editor** with a smart toolbar, undo history and `Ctrl`/`Cmd` formatting shortcuts.
- **Two modes, one note.** Edit the source or switch to **Read-only** and see headings, lists, tables, task lists, quotes, code and math rendered in place.
- **A reading view made for long notes.** Formatted search highlighting, a section outline when space allows, word count, reading time and keyboard paging (`PageUp`/`PageDown`, `Home`/`End`, `Space`).
- **Focus mode** strips away the interface for distraction-free writing or reading — including the floating outline button.
- **Typography that fits you.** Eight color themes, adjustable font family, size and line height, and a carefully tuned typeset reading column.
- **LaTeX support.** Inline and display math render natively, with a readable fallback if a formula cannot be parsed.

## 🗂️ Organizing and finding

- **Nested folders, favorites and pinned notes**, with drag-and-drop organization and per-view sorting.
- **Instant local search** across titles and content, with highlighted matches that stay formatted in the reading view.
- **Desktop-class workflow:** right-click menus for notes, folders, empty areas and *All notes*, plus a full keyboard shortcut set (`F1` shows the list).
- **Open files and folders natively** on Linux, Windows and macOS, or drag Markdown files and folders onto the window to import them.
- **Backups without lock-in.** Export a ZIP archive or plain Markdown files at any time. The ZIP contains your notes plus the attachments already downloaded on this device; attachments that were never downloaded travel as metadata only, so download them first if you need a fully self-contained archive.

## 🔄 Optional self-hosted sync

Synchronization is deliberately separate from the local experience: the app never waits for the network. When you connect it to the **notes-server** backend, changes are exchanged asynchronously and resolved with last-write-wins semantics per note.

- Backend source and Docker setup: [github.com/rizzonicola/Scripta-backend](https://github.com/rizzonicola/Scripta-backend)
- The server is free software too, released under **GPLv3**.
- Sync can run on launch, on note switch, on app lifecycle changes or after a configurable period of inactivity.
- Authentication tokens are kept in the platform's secure storage.

---

## 💻 Supported platforms

| Platform | Packages |
|:---|:---|
| **Android** | Universal APK and split APKs |
| **Linux** | x64 tarball, Flatpak bundle and AppImage |
| **Windows** | x64 and ARM64 installers |
| **macOS** | Universal DMG (Intel and Apple Silicon) |
| **iOS** | Unsigned IPA for sideloading |

> **Android / F-Droid:** Scripta is available on [F-Droid](https://f-droid.org/packages/cc.poppi.scripta/), or download the APK directly from [Releases](https://github.com/rizzonicola/Scripta/releases/latest). Note that the F-Droid build is signed by F-Droid, so it cannot update a GitHub-signed APK in place (and vice versa): export your notes first if you switch.

---

## 🚀 Download and install

<p align="center">
  <a href="https://f-droid.org/packages/cc.poppi.scripta/"><img src="https://f-droid.org/badge/get-it-on.png" alt="Get it on F-Droid" height="64" /></a>
  <a href="https://github.com/rizzonicola/Scripta/releases/latest"><img src="https://img.shields.io/badge/Download-GitHub%20Releases-0B3B3F?style=for-the-badge&logo=github&logoColor=white" alt="Download from GitHub Releases" height="64" /></a>
</p>

<p align="center"><strong>Android:</strong> install from F-Droid, or grab the APK from GitHub Releases.<br />
<strong>Linux, Windows, macOS and iOS:</strong> download the latest build from the <a href="https://github.com/rizzonicola/Scripta/releases/latest">Releases page</a>.</p>

<p align="center">
  <a href="https://github.com/rizzonicola/Scripta/releases/latest"><img src="https://img.shields.io/badge/Linux-tarball%20%C2%B7%20Flatpak%20%C2%B7%20AppImage-0B3B3F?style=for-the-badge&logo=linux&logoColor=white" alt="Download for Linux" /></a>
  <a href="https://github.com/rizzonicola/Scripta/releases/latest"><img src="https://img.shields.io/badge/Windows-x64%20%C2%B7%20ARM64-0B3B3F?style=for-the-badge&logo=windows&logoColor=white" alt="Download for Windows" /></a>
  <a href="https://github.com/rizzonicola/Scripta/releases/latest"><img src="https://img.shields.io/badge/macOS-Universal%20DMG-0B3B3F?style=for-the-badge&logo=apple&logoColor=white" alt="Download for macOS" /></a>
  <a href="https://github.com/rizzonicola/Scripta/releases/latest"><img src="https://img.shields.io/badge/iOS-Unsigned%20IPA-0B3B3F?style=for-the-badge&logo=apple&logoColor=white" alt="Download for iOS" /></a>
</p>

- **Android** — install the universal APK, or pick the split APK that matches your device architecture.
- **Linux** — extract the tarball and run `./Scripta-linux-x64/scripta`, install the Flatpak bundle with `flatpak install Scripta.flatpak`, or run the AppImage (verify it against the published `.sha256` file first).

<details>
<summary><strong>Flatpak permission note</strong> — read this before installing the Flatpak bundle</summary>

The Flatpak bundle currently requests read-only access to your entire home directory (`--filesystem=home:ro`) plus network access, so that opening/importing notes and folders from anywhere in your home keeps working. That means the Flatpak sandbox does **not** isolate Scripta from the rest of your home (other apps' data included) — it is a packaging convenience, not a security boundary. Restricting it (portal-based file access / documents-only) is planned but needs testing on a real Flatpak install first, so it is documented here rather than changed silently. If you prefer, you can tighten it yourself with `flatpak override --user --nofilesystem=home io.github.scripta.Scripta`, at the cost of direct path-based import/open access — including paths inside your Documents folder, since the bundle has no documents grant; only portal-based file picking, where supported, would still work.

</details>

- **Windows** — run the installer for your architecture (x64 or ARM64). The installer is not code-signed, so SmartScreen may warn that it is from an unknown publisher; only continue (More info → Run anyway) if you downloaded it from the official Releases page above.
- **macOS** — open the universal DMG and drag Scripta into Applications. The app is ad-hoc signed but not notarized by Apple, so Gatekeeper will warn on first launch; open it via right-click → Open (or Privacy & Security → Open Anyway) only if you downloaded it from the official Releases page above.
- **iOS** — sideload the unsigned IPA with your preferred tool.

### Build from source

<details>
<summary><strong>Toolchain note</strong> — Flutter/Dart versions and the NixOS caveat</summary>

Flutter 3.50.3 with Dart 3.14.3 (CI target, pinned in `.fvmrc`). The package minimums in `pubspec.yaml` are Flutter 3.50.0 / Dart 3.14.0, matching the committed `pubspec.lock`. **NixOS note:** the current `flake.lock` pins a Nixpkgs revision from before Flutter 3.50, so `nix develop` still provides Flutter 3.44, which does **not** meet those minimums and cannot build or test Scripta yet; the update steps are documented in `flake.nix`. Do not assume Nix and CI are aligned yet.

</details>

```bash
git clone https://github.com/rizzonicola/Scripta.git
cd Scripta

flutter pub get --enforce-lockfile
flutter run        # or: flutter run -d linux / windows / macos / <device-id>
```

Before opening a pull request, run:

```bash
flutter analyze --no-fatal-infos
flutter test
```

Performance benchmarks are opt-in (their thresholds are hardware-dependent) and run only when the Tests workflow is dispatched manually, or locally with `flutter test --dart-define=RUN_BENCHMARKS=true test/benchmark_math_performance_test.dart test/reading_parse_benchmark_test.dart`. The `live_*_e2e_test.dart` tests are manual verification against a dedicated test server — no CI job starts the backend — and they create data on that server, so never point them at a server you care about.

---

## ⌨️ Keyboard shortcuts

Available on Linux, Windows and macOS. On macOS, use `Cmd` instead of `Ctrl`.

| Action | Shortcut |
|:---|:---|
| New note / new folder | `Ctrl+N` / `Ctrl+Shift+N` |
| Save and sync now | `Ctrl+S` |
| Search notes / find in note | `Ctrl+Shift+F` / `Ctrl+F` |
| Toggle Edit ↔ Read-only | `Ctrl+E` |
| Focus mode / exit | `Ctrl+Shift+Enter` / `Esc` |
| Pin / move / duplicate / export / delete note | `Ctrl+Shift+P` / `M` / `D` / `E` / `Del` |
| Next / previous note | `Ctrl+PageDown` / `Ctrl+PageUp` |
| Bold / italic / link / heading 1–3 | `Ctrl+B` / `I` / `K` / `1`–`3` |
| Settings / shortcut list | `Ctrl+,` / `F1` |
| System fullscreen | `F11` |

Right-click a note, a folder (or use its `...` button), *All notes*, or any empty area of the sidebar or note list to open the matching context menu.

---

## 🧱 Built with

- [Flutter](https://flutter.dev) with [Riverpod](https://riverpod.dev) for the interface and state.
- SQLite (WAL mode) for fast, reliable local storage.
- [flutter_md](https://pub.dev/packages/flutter_md) and [flutter_math_fork](https://pub.dev/packages/flutter_math_fork) for Markdown and LaTeX rendering.
- [Inter](https://rsms.me/inter/) and [JetBrains Mono](https://www.jetbrains.com/lp/mono/), both licensed under the SIL Open Font License.

---

## 🤝 Contributing

Bug reports, feature ideas and pull requests are welcome. For larger changes, please open an issue first so the direction can be discussed before implementation.

- [Open an issue](https://github.com/rizzonicola/Scripta/issues)
- [Browse the source](https://github.com/rizzonicola/Scripta)
- Run `flutter analyze --no-fatal-infos` and `flutter test` before submitting a PR.

---

## 🔒 Privacy and contact

Scripta stores everything locally by default, contains no advertising,
analytics or telemetry, and synchronizes only with a server you configure
yourself. Details are in the [Privacy Policy](PRIVACY.md). For privacy
questions, security reports or anything else, write to
[info@poppi.cc](mailto:info@poppi.cc).

## 📄 License

Copyright © 2026 Nicola Rizzo.

Scripta is free and open-source software released under the [GNU General Public License v3.0](LICENSE).

<div align="center">

  <img src="icons/icon.svg" alt="Scripta" width="48" height="48" />

  <p><sub><strong>Scripta</strong> — your notes, your device.<br />
  <a href="#scripta">Back to top</a> · <a href="https://f-droid.org/packages/cc.poppi.scripta/">F-Droid</a> · <a href="https://github.com/rizzonicola/Scripta/releases/latest">Releases</a> · <a href="PRIVACY.md">Privacy</a></sub></p>

</div>
