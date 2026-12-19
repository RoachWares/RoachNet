<p align="center">
  <img src="https://roachnet.org/assets/readme/roachnet.png" width="100%" alt="RoachNet, offline on purpose: local AI, code, maps, media, games and your vault in one native Mac app.">
</p>

# RoachNet

RoachNet is a Mac app for keeping your AI, maps, notes and files working when the internet doesn't. Models run on your Mac's GPU. Maps, books, courses and saved pages live in one folder you can see, `~/RoachNet`, and nothing in it needs a server to open.

The app goes online when you ask it to, for example to download a model or a map pack, or to check for an update. Everything else works without a connection.

**RoachNet 1.1.4** · Apple Silicon, macOS 14 or later · [Download](https://github.com/RoachWares/RoachNet/releases/latest) · [Docs](https://roachnet.org/docs/) · [roachnet.org](https://roachnet.org/)

## What's in the app

<table>
  <tr>
    <td width="50%"><img src="https://roachnet.org/assets/screens/roachnet-native-home.webp" alt="RoachNet's Home pane"></td>
    <td width="50%"><img src="https://roachnet.org/assets/screens/roachnet-native-roachclaw.webp" alt="RoachClaw, the local AI workbench"></td>
  </tr>
  <tr>
    <td><b>Home</b> is where you start a chat or a project, open a map or jump into the Vault.</td>
    <td><b>RoachClaw</b> is the chat. It runs models on your Mac with RoachNet's own engine, so there's no Ollama to install.</td>
  </tr>
  <tr>
    <td><img src="https://roachnet.org/assets/screens/roachnet-native-dev.webp" alt="Dev Studio, the IDE workspace"></td>
    <td><img src="https://roachnet.org/assets/screens/roachnet-native-vault.webp" alt="The Vault, your library offline"></td>
  </tr>
  <tr>
    <td><b>Dev</b> is a coding workspace. RoachBrain keeps notes on the project, and RoachClaw can work alongside you.</td>
    <td><b>Vault</b> holds your notes, courses, books, saved web pages and whatever you install from RoachNet Apps.</td>
  </tr>
  <tr>
    <td colspan="2"><img src="https://roachnet.org/assets/screens/roachnet-native-runtime.webp" alt="Runtime, the engine room"></td>
  </tr>
  <tr>
    <td colspan="2"><b>Runtime</b> shows what's running and what's downloading. It's the first place to look when something goes wrong.</td>
  </tr>
</table>

## Install

1. Download `RoachNet-Setup-macOS.dmg` and `RoachNet-Setup-macOS.dmg.sha256` from the [latest release](https://github.com/RoachWares/RoachNet/releases/latest) into the same folder.
2. Check the download. If the file matches, this prints `OK`:

   ```sh
   shasum -a 256 -c RoachNet-Setup-macOS.dmg.sha256
   ```

3. Open the disk image and run **RoachNet Setup**.

> [!NOTE]
> RoachNet is ad-hoc signed and isn't notarized by Apple, so the first time you open RoachNet Setup, macOS says it can't verify it. Go to **System Settings › Privacy & Security** and choose **Open Anyway**. You only have to do this once. Without notarization, the hash check in step 2 is how you know the file wasn't changed on the way to you.

Setup puts the app in `~/RoachNet/app` and your data in `~/RoachNet/storage`. It doesn't install Node, Docker, Ollama or anything else on the side.

If you use Homebrew, the cask installs the same release:

```sh
brew tap --force RoachWares/roachnet
brew install --cask roachnet
```

## About this repository

This is the source for the RoachNet 1.1.4 release.

- `native/macos` has the app, its runtime (`roachnet-runtime`), the RoachInference engine and RoachNet Setup. It's one Swift package with the seven targets that ship.
- `collections` has the catalogs the app ships with: maps, models, packs and archives.
- `package.json` has the version and build number.

The repository is updated with each release. Issues and pull requests are turned off, so if something's wrong, please send an email.

## Help

The docs are at [roachnet.org/docs](https://roachnet.org/docs/). For bugs and questions, email [support@roachwares.org](mailto:support@roachwares.org). If it's a security problem, please email it instead of posting it anywhere public. The docs explain [how to report one](https://roachnet.org/docs/support/).

## License

Apache License 2.0. See [LICENSE](LICENSE).

---

<sub>RoachNet is made by RoachWares LLC.</sub>
