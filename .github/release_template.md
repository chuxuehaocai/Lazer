<div align=center>

[![Downloads](https://img.shields.io/github/downloads/__REPO__/__TAG__/total?style=flat-square&logo=github)](https://github.com/__REPO__/releases/tag/__TAG__)

</div>

__RELEASE_NOTES__

### ⬇️ Downloads

| OS / Arch | x86_64 | ARM64 |
|-----------|--------|-------|
| **Windows** | [![windows-x64-zip](https://img.shields.io/badge/windows-x64.zip-0078D4.svg?logo=data:image/svg%2bxml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHZpZXdCb3g9IjAgMCAyNCAyNCI+PHBhdGggZD0iTTAgMGgxMS4zNzd2MTEuMzcySDB6TTEyLjYyMyAwSDI0djExLjM3MkgxMi42MjN6TTAgMTIuNjIzaDExLjM3N1YyNEgweiBNMTIuNjIzIDEyLjYyM0gyNFYyNEgxMi42MjN6IiBmaWxsPSIjZmZmIi8+PC9zdmc+)](__BASE_URL__/Lazer-__TAG__-Windows-x86_64.zip) | — |
| **Linux** | [![linux-x64-appimage](https://img.shields.io/badge/linux-x64.AppImage-FCC624.svg?logo=linux)](__BASE_URL__/Lazer-__TAG__-Linux-x86_64.AppImage) · [![linux-x64-deb](https://img.shields.io/badge/linux-x64.deb-CE0056.svg?logo=debian)](__BASE_URL__/Lazer-__TAG__-Linux-x86_64.deb) · [![linux-x64-rpm](https://img.shields.io/badge/linux-x64.rpm-EE0000.svg?logo=redhat)](__BASE_URL__/Lazer-__TAG__-Linux-x86_64.rpm) · [![linux-x64-tar-gz](https://img.shields.io/badge/linux-x64.tar.gz-2E3440.svg?logo=linux)](__BASE_URL__/Lazer-__TAG__-Linux-x86_64.tar.gz) | [![linux-arm64-appimage](https://img.shields.io/badge/linux-ARM64.AppImage-FCC624.svg?logo=linux)](__BASE_URL__/Lazer-__TAG__-Linux-aarch64.AppImage) |
| **macOS** | — | [![macos-arm64-zip](https://img.shields.io/badge/macOS-ARM64.zip-4A4A4F.svg?logo=apple)](__BASE_URL__/Lazer-__TAG__-macOS-aarch64.zip) |
| **Android** | — | [![android-universal](https://img.shields.io/badge/android-universal.apk-3DDC84.svg?logo=android)](__BASE_URL__/Lazer-__TAG__-Android-universal.apk) |
| **iOS** | — | [![ios-arm64](https://img.shields.io/badge/iOS-ARM64.ipa-000000.svg?logo=apple)](__BASE_URL__/Lazer-__TAG__-iOS-aarch64.ipa) |

> #### Installation & Compatibility Notes
>
> `—` means this OS/architecture combination does not have a published artifact in the current build matrix.
>
> 📦 **Linux packages**: the `.deb`, `.rpm` and `.tar.gz` ship the same self-contained payload as the AppImage — GTK, libmpv and the native audio engine are bundled, so no extra runtime packages are required. The `.deb`/`.rpm` install to `/opt/lazer` and expose `/usr/bin/lazer`.
>
> ⚠️ **Linux AppImage**: mark it executable first with `chmod +x`.
>
> ⚠️ **Windows**: extract the whole ZIP before launching the EXE.
>
> ⚠️ **macOS**: the ZIP is ad-hoc signed, not Developer ID signed or notarized. If macOS blocks it, open **System Settings → Privacy & Security → Open Anyway**.
>
> ⚠️ **iOS**: the IPA is not code-signed for personal devices; self-sign it (e.g. AltStore/AltServer) before installing.

### 📄 Git Information

__BUILD_INFO__

### Commit Log

__COMMIT_LOG__
