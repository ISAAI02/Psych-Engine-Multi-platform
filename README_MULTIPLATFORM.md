# Psych-Engine-Multi-platform

Repositorio unificado de **Psych Engine 1.0.4** para **PC (Windows/Linux/macOS)**, **Android** y **Xbox UWP** (`winrt`).

## Estructura por plataforma
- **`source/`** — Código compartido con condicionales `#if desktop`, `#if android`, `#if mobile`, `#if winrt` y `#if (flixel >= "6.0.0")`.
- **`source_uwp/`** — Overrides exclusivos de Xbox UWP (`hxvlc/uwp/UWPVideoBackend.hx`, etc.), incluidos solo con `if="winrt"`.
- **`templates/`** — Plantillas de Android (`if="android"`).
- **`templates_uwp/`** y **`certs/`** — Plantillas Appx/manifiesto y certificados de Xbox UWP (`if="winrt"`).

## Scripts de dependencias (`setup/`)
- **Android / Xbox UWP:** `setup/unix.sh`, `setup/windows.bat`, `setup/windows-msvc.bat` — conservan los 4 forks de **`kittycathy233`** (`hxcpp`, `lime`, `flixel`, `linc_luajit`) + `openfl 9.4.1`, `flixel-addons 3.3.2`, `hxvlc 2.3.5`, `funkin.vis`, `grig.audio`, `extension-haptics`.
- **PC (Windows / Linux / macOS):** `setup/pc-unix.sh`, `setup/pc-windows.bat` — alineado con Android/Xbox en `openfl 9.4.1`, `flixel-addons 3.3.2`, `hxvlc 2.3.5`, `hxdiscord_rpc 1.3.0`, `funkin.vis` y `grig.audio` (más `hxcpp 4.3.2`, `flixel 5.6.1`, `lime 8.1.2`).

## Workflows (`.github/workflows/`)
- `main.yml` — Compilación de **PC** (Windows, Linux, macOS con parche `zutil.h` para Xcode 16.4).
- `build.yml` / `android.yml` — Compilación de **Android** (APK arm64/armv7).
- `uwp-xbox.yml` — Compilación y empaquetado **Xbox UWP** (Appx).

## Ajustes integrados
- **VSync** (`false` por defecto) en *Options → Visuals* (solo PC) guardado en `ClientPrefs`.
- **Fix de `PsychUIInputText`** para `openfl 9.4+` / `9.5+` (`caretIndex` acotado y `healthIcon` protegido contra `null`).
- **Fix de franja de `1 px` a la derecha** en `CustomFadeTransition`, `PauseSubState` y `Project.xml` (sin `allow-high-dpi`).
- **Shim 2-en-1 de `setFilters()` / `filters`** en `HScript.hx` para Flixel `6.x`.
- **Compatibilidad `hxdiscord_rpc 1.2.4` / `1.3.0`** en `Discord.hx`.
