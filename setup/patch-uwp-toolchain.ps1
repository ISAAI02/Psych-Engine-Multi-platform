$ErrorActionPreference = "Stop"

function Get-HaxelibPath([string]$libName) {
    $raw = (& haxelib path $libName) 2>&1
    foreach ($line in $raw) {
        $trimmed = "$line".Trim()
        if ($trimmed -and -not $trimmed.StartsWith("-") -and (Test-Path $trimmed)) {
            $cur = $trimmed
            while ($cur -and -not (Test-Path (Join-Path $cur "haxelib.json"))) {
                $parent = Split-Path $cur -Parent
                if ($parent -eq $cur) { break }
                $cur = $parent
            }
            if (Test-Path (Join-Path $cur "haxelib.json")) {
                return $cur
            }
            return $trimmed
        }
    }
    throw "Could not locate haxelib path for '$libName'"
}

$limeRoot = Get-HaxelibPath "lime"
$hxcppRoot = Get-HaxelibPath "hxcpp"

Write-Host "Lime root : $limeRoot"
Write-Host "HXCPP root: $hxcppRoot"

# 1. Patch Lime SDL WinRT config: replace removed XAudio2 driver with WASAPI
$sdlWinrtCfg = Join-Path $limeRoot "project\lib\sdl\include\configs\winrt\SDL_config.h"
if (Test-Path $sdlWinrtCfg) {
    $cfgText = [System.IO.File]::ReadAllText($sdlWinrtCfg)
    if ($cfgText -match "SDL_AUDIO_DRIVER_XAUDIO2") {
        $cfgText = $cfgText -replace "#define\s+SDL_AUDIO_DRIVER_XAUDIO2\s+1", "#define SDL_AUDIO_DRIVER_WASAPI`t1"
        [System.IO.File]::WriteAllText($sdlWinrtCfg, $cfgText, [System.Text.UTF8Encoding]::new($false))
        Write-Host "[Patched] $sdlWinrtCfg -> enabled SDL_AUDIO_DRIVER_WASAPI"
    }
}

# 2. Patch Lime SDL files.xml & SDL_winrtgamebar.cpp:
#    - compile SDL_wasapi.c alongside SDL_wasapi_winrt.cpp on winrt
#    - fix __FIEventHandler_1_IInspectable -> ABI::Windows::Foundation::IEventHandler<IInspectable*> for Win10/11 C++ SDK
$sdlGameBarCpp = Join-Path $limeRoot "project\lib\sdl\src\video\winrt\SDL_winrtgamebar.cpp"
if (Test-Path $sdlGameBarCpp) {
    $gbText = [System.IO.File]::ReadAllText($sdlGameBarCpp)
    if ($gbText.Contains("__FIEventHandler_1_IInspectable")) {
        $gbText = $gbText.Replace("__FIEventHandler_1_IInspectable", "ABI::Windows::Foundation::IEventHandler<IInspectable *>")
        [System.IO.File]::WriteAllText($sdlGameBarCpp, $gbText, [System.Text.UTF8Encoding]::new($false))
        Write-Host "[Patched] $sdlGameBarCpp -> fixed IEventHandler<IInspectable*> ABI type"
    }
}

$sdlFilesXml = Join-Path $limeRoot "project\lib\sdl\files.xml"
if (Test-Path $sdlFilesXml) {
    $filesText = [System.IO.File]::ReadAllText($sdlFilesXml)
    $filesModified = $false

    $targetLine = '<file name="${NATIVE_TOOLKIT_PATH}/sdl/src/audio/wasapi/SDL_wasapi_winrt.cpp" />'
    $wasapiCore = '<file name="${NATIVE_TOOLKIT_PATH}/sdl/src/audio/wasapi/SDL_wasapi.c" />'
    if ($filesText.Contains($targetLine) -and -not ($filesText -match 'SDL_wasapi\.c"\s*/>\s*\r?\n\s*<file name="\$\{NATIVE_TOOLKIT_PATH\}/sdl/src/audio/wasapi/SDL_wasapi_winrt\.cpp"')) {
        $filesText = $filesText.Replace($targetLine, "$wasapiCore`r`n            $targetLine")
        $filesModified = $true
    }

    $oldXinputLine = '<file name="${NATIVE_TOOLKIT_PATH}/sdl/src/core/windows/SDL_xinput.c" />'
    $newXinputLine = '<file name="${NATIVE_TOOLKIT_PATH}/sdl/src/core/windows/SDL_xinput.c" unless="winrt" />'
    if ($filesText.Contains($oldXinputLine)) {
        $filesText = $filesText.Replace($oldXinputLine, $newXinputLine)
        $filesModified = $true
    }

    $wgiXinputLine = '<file name="${NATIVE_TOOLKIT_PATH}/sdl/src/core/winrt/SDL_wgi_xinput.cpp" />'
    if ($filesText.Contains($targetLine) -and -not $filesText.Contains("SDL_wgi_xinput.cpp")) {
        $filesText = $filesText.Replace($targetLine, "$targetLine`r`n            $wgiXinputLine")
        $filesModified = $true
    }

    if ($filesModified) {
        [System.IO.File]::WriteAllText($sdlFilesXml, $filesText, [System.Text.UTF8Encoding]::new($false))
        Write-Host "[Patched] $sdlFilesXml -> added SDL_wasapi.c + SDL_wgi_xinput.cpp to winrt section"
    }
}

# 2a-audio. Patch SDL_wasapi.c & SDL_wasapi_winrt.cpp:
#    - Boost WASAPI audio mixer thread priority to THREAD_PRIORITY_TIME_CRITICAL on UWP/Xbox
#    - Request clean 2-channel Stereo 32-bit IEEE Float (48 kHz) with AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM
#      | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY and a stable ~32ms shared buffer instead of tiny ~3ms
#      MinimumDevicePeriod + AUDCLNT_STREAMFLAGS_RATEADJUST (eliminates robotic/buzzing HDMI audio & 5.1/7.1 mismatch!)
$sdlWasapiWinrtCpp = Join-Path $limeRoot "project\lib\sdl\src\audio\wasapi\SDL_wasapi_winrt.cpp"
if (Test-Path $sdlWasapiWinrtCpp) {
    $wwText = [System.IO.File]::ReadAllText($sdlWasapiWinrtCpp)
    $oldThreadInit = "// !!! FIXME: set this thread to `"Pro Audio`" priority."
    if ($wwText.Contains($oldThreadInit) -and -not $wwText.Contains("THREAD_PRIORITY_TIME_CRITICAL")) {
        $wwTarget = @"
void
WASAPI_PlatformThreadInit(_THIS)
{
    // !!! FIXME: set this thread to "Pro Audio" priority.
}
"@
        $wwReplace = @"
void
WASAPI_PlatformThreadInit(_THIS)
{
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_TIME_CRITICAL);
}
"@
        $wwText = [regex]::Replace($wwText, 'void\s+WASAPI_PlatformThreadInit\(_THIS\)\s*\{\s*// !!! FIXME: set this thread to "Pro Audio" priority\.\s*\}', $wwReplace.Trim())
        [System.IO.File]::WriteAllText($sdlWasapiWinrtCpp, $wwText, [System.Text.UTF8Encoding]::new($false))
        Write-Host "[Patched] $sdlWasapiWinrtCpp -> boosted WASAPI audio thread to THREAD_PRIORITY_TIME_CRITICAL"
    }
}

$sdlWasapiC = Join-Path $limeRoot "project\lib\sdl\src\audio\wasapi\SDL_wasapi.c"
if (Test-Path $sdlWasapiC) {
    $wcText = [System.IO.File]::ReadAllText($sdlWasapiC)
    if (-not $wcText.Contains("PSYCH_UWP_WASAPI_HQ")) {
        $oldRateDef = @"
#ifndef AUDCLNT_STREAMFLAGS_RATEADJUST
#define AUDCLNT_STREAMFLAGS_RATEADJUST  0x00100000
#endif
"@
        $newRateDef = @"
#ifndef AUDCLNT_STREAMFLAGS_RATEADJUST
#define AUDCLNT_STREAMFLAGS_RATEADJUST  0x00100000
#endif
#ifndef AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM
#define AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM 0x80000000
#endif
#ifndef AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY
#define AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY 0x08000000
#endif
/* PSYCH_UWP_WASAPI_HQ */
"@
        $wcText = [regex]::Replace($wcText, '#ifndef\s+AUDCLNT_STREAMFLAGS_RATEADJUST[\s\S]*?#endif', $newRateDef.Trim(), 1)

        $prepReplacement = @'
    ret = IAudioClient_GetMixFormat(client, &waveformat);
    if (FAILED(ret)) {
        return WIN_SetErrorFromHRESULT("WASAPI can't determine mix format", ret);
    }

    SDL_assert(waveformat != NULL);
    this->hidden->waveformat = waveformat;

    {
        REFERENCE_TIME default_period = 0;
        REFERENCE_TIME min_period = 0;
        if (FAILED(IAudioClient_GetDevicePeriod(client, &default_period, &min_period))) {
            default_period = 100000; /* 10ms fallback */
        }
        /* Use ~32ms shared-mode ring buffer (~16ms per half-buffer callback) to prevent micro-underruns over HDMI */
        duration = 320000;
        if (default_period * 3 > duration) {
            duration = default_period * 3;
        }
    }

    /* On playback, request clean 2-channel Stereo 32-bit IEEE Float at the desired rate (48 kHz)
       with Windows/Xbox high-quality SRC so Xbox OS handles HDMI Stereo/5.1/7.1/Dolby output natively! */
    if (!this->iscapture && (sharemode == AUDCLNT_SHAREMODE_SHARED)) {
        WAVEFORMATEXTENSIBLE stereo_ext;
        const DWORD target_rate = (this->spec.freq > 0) ? (DWORD)this->spec.freq : waveformat->nSamplesPerSec;
        DWORD hq_flags = AUDCLNT_STREAMFLAGS_EVENTCALLBACK | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;

        SDL_zero(stereo_ext);
        stereo_ext.Format.wFormatTag = WAVE_FORMAT_EXTENSIBLE;
        stereo_ext.Format.nChannels = 2;
        stereo_ext.Format.nSamplesPerSec = target_rate;
        stereo_ext.Format.wBitsPerSample = 32;
        stereo_ext.Format.nBlockAlign = 8;
        stereo_ext.Format.nAvgBytesPerSec = target_rate * 8;
        stereo_ext.Format.cbSize = sizeof(WAVEFORMATEXTENSIBLE) - sizeof(WAVEFORMATEX);
        stereo_ext.Samples.wValidBitsPerSample = 32;
        stereo_ext.dwChannelMask = 0x3; /* SPEAKER_FRONT_LEFT | SPEAKER_FRONT_RIGHT */
        stereo_ext.SubFormat = SDL_KSDATAFORMAT_SUBTYPE_IEEE_FLOAT;

        ret = IAudioClient_Initialize(client, sharemode, hq_flags, duration, 0, (WAVEFORMATEX *)&stereo_ext, NULL);
        if (SUCCEEDED(ret)) {
            this->spec.channels = 2;
            this->spec.format = AUDIO_F32SYS;
            this->spec.freq = (int)target_rate;
            valid_format = SDL_TRUE;
        }
    }

    if (!valid_format) {
        this->spec.channels = (Uint8) waveformat->nChannels;

        if ((waveformat->wFormatTag == WAVE_FORMAT_IEEE_FLOAT) && (waveformat->wBitsPerSample == 32)) {
            wasapi_format = AUDIO_F32SYS;
        } else if ((waveformat->wFormatTag == WAVE_FORMAT_PCM) && (waveformat->wBitsPerSample == 16)) {
            wasapi_format = AUDIO_S16SYS;
        } else if ((waveformat->wFormatTag == WAVE_FORMAT_PCM) && (waveformat->wBitsPerSample == 32)) {
            wasapi_format = AUDIO_S32SYS;
        } else if (waveformat->wFormatTag == WAVE_FORMAT_EXTENSIBLE) {
            const WAVEFORMATEXTENSIBLE *ext = (const WAVEFORMATEXTENSIBLE *) waveformat;
            if ((SDL_memcmp(&ext->SubFormat, &SDL_KSDATAFORMAT_SUBTYPE_IEEE_FLOAT, sizeof (GUID)) == 0) && (waveformat->wBitsPerSample == 32)) {
                wasapi_format = AUDIO_F32SYS;
            } else if ((SDL_memcmp(&ext->SubFormat, &SDL_KSDATAFORMAT_SUBTYPE_PCM, sizeof (GUID)) == 0) && (waveformat->wBitsPerSample == 16)) {
                wasapi_format = AUDIO_S16SYS;
            } else if ((SDL_memcmp(&ext->SubFormat, &SDL_KSDATAFORMAT_SUBTYPE_PCM, sizeof (GUID)) == 0) && (waveformat->wBitsPerSample == 32)) {
                wasapi_format = AUDIO_S32SYS;
            }
        }

        while ((!valid_format) && (test_format)) {
            if (test_format == wasapi_format) {
                this->spec.format = test_format;
                valid_format = SDL_TRUE;
                break;
            }
            test_format = SDL_NextAudioFormat();
        }

        if (!valid_format) {
            return SDL_SetError("WASAPI: Unsupported audio format");
        }

        streamflags |= AUDCLNT_STREAMFLAGS_EVENTCALLBACK;
        if (this->spec.freq != (int)waveformat->nSamplesPerSec) {
            if (!this->iscapture && (sharemode == AUDCLNT_SHAREMODE_SHARED)) {
                streamflags |= (AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY);
                waveformat->nSamplesPerSec = (DWORD)this->spec.freq;
                waveformat->nAvgBytesPerSec = waveformat->nSamplesPerSec * waveformat->nChannels * (waveformat->wBitsPerSample / 8);
            } else {
                this->spec.freq = waveformat->nSamplesPerSec;
            }
        }

        ret = IAudioClient_Initialize(client, sharemode, streamflags, duration, sharemode == AUDCLNT_SHAREMODE_SHARED ? 0 : duration, waveformat, NULL);
        if (FAILED(ret)) {
            return WIN_SetErrorFromHRESULT("WASAPI can't initialize audio client", ret);
        }
    }
'@
        $prepPattern = 'ret = IAudioClient_GetMixFormat\(client, &waveformat\);[\s\S]*?ret = IAudioClient_Initialize\(client, sharemode, streamflags, duration, sharemode == AUDCLNT_SHAREMODE_SHARED \? 0 : duration, waveformat, NULL\);\s*if \(FAILED\(ret\)\) \{\s*return WIN_SetErrorFromHRESULT\("WASAPI can''t initialize audio client", ret\);\s*\}'
        if ($wcText -notmatch $prepPattern) {
            throw "Could not match WASAPI_PrepDevice block in $sdlWasapiC"
        }
        $wcText = [regex]::Replace($wcText, $prepPattern, $prepReplacement.Trim(), 1)
        [System.IO.File]::WriteAllText($sdlWasapiC, $wcText, [System.Text.UTF8Encoding]::new($false))
        Write-Host "[Patched] $sdlWasapiC -> 48kHz Stereo Float32 AUTOCONVERTPCM + SRC_DEFAULT_QUALITY + 32ms HDMI buffer"
    }
}

# 2b. Create SDL_wgi_xinput.cpp & patch SDL_xinputjoystick.c + SDL_windowsjoystick.c:
#     On Xbox One / Xbox Series X|S UWP, xinputuap.lib returns ERROR_DEVICE_NOT_CONNECTED!
#     Bridge Windows::Gaming::Input::Gamepad directly into SDL_XInput* so all Xbox buttons,
#     LB/RB bumpers, LT/RT analog triggers, D-Pad, sticks, L3/R3, Start/Back, and rumble work natively!
$sdlWinrtCoreDir = Join-Path $limeRoot "project\lib\sdl\src\core\winrt"
if (Test-Path $sdlWinrtCoreDir) {
    $wgiCppPath = Join-Path $sdlWinrtCoreDir "SDL_wgi_xinput.cpp"
    $wgiCppContent = @'
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <Windows.h>
#include <Xinput.h>
#include <string.h>
#include <math.h>

extern "C" {
#ifndef HAVE_XINPUT_GAMEPAD_EX
typedef struct {
    WORD wButtons;
    BYTE bLeftTrigger;
    BYTE bRightTrigger;
    SHORT sThumbLX;
    SHORT sThumbLY;
    SHORT sThumbRX;
    SHORT sThumbRY;
    DWORD dwPaddingReserved;
} XINPUT_GAMEPAD_EX;
#endif

#ifndef HAVE_XINPUT_STATE_EX
typedef struct {
    DWORD dwPacketNumber;
    XINPUT_GAMEPAD_EX Gamepad;
} XINPUT_STATE_EX;
#endif

typedef struct {
    BYTE BatteryType;
    BYTE BatteryLevel;
} XINPUT_BATTERY_INFORMATION_EX;

typedef DWORD (WINAPI *XInputGetState_t)(DWORD dwUserIndex, XINPUT_STATE_EX* pState);
typedef DWORD (WINAPI *XInputSetState_t)(DWORD dwUserIndex, XINPUT_VIBRATION* pVibration);
typedef DWORD (WINAPI *XInputGetCapabilities_t)(DWORD dwUserIndex, DWORD dwFlags, XINPUT_CAPABILITIES* pCapabilities);
typedef DWORD (WINAPI *XInputGetBatteryInformation_t)(DWORD dwUserIndex, BYTE devType, XINPUT_BATTERY_INFORMATION_EX* pBatteryInformation);

XInputGetState_t SDL_XInputGetState = NULL;
XInputSetState_t SDL_XInputSetState = NULL;
XInputGetCapabilities_t SDL_XInputGetCapabilities = NULL;
XInputGetBatteryInformation_t SDL_XInputGetBatteryInformation = NULL;
DWORD SDL_XInputVersion = 0;
}

namespace sdl_uwp_wgi {

static INIT_ONCE g_wgiOnce = INIT_ONCE_STATIC_INIT;
static CRITICAL_SECTION g_wgiLock;
static XINPUT_GAMEPAD_EX g_lastPad[XUSER_MAX_COUNT] = {};
static DWORD g_packetNum[XUSER_MAX_COUNT] = { 1, 1, 1, 1 };
static XINPUT_VIBRATION g_lastVib[XUSER_MAX_COUNT] = {};
static bool g_vibInit[XUSER_MAX_COUNT] = {};

static BOOL CALLBACK InitWgiOnce(PINIT_ONCE, PVOID, PVOID*)
{
    InitializeCriticalSection(&g_wgiLock);
    return TRUE;
}

static inline double Clamp01(double v)
{
    if (v < 0.0) return 0.0;
    if (v > 1.0) return 1.0;
    return v;
}

static inline SHORT ClampThumb(double v)
{
    if (v <= -1.0) return -32767;
    if (v >= 1.0) return 32767;
    return (SHORT)(v * 32767.0);
}

static Windows::Gaming::Input::Gamepad^ GetWgiPad(DWORD idx)
{
    if (idx >= XUSER_MAX_COUNT) return nullptr;
    try {
        auto pads = Windows::Gaming::Input::Gamepad::Gamepads;
        if (pads != nullptr && idx < pads->Size) {
            return pads->GetAt(idx);
        }
    } catch (...) {}
    return nullptr;
}

static DWORD WINAPI WGI_XInputGetCapabilities(DWORD dwUserIndex, DWORD dwFlags, XINPUT_CAPABILITIES* pCapabilities)
{
    InitOnceExecuteOnce(&g_wgiOnce, InitWgiOnce, nullptr, nullptr);
    if (!pCapabilities || dwUserIndex >= XUSER_MAX_COUNT) {
        return ERROR_BAD_ARGUMENTS;
    }

    EnterCriticalSection(&g_wgiLock);
    auto pad = GetWgiPad(dwUserIndex);
    LeaveCriticalSection(&g_wgiLock);

    if (pad != nullptr) {
        memset(pCapabilities, 0, sizeof(*pCapabilities));
        pCapabilities->Type = XINPUT_DEVTYPE_GAMEPAD;
        pCapabilities->SubType = XINPUT_DEVSUBTYPE_GAMEPAD;
        pCapabilities->Flags = 0;
        pCapabilities->Gamepad.wButtons = 0xF3FF;
        pCapabilities->Gamepad.bLeftTrigger = 0xFF;
        pCapabilities->Gamepad.bRightTrigger = 0xFF;
        pCapabilities->Gamepad.sThumbLX = 32767;
        pCapabilities->Gamepad.sThumbLY = 32767;
        pCapabilities->Gamepad.sThumbRX = 32767;
        pCapabilities->Gamepad.sThumbRY = 32767;
        pCapabilities->Vibration.wLeftMotorSpeed = 0xFFFF;
        pCapabilities->Vibration.wRightMotorSpeed = 0xFFFF;
        return ERROR_SUCCESS;
    }

    return XInputGetCapabilities(dwUserIndex, dwFlags, pCapabilities);
}

static DWORD WINAPI WGI_XInputGetState(DWORD dwUserIndex, XINPUT_STATE_EX* pState)
{
    InitOnceExecuteOnce(&g_wgiOnce, InitWgiOnce, nullptr, nullptr);
    if (!pState || dwUserIndex >= XUSER_MAX_COUNT) {
        return ERROR_BAD_ARGUMENTS;
    }

    EnterCriticalSection(&g_wgiLock);
    auto pad = GetWgiPad(dwUserIndex);
    if (pad != nullptr) {
        try {
            auto r = pad->GetCurrentReading();
            using Windows::Gaming::Input::GamepadButtons;
            const unsigned int b = static_cast<unsigned int>(r.Buttons);
            XINPUT_GAMEPAD_EX gp = {};

            if (b & static_cast<unsigned int>(GamepadButtons::DPadUp))          gp.wButtons |= XINPUT_GAMEPAD_DPAD_UP;
            if (b & static_cast<unsigned int>(GamepadButtons::DPadDown))        gp.wButtons |= XINPUT_GAMEPAD_DPAD_DOWN;
            if (b & static_cast<unsigned int>(GamepadButtons::DPadLeft))        gp.wButtons |= XINPUT_GAMEPAD_DPAD_LEFT;
            if (b & static_cast<unsigned int>(GamepadButtons::DPadRight))       gp.wButtons |= XINPUT_GAMEPAD_DPAD_RIGHT;
            if (b & static_cast<unsigned int>(GamepadButtons::Menu))            gp.wButtons |= XINPUT_GAMEPAD_START;
            if (b & static_cast<unsigned int>(GamepadButtons::View))            gp.wButtons |= XINPUT_GAMEPAD_BACK;
            if (b & static_cast<unsigned int>(GamepadButtons::LeftThumbstick))  gp.wButtons |= XINPUT_GAMEPAD_LEFT_THUMB;
            if (b & static_cast<unsigned int>(GamepadButtons::RightThumbstick)) gp.wButtons |= XINPUT_GAMEPAD_RIGHT_THUMB;
            if (b & static_cast<unsigned int>(GamepadButtons::LeftShoulder))    gp.wButtons |= XINPUT_GAMEPAD_LEFT_SHOULDER;
            if (b & static_cast<unsigned int>(GamepadButtons::RightShoulder))   gp.wButtons |= XINPUT_GAMEPAD_RIGHT_SHOULDER;
            if (b & static_cast<unsigned int>(GamepadButtons::A))               gp.wButtons |= XINPUT_GAMEPAD_A;
            if (b & static_cast<unsigned int>(GamepadButtons::B))               gp.wButtons |= XINPUT_GAMEPAD_B;
            if (b & static_cast<unsigned int>(GamepadButtons::X))               gp.wButtons |= XINPUT_GAMEPAD_X;
            if (b & static_cast<unsigned int>(GamepadButtons::Y))               gp.wButtons |= XINPUT_GAMEPAD_Y;

            gp.bLeftTrigger  = (BYTE)(Clamp01(r.LeftTrigger) * 255.0 + 0.5);
            gp.bRightTrigger = (BYTE)(Clamp01(r.RightTrigger) * 255.0 + 0.5);
            gp.sThumbLX = ClampThumb(r.LeftThumbstickX);
            gp.sThumbLY = ClampThumb(r.LeftThumbstickY);
            gp.sThumbRX = ClampThumb(r.RightThumbstickX);
            gp.sThumbRY = ClampThumb(r.RightThumbstickY);

            if (memcmp(&gp, &g_lastPad[dwUserIndex], sizeof(gp)) != 0) {
                g_lastPad[dwUserIndex] = gp;
                g_packetNum[dwUserIndex]++;
                if (g_packetNum[dwUserIndex] == 0) g_packetNum[dwUserIndex] = 1;
            }

            pState->dwPacketNumber = g_packetNum[dwUserIndex];
            pState->Gamepad = gp;
            LeaveCriticalSection(&g_wgiLock);
            return ERROR_SUCCESS;
        } catch (...) {}
    }
    LeaveCriticalSection(&g_wgiLock);

    memset(pState, 0, sizeof(*pState));
    return XInputGetState(dwUserIndex, reinterpret_cast<XINPUT_STATE*>(pState));
}

static DWORD WINAPI WGI_XInputSetState(DWORD dwUserIndex, XINPUT_VIBRATION* pVibration)
{
    InitOnceExecuteOnce(&g_wgiOnce, InitWgiOnce, nullptr, nullptr);
    if (!pVibration || dwUserIndex >= XUSER_MAX_COUNT) {
        return ERROR_BAD_ARGUMENTS;
    }

    EnterCriticalSection(&g_wgiLock);
    if (g_vibInit[dwUserIndex] &&
        g_lastVib[dwUserIndex].wLeftMotorSpeed == pVibration->wLeftMotorSpeed &&
        g_lastVib[dwUserIndex].wRightMotorSpeed == pVibration->wRightMotorSpeed) {
        LeaveCriticalSection(&g_wgiLock);
        return ERROR_SUCCESS;
    }
    auto pad = GetWgiPad(dwUserIndex);
    if (pad != nullptr) {
        try {
            Windows::Gaming::Input::GamepadVibration vib = {};
            vib.LeftMotor = (double)pVibration->wLeftMotorSpeed / 65535.0;
            vib.RightMotor = (double)pVibration->wRightMotorSpeed / 65535.0;
            pad->Vibration = vib;
            g_lastVib[dwUserIndex] = *pVibration;
            g_vibInit[dwUserIndex] = true;
            LeaveCriticalSection(&g_wgiLock);
            return ERROR_SUCCESS;
        } catch (...) {}
    }
    LeaveCriticalSection(&g_wgiLock);

    return XInputSetState(dwUserIndex, pVibration);
}

static DWORD WINAPI WGI_XInputGetBatteryInformation(DWORD dwUserIndex, BYTE devType, XINPUT_BATTERY_INFORMATION_EX* pBatteryInformation)
{
    if (!pBatteryInformation || dwUserIndex >= XUSER_MAX_COUNT) {
        return ERROR_BAD_ARGUMENTS;
    }
    EnterCriticalSection(&g_wgiLock);
    auto pad = GetWgiPad(dwUserIndex);
    LeaveCriticalSection(&g_wgiLock);
    if (pad != nullptr) {
        pBatteryInformation->BatteryType = BATTERY_TYPE_WIRED;
        pBatteryInformation->BatteryLevel = BATTERY_LEVEL_FULL;
        return ERROR_SUCCESS;
    }
    return XInputGetBatteryInformation(dwUserIndex, devType, reinterpret_cast<XINPUT_BATTERY_INFORMATION*>(pBatteryInformation));
}

} // namespace sdl_uwp_wgi

extern "C" {

int WIN_LoadXInputDLL(void)
{
    SDL_XInputGetState = &sdl_uwp_wgi::WGI_XInputGetState;
    SDL_XInputSetState = &sdl_uwp_wgi::WGI_XInputSetState;
    SDL_XInputGetCapabilities = &sdl_uwp_wgi::WGI_XInputGetCapabilities;
    SDL_XInputGetBatteryInformation = &sdl_uwp_wgi::WGI_XInputGetBatteryInformation;
    SDL_XInputVersion = (1 << 16) | 4;
    return 0;
}

void WIN_UnloadXInputDLL(void)
{
}

} // extern "C"
'@
    [System.IO.File]::WriteAllText($wgiCppPath, $wgiCppContent.Trim(), [System.Text.UTF8Encoding]::new($false))
    Write-Host "[Created] $wgiCppPath -> Windows::Gaming::Input::Gamepad bridge for Xbox Series X|S"
}

$sdlXinputJoyC = Join-Path $limeRoot "project\lib\sdl\src\joystick\windows\SDL_xinputjoystick.c"
if (Test-Path $sdlXinputJoyC) {
    $xjText = [System.IO.File]::ReadAllText($sdlXinputJoyC)
    $oldCustomName = 'name = SDL_GetCustomJoystickName(vendor, product);'
    $newCustomName = "#ifdef __WINRT__`r`n    name = NULL;`r`n#else`r`n    name = SDL_GetCustomJoystickName(vendor, product);`r`n#endif"
    if ($xjText.Contains($oldCustomName) -and -not $xjText.Contains("#ifdef __WINRT__`r`n    name = NULL;")) {
        $xjText = $xjText.Replace($oldCustomName, $newCustomName)
        [System.IO.File]::WriteAllText($sdlXinputJoyC, $xjText, [System.Text.UTF8Encoding]::new($false))
        Write-Host "[Patched] $sdlXinputJoyC -> report 'XInput Controller' name on WinRT for FlxGamepad XINPUT model"
    }
}

$sdlWinJoyC = Join-Path $limeRoot "project\lib\sdl\src\joystick\windows\SDL_windowsjoystick.c"
if (Test-Path $sdlWinJoyC) {
    $wjText = [System.IO.File]::ReadAllText($sdlWinJoyC)
    $oldWait = 'SDL_CondWaitTimeout(s_condJoystickThread, s_mutexJoyStickEnum, 1000);'
    $newWait = 'SDL_CondWaitTimeout(s_condJoystickThread, s_mutexJoyStickEnum, 250);'
    if ($wjText.Contains($oldWait)) {
        $wjText = $wjText.Replace($oldWait, $newWait)
        [System.IO.File]::WriteAllText($sdlWinJoyC, $wjText, [System.Text.UTF8Encoding]::new($false))
        Write-Host "[Patched] $sdlWinJoyC -> 250ms Xbox controller hotplug polling"
    }
}

# 3. Patch Lime Build.xml, include.xml, and lib/harfbuzz/files.xml:
#    - link xinputuap.lib instead of desktop Xinput.lib on winrt
#    - enable LIME_HARFBUZZ on winrt (fixes 0xC0000005 NULL lime_hb_ft_font_create_referenced crash when rendering text!)
#    - disable Win32 Uniscribe/DirectWrite/mmap in HarfBuzz on winrt and map C++/CX 'generic' keyword via __identifier(generic)
#    - unset lime-curl on winrt so zero NULL CFFI pointers remain
$limeIncludeXml = Join-Path $limeRoot "include.xml"
if (Test-Path $limeIncludeXml) {
    $incText = [System.IO.File]::ReadAllText($limeIncludeXml)
    $oldCurlDef = '<define name="lime-curl" unless="lime-console || lime-switch || emscripten || flash || html5" />'
    $newCurlDef = '<define name="lime-curl" unless="lime-console || lime-switch || emscripten || flash || html5 || winrt" />'
    if ($incText.Contains($oldCurlDef)) {
        $incText = $incText.Replace($oldCurlDef, $newCurlDef)
        [System.IO.File]::WriteAllText($limeIncludeXml, $incText, [System.Text.UTF8Encoding]::new($false))
        Write-Host "[Patched] $limeIncludeXml -> disabled lime-curl define on winrt"
    }
}

$limeBuildXml = Join-Path $limeRoot "project\Build.xml"
if (Test-Path $limeBuildXml) {
    $buildText = [System.IO.File]::ReadAllText($limeBuildXml)
    $modifiedBuild = $false

    if ($buildText.Contains('<lib name="Xinput.lib" if="winrt" />')) {
        $buildText = $buildText.Replace('<lib name="Xinput.lib" if="winrt" />', '<lib name="xinputuap.lib" if="winrt" />')
        $modifiedBuild = $true
    }
    if ($buildText.Contains('<set name="LIME_HARFBUZZ" value="1" unless="winrt" />')) {
        $buildText = $buildText.Replace('<set name="LIME_HARFBUZZ" value="1" unless="winrt" />', '<set name="LIME_HARFBUZZ" value="1" />')
        $modifiedBuild = $true
    }
    if ($buildText.Contains('<compilerflag value="-DLIME_HARFBUZZ" />') -and -not $buildText.Contains('__identifier(generic)')) {
        $buildText = $buildText.Replace('<compilerflag value="-DLIME_HARFBUZZ" />', "<compilerflag value=`"-DLIME_HARFBUZZ`" />`r`n`t`t`t`t<compilerflag value=`"-Dgeneric=__identifier(generic)`" if=`"winrt`" />")
        $modifiedBuild = $true
    }
    if ($buildText.Contains('<lib name="usp10.lib" if="LIME_HARFBUZZ" />')) {
        $buildText = $buildText.Replace('<lib name="usp10.lib" if="LIME_HARFBUZZ" />', '<lib name="usp10.lib" if="LIME_HARFBUZZ" unless="winrt" />')
        $buildText = $buildText.Replace('<lib name="rpcrt4.lib" if="LIME_HARFBUZZ" />', '<lib name="rpcrt4.lib" if="LIME_HARFBUZZ" unless="winrt" />')
        $modifiedBuild = $true
    }

    if ($modifiedBuild) {
        [System.IO.File]::WriteAllText($limeBuildXml, $buildText, [System.Text.UTF8Encoding]::new($false))
        Write-Host "[Patched] $limeBuildXml -> enabled LIME_HARFBUZZ & xinputuap.lib on winrt"
    }
}

$hbFilesXml = Join-Path $limeRoot "project\lib\harfbuzz\files.xml"
if (Test-Path $hbFilesXml) {
    $hbText = [System.IO.File]::ReadAllText($hbFilesXml)
    $hbModified = $false

    if (-not $hbText.Contains("-DHB_NO_MMAP")) {
        $hbText = $hbText.Replace('<compilerflag value="-DHB_NO_MT" />', "<compilerflag value=`"-DHB_NO_MT`" />`r`n`t`t<compilerflag value=`"-DHB_NO_MMAP`" if=`"winrt`" />`r`n`t`t<compilerflag value=`"-Dgeneric=__identifier(generic)`" if=`"winrt`" />")
        $hbText = $hbText.Replace('<compilerflag value="-DHAVE_UNISCRIBE" if="windows" />', '<compilerflag value="-DHAVE_UNISCRIBE" if="windows" unless="winrt" />')
        $hbText = $hbText.Replace('<compilerflag value="-DHAVE_DIRECTWRITE" if="windows HXCPP_M64" />', '<compilerflag value="-DHAVE_DIRECTWRITE" if="windows HXCPP_M64" unless="winrt" />')
        $hbText = $hbText.Replace('<file name="${NATIVE_TOOLKIT_PATH}/harfbuzz/src/hb-uniscribe.cc" if="windows" />', '<file name="${NATIVE_TOOLKIT_PATH}/harfbuzz/src/hb-uniscribe.cc" if="windows" unless="winrt" />')
        $hbText = $hbText.Replace('<file name="${NATIVE_TOOLKIT_PATH}/harfbuzz/src/hb-directwrite.cc" if="windows HXCPP_M64" />', '<file name="${NATIVE_TOOLKIT_PATH}/harfbuzz/src/hb-directwrite.cc" if="windows HXCPP_M64" unless="winrt" />')
        $hbModified = $true
    }

    if ($hbModified) {
        [System.IO.File]::WriteAllText($hbFilesXml, $hbText, [System.Text.UTF8Encoding]::new($false))
        Write-Host "[Patched] $hbFilesXml -> configured portable FreeType+OT HarfBuzz build for winrt"
    }
}

# 4. Patch Lime src/system/Locale.cpp: replace banned Win32 GetLocaleInfoA with UWP GetLocaleInfoEx
$localeCpp = Join-Path $limeRoot "project\src\system\Locale.cpp"
if (Test-Path $localeCpp) {
    $locContent = @'
#include <system/Locale.h>

#if defined(HX_WINDOWS)
#include <windows.h>
#elif defined(HX_LINUX)
#include <stdlib.h>
#include <string.h>
#include <clocale>
#endif

namespace lime {

	std::string* Locale::GetSystemLocale () {

		#if defined(HX_WINRT)

		WCHAR langW[16] = {0};
		WCHAR ctryW[16] = {0};
		char language[16] = {0};
		char country[16] = {0};

		if (GetLocaleInfoEx (LOCALE_NAME_USER_DEFAULT, LOCALE_SISO639LANGNAME, langW, 16) > 0) {
			WideCharToMultiByte (CP_UTF8, 0, langW, -1, language, sizeof(language), NULL, NULL);
		} else {
			language[0] = 'e'; language[1] = 'n'; language[2] = 0;
		}

		if (GetLocaleInfoEx (LOCALE_NAME_USER_DEFAULT, LOCALE_SISO3166CTRYNAME, ctryW, 16) > 0) {
			WideCharToMultiByte (CP_UTF8, 0, ctryW, -1, country, sizeof(country), NULL, NULL);
		} else {
			country[0] = 'U'; country[1] = 'S'; country[2] = 0;
		}

		return new std::string (std::string (language) + "_" + std::string (country));

		#elif defined(HX_WINDOWS)

		char language[5] = {0};
		char country[5] = {0};

		GetLocaleInfoA (LOCALE_USER_DEFAULT, LOCALE_SISO639LANGNAME, language, sizeof (language) / sizeof (char));
		GetLocaleInfoA (LOCALE_USER_DEFAULT, LOCALE_SISO3166CTRYNAME, country, sizeof (country) / sizeof (char));

		std::string* locale = new std::string (std::string (language) + "_" + std::string (country));
		return locale;

		#elif defined(HX_LINUX)

		const char* locale = getenv ("LANG");
		if (!locale) { locale = setlocale (LC_ALL, ""); }
		if (locale) { return new std::string (locale); }
		return 0;

		#else

		return 0;

		#endif

	}

}
'@
    [System.IO.File]::WriteAllText($localeCpp, $locContent, [System.Text.UTF8Encoding]::new($false))
    Write-Host "[Patched] $localeCpp -> replaced GetLocaleInfoA with UWP GetLocaleInfoEx"
}

# 5. Patch Lime src/system/System.cpp: guard desktop WMI headers (<wbemidl.h>, <comutil.h>, wbemuuid.lib) out of HX_WINRT
$systemCpp = Join-Path $limeRoot "project\src\system\System.cpp"
if (Test-Path $systemCpp) {
    $sysText = [System.IO.File]::ReadAllText($systemCpp)
    if ($sysText.StartsWith("#ifdef HX_WINDOWS")) {
        $oldHeader = @"
#ifdef HX_WINDOWS
#define _WIN32_DCOM
#include <iostream>
#include <wbemidl.h>
#include <comutil.h>
#pragma comment(lib, "wbemuuid.lib")
#include <Windows.h>
#endif
"@
        $newHeader = @"
#if defined(HX_WINDOWS) && !defined(HX_WINRT)
#define _WIN32_DCOM
#include <iostream>
#include <wbemidl.h>
#include <comutil.h>
#pragma comment(lib, "wbemuuid.lib")
#include <Windows.h>
#elif defined(HX_WINRT)
#include <Windows.h>
#endif
"@
        $sysText = $sysText -replace "^#ifdef HX_WINDOWS[\s\S]*?#include <Windows\.h>\r?\n#endif", $newHeader
        [System.IO.File]::WriteAllText($systemCpp, $sysText, [System.Text.UTF8Encoding]::new($false))
        Write-Host "[Patched] $systemCpp -> guarded desktop WMI headers out of HX_WINRT"
    }
}

# 6. Patch Lime src/backend/sdl/SDLSystem.cpp:
#    - Guard <shlobj.h> on !HX_WINRT
#    - Use ApplicationData::Current->LocalFolder instead of restricted HomeGroup/DocumentsLibrary on Xbox
#    - Route FILE_HANDLE through SDL_RWops on HX_WINRT so packaged UWP assets load reliably on Xbox Series
$sdlSystemCpp = Join-Path $limeRoot "project\src\backend\sdl\SDLSystem.cpp"
if (Test-Path $sdlSystemCpp) {
    $sdlSysText = [System.IO.File]::ReadAllText($sdlSystemCpp)
    $sdlSysText = $sdlSysText.Replace("#include <shlobj.h>", "#ifndef HX_WINRT`r`n#include <shlobj.h>`r`n#endif")
    $sdlSysText = $sdlSysText.Replace("Windows::Storage::KnownFolders::HomeGroup", "Windows::Storage::ApplicationData::Current->LocalFolder")
    $sdlSysText = $sdlSysText.Replace("Windows::Storage::KnownFolders::DocumentsLibrary", "Windows::Storage::ApplicationData::Current->LocalFolder")
    $sdlSysText = $sdlSysText.Replace("#ifndef HX_WINDOWS", "#if !defined(HX_WINDOWS) || defined(HX_WINRT)")
    if (-not $sdlSysText.Contains("qpcInvFreqMs")) {
        $oldGetTimer = @"
	double System::GetTimer () {

		return SDL_GetTicks ();

	}
"@
        $newGetTimer = @"
	double System::GetTimer () {

		#ifdef HX_WINRT
		static Uint64 qpcStart = 0;
		static double qpcInvFreqMs = 0.0;
		if (qpcInvFreqMs == 0.0) {
			Uint64 freq = SDL_GetPerformanceFrequency ();
			if (freq == 0) freq = 1000;
			qpcInvFreqMs = 1000.0 / (double)freq;
			qpcStart = SDL_GetPerformanceCounter ();
		}
		return (double)(SDL_GetPerformanceCounter () - qpcStart) * qpcInvFreqMs;
		#else
		return SDL_GetTicks ();
		#endif

	}
"@
        $sdlSysText = [regex]::Replace($sdlSysText, 'double\s+System::GetTimer\s*\(\)\s*\{\s*return\s+SDL_GetTicks\s*\(\);\s*\}', $newGetTimer.Trim())
    }
    [System.IO.File]::WriteAllText($sdlSystemCpp, $sdlSysText, [System.Text.UTF8Encoding]::new($false))
    Write-Host "[Patched] $sdlSystemCpp -> Xbox LocalFolder & SDL_RWops asset I/O enabled for HX_WINRT"
}

# 6b. Patch Lime OpenGLBindings.cpp, OpenGLExtensions.h, and SDLWindow.cpp:
#     Fix fatal Xbox crash (0xC0000005 at RIP=0x0 calling glGetString(GL_VERSION)):
#     OpenGLBindings::Init() previously had '#ifdef HX_WINRT return true;' which exited BEFORE loading any GLES/EGL pointers!
$oglBindingsCpp = Join-Path $limeRoot "project\src\graphics\opengl\OpenGLBindings.cpp"
if (Test-Path $oglBindingsCpp) {
    $oglText = [System.IO.File]::ReadAllText($oglBindingsCpp)
    $buggyWinrtBlock = @"
			#ifdef HX_WINRT
			return true;
			#else
"@
    $fixedWinrtBlock = @"
			#ifdef HX_WINRT
			OpenGLBindings::eglHandle = (void*)LoadPackagedLibrary (L"libEGL.dll", 0);
			OpenGLBindings::handle = (void*)LoadPackagedLibrary (L"libGLESv2.dll", 0);

			if (!OpenGLBindings::eglHandle || !OpenGLBindings::handle) {

				result = false;
				return result;

			}
			#else
"@
    if ($oglText -match "#ifdef HX_WINRT\s+return true;\s+#else") {
        $oglText = [regex]::Replace($oglText, "#ifdef HX_WINRT\s+return true;\s+#else", $fixedWinrtBlock.Trim())
        [System.IO.File]::WriteAllText($oglBindingsCpp, $oglText, [System.Text.UTF8Encoding]::new($false))
        Write-Host "[Patched] $oglBindingsCpp -> LoadPackagedLibrary(libEGL/libGLESv2) and load all OpenGL ES pointers on HX_WINRT"
    }
}

$oglExtH = Join-Path $limeRoot "project\src\graphics\opengl\OpenGLExtensions.h"
if (Test-Path $oglExtH) {
    $extText = [System.IO.File]::ReadAllText($oglExtH)
    $oldOglExt = '*(void **)&lime::func = (void *)SDL_GL_GetProcAddress(#func);\'
    $newOglExt = "*(void **)&lime::func = (void *)SDL_GL_GetProcAddress(#func);\`r`n      if (!lime::func && lime::OpenGLBindings::handle) *(void **)&lime::func = (void *)GetProcAddress((HMODULE)lime::OpenGLBindings::handle, #func);\"
    if ($extText.Contains($oldOglExt) -and -not $extText.Contains("GetProcAddress((HMODULE)lime::OpenGLBindings::handle")) {
        $extText = $extText.Replace($oldOglExt, $newOglExt)
        [System.IO.File]::WriteAllText($oglExtH, $extText, [System.Text.UTF8Encoding]::new($false))
        Write-Host "[Patched] $oglExtH -> added direct libGLESv2.dll GetProcAddress fallback for OGL_EXT"
    }
}

$sdlWindowCpp = Join-Path $limeRoot "project\src\backend\sdl\SDLWindow.cpp"
if (Test-Path $sdlWindowCpp) {
    $winText = [System.IO.File]::ReadAllText($sdlWindowCpp)
    $winModified = $false
    if ($winText.Contains("#elif defined(IPHONE) || defined(APPLETV)") -and -not $winText.Contains("defined(APPLETV) || defined(HX_WINRT)")) {
        $winText = $winText.Replace("#elif defined(IPHONE) || defined(APPLETV)", "#elif defined(IPHONE) || defined(APPLETV) || defined(HX_WINRT)")
        $winModified = $true
        Write-Host "[Patched] $sdlWindowCpp -> query ANGLE defaultFramebuffer/defaultRenderbuffer on HX_WINRT"
    }
    if (-not $winText.Contains("WINRT_RecordFlipTicks")) {
        $oldInc = '#include "SDLWindow.h"'
        $newInc = @'
#include "SDLWindow.h"
#ifdef HX_WINRT
extern "C" void WINRT_RecordFlipTicks (unsigned long long dt);
#endif
'@
        if (-not $winText.Contains($oldInc)) {
            throw "[Patch Failed] Could not find #include `"SDLWindow.h`" in $sdlWindowCpp"
        }
        $winText = $winText.Replace($oldInc, $newInc.Trim())

        $oldFlipCall = 'SDL_GL_SwapWindow (sdlWindow);'
        $newFlipCall = @'
#ifdef HX_WINRT
			{
				unsigned long long _wf0 = (unsigned long long)SDL_GetPerformanceCounter ();
				SDL_GL_SwapWindow (sdlWindow);
				WINRT_RecordFlipTicks ((unsigned long long)SDL_GetPerformanceCounter () - _wf0);
			}
			#else
			SDL_GL_SwapWindow (sdlWindow);
			#endif
'@
        if (-not $winText.Contains($oldFlipCall)) {
            throw "[Patch Failed] Could not find SDL_GL_SwapWindow (sdlWindow); in $sdlWindowCpp"
        }
        $winText = $winText.Replace($oldFlipCall, $newFlipCall.Trim())
        $winModified = $true
        Write-Host "[Patched] $sdlWindowCpp -> record SDL_GL_SwapWindow flip duration on HX_WINRT"
    }
    if ($winModified) {
        [System.IO.File]::WriteAllText($sdlWindowCpp, $winText, [System.Text.UTF8Encoding]::new($false))
    }
}

# 6c. Patch Lime mojoal.c & OpenALBindings.cpp:
#     - Implement AL_SEC_OFFSET, AL_SAMPLE_OFFSET, and AL_BYTE_OFFSET (get & set)
#     - Fix mono -3 dB (0.7071f) vocal cut vs stereo instrumental (AL_NONE default + unattenuated distance==0)
#     - Replace broken SDL 2.0.12 SDL_AudioStream resampler with stateful continuous-phase 4-point Hermite
#       cubic resampler supporting AL_PITCH natively with zero chunk-boundary metallic/robotic distortion
#     - Open SDL audio with SDL_AUDIO_ALLOW_SAMPLES_CHANGE + soft-knee HDMI peak limiter above 0.90f
$mojoalC = Join-Path $limeRoot "project\lib\mojoal\mojoal.c"
if (Test-Path $mojoalC) {
    $mojoText = [System.IO.File]::ReadAllText($mojoalC)
    if (-not $mojoText.Contains("PSYCH_UWP_HERMITE_RESAMPLER")) {
        # 1) Add stateful resampler fields to SIMDALIGNEDSTRUCT ALsource
        $oldSourceTail = @"
    ALint queue_channels;
    ALsizei queue_frequency;
};
"@
        $newSourceTail = @"
    ALint queue_channels;
    ALsizei queue_frequency;
    double resample_pos;
    ALint resample_hist_valid;
    ALfloat resample_hist[4][2];
};
/* PSYCH_UWP_HERMITE_RESAMPLER */
"@
        $mojoText = [regex]::Replace($mojoText, 'ALint\s+queue_channels;\s*ALsizei\s+queue_frequency;\s*\};', $newSourceTail.Trim(), 1)

        # 2) Replace mix_source_buffer + gapless AL_STATIC looping in mix_source_buffer_queue
        $newMixSourceBuffer = @'
static inline float mojoal_fetch_hermite_sample(
    const float *data,
    const int in_frames,
    const int ch,
    const float *next_data,
    const int next_frames,
    const ALfloat hist[4][2],
    const int hist_valid,
    const int idx,
    const int c)
{
    if ((idx >= 0) && (idx < in_frames)) {
        return data[idx * ch + c];
    }
    if (idx < 0) {
        if (hist_valid > 0) {
            int h = 4 + idx;
            const int min_h = 4 - hist_valid;
            if (h < min_h) h = min_h;
            if (h > 3) h = 3;
            return hist[h][c];
        }
        return data[c];
    }
    if (next_data && (next_frames > 0)) {
        int nidx = idx - in_frames;
        if (nidx >= next_frames) nidx = next_frames - 1;
        return next_data[nidx * ch + c];
    }
    return data[(in_frames - 1) * ch + c];
}

static void mojoal_push_resample_history(ALsource *src, const float *data, const int in_frames, const int ch)
{
    int i, c;
    if (in_frames <= 0) return;
    if (in_frames >= 4) {
        const float *tail = data + (in_frames - 4) * ch;
        for (i = 0; i < 4; ++i) {
            for (c = 0; c < ch; ++c) {
                src->resample_hist[i][c] = tail[i * ch + c];
            }
            if (ch == 1) src->resample_hist[i][1] = src->resample_hist[i][0];
        }
        src->resample_hist_valid = 4;
    } else {
        const int keep = 4 - in_frames;
        for (i = 0; i < keep; ++i) {
            src->resample_hist[i][0] = src->resample_hist[i + in_frames][0];
            src->resample_hist[i][1] = src->resample_hist[i + in_frames][1];
        }
        for (i = 0; i < in_frames; ++i) {
            for (c = 0; c < ch; ++c) {
                src->resample_hist[keep + i][c] = data[i * ch + c];
            }
            if (ch == 1) src->resample_hist[keep + i][1] = src->resample_hist[keep + i][0];
        }
        src->resample_hist_valid += in_frames;
        if (src->resample_hist_valid > 4) src->resample_hist_valid = 4;
    }
}

static ALboolean mix_source_buffer(ALCcontext *ctx, ALsource *src, BufferQueueItem *queue, float **stream, int *len)
{
    const ALbuffer *buffer = queue ? queue->buffer : NULL;
    ALboolean processed = AL_TRUE;

    if (buffer && buffer->data && (buffer->len > 0) && (buffer->channels >= 1) && (buffer->channels <= 2) && (buffer->frequency > 0)) {
        const int ch = buffer->channels;
        const int bufferframesize = ch * (int) sizeof (float);
        const int in_frames = buffer->len / bufferframesize;
        const int deviceframesize = ctx->device->framesize;
        const int framesneeded = *len / deviceframesize;
        const double pitch = ((src->pitch > 0.05f) && (src->pitch < 16.0f)) ? (double) src->pitch : 1.0;
        const double step = ((double) buffer->frequency * pitch) / (double) ctx->device->frequency;

        if (in_frames <= 0) {
            src->offset = 0;
            return AL_TRUE;
        }

        if ((SDL_fabs(step - 1.0) < 0.000001) && (src->resample_hist_valid == 0) && (src->resample_pos == 0.0)) {
            if (src->offset >= buffer->len) {
                src->offset = 0;
            }
            {
                const float *data = buffer->data + (src->offset / sizeof (float));
                const int framesavail = (buffer->len - src->offset) / bufferframesize;
                const int mixframes = SDL_min(framesneeded, framesavail);
                if (mixframes > 0) {
                    mix_buffer(buffer, src->panning, data, *stream, mixframes);
                    src->offset += mixframes * bufferframesize;
                    *len -= mixframes * deviceframesize;
                    *stream += mixframes * ctx->device->channels;
                }
            }
            processed = (src->offset >= buffer->len);
            if (processed) {
                src->offset = 0;
            }
        } else {
            double pos = src->resample_pos;
            int remaining_out = framesneeded;
            const ALbuffer *next_buf = NULL;
            const float *next_data = NULL;
            int next_frames = 0;
            SIMDALIGNEDSTRUCT { float samples[256]; } aligned_mix;

            if ((src->offset > 0) && (((int) pos) != (int) (src->offset / bufferframesize))) {
                pos = (double) (src->offset / bufferframesize);
                src->resample_hist_valid = 0;
            }
            if (pos < 0.0) {
                pos = 0.0;
            }

            if (queue && queue->next && ((BufferQueueItem *) queue->next)->buffer) {
                const ALbuffer *cand = ((BufferQueueItem *) queue->next)->buffer;
                if (cand->data && (cand->len >= bufferframesize) && (cand->channels == ch)) {
                    next_buf = cand;
                }
            } else if (src->looping && (src->type == AL_STATIC)) {
                next_buf = buffer;
            }
            if (next_buf) {
                next_data = next_buf->data;
                next_frames = next_buf->len / bufferframesize;
            }

            while ((remaining_out > 0) && (pos < (double) in_frames)) {
                const int chunk_cap = SDL_min(remaining_out, 128);
                int out_count = 0;
                float *dst = aligned_mix.samples;

                if (ch == 2) {
                    while ((out_count < chunk_cap) && (pos < (double) in_frames)) {
                        const int i1 = (int) pos;
                        const float t = (float) (pos - (double) i1);
                        float y0L, y1L, y2L, y3L, y0R, y1R, y2R, y3R;
                        if ((i1 >= 1) && ((i1 + 2) < in_frames)) {
                            const float *p = buffer->data + ((i1 - 1) * 2);
                            y0L = p[0]; y0R = p[1];
                            y1L = p[2]; y1R = p[3];
                            y2L = p[4]; y2R = p[5];
                            y3L = p[6]; y3R = p[7];
                        } else {
                            y0L = mojoal_fetch_hermite_sample(buffer->data, in_frames, 2, next_data, next_frames, src->resample_hist, src->resample_hist_valid, i1 - 1, 0);
                            y0R = mojoal_fetch_hermite_sample(buffer->data, in_frames, 2, next_data, next_frames, src->resample_hist, src->resample_hist_valid, i1 - 1, 1);
                            y1L = mojoal_fetch_hermite_sample(buffer->data, in_frames, 2, next_data, next_frames, src->resample_hist, src->resample_hist_valid, i1,     0);
                            y1R = mojoal_fetch_hermite_sample(buffer->data, in_frames, 2, next_data, next_frames, src->resample_hist, src->resample_hist_valid, i1,     1);
                            y2L = mojoal_fetch_hermite_sample(buffer->data, in_frames, 2, next_data, next_frames, src->resample_hist, src->resample_hist_valid, i1 + 1, 0);
                            y2R = mojoal_fetch_hermite_sample(buffer->data, in_frames, 2, next_data, next_frames, src->resample_hist, src->resample_hist_valid, i1 + 1, 1);
                            y3L = mojoal_fetch_hermite_sample(buffer->data, in_frames, 2, next_data, next_frames, src->resample_hist, src->resample_hist_valid, i1 + 2, 0);
                            y3R = mojoal_fetch_hermite_sample(buffer->data, in_frames, 2, next_data, next_frames, src->resample_hist, src->resample_hist_valid, i1 + 2, 1);
                        }
                        {
                            const float c1L = 0.5f * (y2L - y0L);
                            const float c2L = y0L - 2.5f * y1L + 2.0f * y2L - 0.5f * y3L;
                            const float c3L = 0.5f * (y3L - y0L) + 1.5f * (y1L - y2L);
                            const float c1R = 0.5f * (y2R - y0R);
                            const float c2R = y0R - 2.5f * y1R + 2.0f * y2R - 0.5f * y3R;
                            const float c3R = 0.5f * (y3R - y0R) + 1.5f * (y1R - y2R);
                            dst[0] = ((c3L * t + c2L) * t + c1L) * t + y1L;
                            dst[1] = ((c3R * t + c2R) * t + c1R) * t + y1R;
                        }
                        dst += 2;
                        pos += step;
                        out_count++;
                    }
                } else {
                    while ((out_count < chunk_cap) && (pos < (double) in_frames)) {
                        const int i1 = (int) pos;
                        const float t = (float) (pos - (double) i1);
                        float y0, y1, y2, y3;
                        if ((i1 >= 1) && ((i1 + 2) < in_frames)) {
                            const float *p = buffer->data + (i1 - 1);
                            y0 = p[0]; y1 = p[1]; y2 = p[2]; y3 = p[3];
                        } else {
                            y0 = mojoal_fetch_hermite_sample(buffer->data, in_frames, 1, next_data, next_frames, src->resample_hist, src->resample_hist_valid, i1 - 1, 0);
                            y1 = mojoal_fetch_hermite_sample(buffer->data, in_frames, 1, next_data, next_frames, src->resample_hist, src->resample_hist_valid, i1,     0);
                            y2 = mojoal_fetch_hermite_sample(buffer->data, in_frames, 1, next_data, next_frames, src->resample_hist, src->resample_hist_valid, i1 + 1, 0);
                            y3 = mojoal_fetch_hermite_sample(buffer->data, in_frames, 1, next_data, next_frames, src->resample_hist, src->resample_hist_valid, i1 + 2, 0);
                        }
                        {
                            const float c1 = 0.5f * (y2 - y0);
                            const float c2 = y0 - 2.5f * y1 + 2.0f * y2 - 0.5f * y3;
                            const float c3 = 0.5f * (y3 - y0) + 1.5f * (y1 - y2);
                            *dst++ = ((c3 * t + c2) * t + c1) * t + y1;
                        }
                        pos += step;
                        out_count++;
                    }
                }

                if (out_count > 0) {
                    mix_buffer(buffer, src->panning, aligned_mix.samples, *stream, out_count);
                    *len -= out_count * deviceframesize;
                    *stream += out_count * ctx->device->channels;
                    remaining_out -= out_count;
                }
            }

            if (pos >= (double) in_frames) {
                mojoal_push_resample_history(src, buffer->data, in_frames, ch);
                src->resample_pos = pos - (double) in_frames;
                src->offset = 0;
                processed = AL_TRUE;
            } else {
                src->resample_pos = pos;
                src->offset = ((ALsizei) ((int) pos)) * bufferframesize;
                processed = AL_FALSE;
            }
        }
    }

    return processed;
}
'@
        $mixBufPattern = 'static ALboolean mix_source_buffer\(ALCcontext \*ctx, ALsource \*src, BufferQueueItem \*queue, float \*\*stream, int \*len\)[\s\S]*?return processed;\s*\}'
        if ($mojoText -notmatch $mixBufPattern) {
            throw "Could not locate mix_source_buffer in $mojoalC"
        }
        $mojoText = [regex]::Replace($mojoText, $mixBufPattern, $newMixSourceBuffer.Trim(), 1)

        # Gapless AL_STATIC looping inside mix_source_buffer_queue
        $oldLoopBlock = @"
        if (queue == NULL) {  /* nothing else to play? */
            if (src->looping) {
                FIXME("looping is supposed to move to AL_INITIAL then immediately to AL_PLAYING, but I'm not sure what side effect this is meant to trigger");
                if (src->type == AL_STREAMING) {
                    FIXME("what does looping do with the AL_STREAMING state?");
                }
            } else {
                src->state = AL_STOPPED;
                keep = ALC_FALSE;
            }
            break;  /* nothing else to mix here, so stop. */
        }
"@
        $newLoopBlock = @"
        if (queue == NULL) {  /* nothing else to play? */
            if (src->looping) {
                if ((src->type == AL_STATIC) && (src->buffer != NULL) && (item != NULL)) {
                    item->buffer = src->buffer;
                    item->next = NULL;
                    queue = item;
                    continue;
                }
            } else {
                src->state = AL_STOPPED;
                keep = ALC_FALSE;
            }
            break;  /* nothing else to mix here, so stop. */
        }
"@
        $mojoText = [regex]::Replace($mojoText, 'if \(queue == NULL\) \{\s*/\* nothing else to play\? \*/[\s\S]*?break;\s*/\* nothing else to mix here, so stop\. \*/\s*\}', $newLoopBlock.Trim(), 1)

        # 3) Fix mono -3 dB panning cut in calculate_channel_gains & alcCreateContext
        $oldDistAnchor = '/* AL SPEC: ""1. Distance attenuation is calculated first'
        $newDistGuard = @"
    /* Centered / unpositioned mono sources (0,0,0) must play at full 0 dB gain (1.0f) just like stereo Inst.ogg! */
    if (distance <= 0.00001f) {
        gain = SDL_min(SDL_max(src->gain, src->min_gain), src->max_gain) * ctx->listener.gain;
        gains[0] = gains[1] = gain;
        return;
    }

    /* AL SPEC: ""1. Distance attenuation is calculated first
"@
        $mojoText = $mojoText.Replace($oldDistAnchor, $newDistGuard.Trim())
        $mojoText = $mojoText.Replace("retval->distance_model = AL_INVERSE_DISTANCE_CLAMPED;", "retval->distance_model = AL_NONE;")

        # 4) Open SDL audio with SDL_AUDIO_ALLOW_SAMPLES_CHANGE + soft-knee peak limiter in playback_device_callback
        $oldOpenAudio = @"
        device->sdldevice = SDL_OpenAudioDevice(devicename, 0, &desired, NULL, 0);
        if (!device->sdldevice) {
            SDL_free(retval->attributes);
            free_simd_aligned(retval);
            FIXME("What error do you set for this?");
            return NULL;
        }
        device->channels = 2;
        device->frequency = freq;
"@
        $newOpenAudio = @"
        {
            SDL_AudioSpec obtained;
            SDL_zero(obtained);
            device->sdldevice = SDL_OpenAudioDevice(devicename, 0, &desired, &obtained, SDL_AUDIO_ALLOW_SAMPLES_CHANGE);
            if (!device->sdldevice) {
                device->sdldevice = SDL_OpenAudioDevice(devicename, 0, &desired, NULL, 0);
            }
            if (!device->sdldevice) {
                SDL_free(retval->attributes);
                free_simd_aligned(retval);
                return NULL;
            }
            device->channels = 2;
            device->frequency = (obtained.freq > 0) ? obtained.freq : freq;
        }
"@
        $mojoText = [regex]::Replace($mojoText, 'device->sdldevice = SDL_OpenAudioDevice\(devicename, 0, &desired, NULL, 0\);[\s\S]*?device->channels = 2;\s*device->frequency = freq;', $newOpenAudio.Trim(), 1)

        $oldCallbackEnd = @"
            if (device->connected) {
                mix_context(ctx, (float *) stream, len);
            } else {
                mix_disconnected_context(ctx);
            }
        }
    }
}
"@
        $newCallbackEnd = @"
            if (device->connected) {
                mix_context(ctx, (float *) stream, len);
            } else {
                mix_disconnected_context(ctx);
            }
        }
    }

    /* Transparent soft-knee studio limiter above +/-0.90f so summed Inst + Voices + SFX never hard-clips HDMI */
    if (device->connected && (len >= (int) sizeof (float))) {
        float *fstream = (float *) stream;
        const int total_samples = len / (int) sizeof (float);
        int s;
        for (s = 0; s < total_samples; ++s) {
            const float x = fstream[s];
            if (x > 0.90f) {
                const float ex = x - 0.90f;
                fstream[s] = 0.90f + (0.10f * (ex / (0.10f + ex)));
            } else if (x < -0.90f) {
                const float ex = -x - 0.90f;
                fstream[s] = -(0.90f + (0.10f * (ex / (0.10f + ex))));
            }
        }
    }
}
"@
        $mojoText = [regex]::Replace($mojoText, 'if \(device->connected\) \{\s*mix_context\(ctx, \(float \*\) stream, len\);\s*\} else \{\s*mix_disconnected_context\(ctx\);\s*\}\s*\}\s*\}\s*\}', $newCallbackEnd.Trim(), 1)

        # 5) Disable SDL_NewAudioStream creation in set_source_static_buffer & alSourceQueueBuffers and init resampler fields
        $mojoText = $mojoText.Replace("if (buffer && (ctx->device->frequency != buffer->frequency)) {", "if (0 && buffer && (ctx->device->frequency != buffer->frequency)) {")
        $mojoText = $mojoText.Replace("if (ctx->device->frequency != queue_frequency) {", "if (0 && (ctx->device->frequency != queue_frequency)) {")

        $mojoText = $mojoText.Replace(
            "src->queue_channels = 0;`r`n        src->queue_frequency = 0;",
            "src->queue_channels = 0;`r`n        src->queue_frequency = 0;`r`n        src->offset = 0;`r`n        src->offset_latched = AL_FALSE;`r`n        src->resample_pos = 0.0;`r`n        src->resample_hist_valid = 0;`r`n        SDL_zero(src->resample_hist);"
        )
        $mojoText = $mojoText.Replace(
            "src->queue_channels = 0;`n        src->queue_frequency = 0;",
            "src->queue_channels = 0;`n        src->queue_frequency = 0;`n        src->offset = 0;`n        src->offset_latched = AL_FALSE;`n        src->resample_pos = 0.0;`n        src->resample_hist_valid = 0;`n        SDL_zero(src->resample_hist);"
        )

        $mojoText = $mojoText.Replace(
            "src->queue_frequency = 0;`r`n`r`n            source_release_buffer_queue(ctx, src);",
            "src->queue_frequency = 0;`r`n            src->resample_pos = 0.0;`r`n            src->resample_hist_valid = 0;`r`n`r`n            source_release_buffer_queue(ctx, src);"
        )
        $mojoText = $mojoText.Replace(
            "src->queue_frequency = 0;`n`n            source_release_buffer_queue(ctx, src);",
            "src->queue_frequency = 0;`n            src->resample_pos = 0.0;`n            src->resample_hist_valid = 0;`n`n            source_release_buffer_queue(ctx, src);"
        )

        $mojoText = $mojoText.Replace(
            "src->queue_frequency = queue_frequency;`r`n        src->stream = stream;",
            "src->queue_frequency = queue_frequency;`r`n        src->stream = stream;`r`n        src->resample_pos = 0.0;`r`n        src->resample_hist_valid = 0;"
        )
        $mojoText = $mojoText.Replace(
            "src->queue_frequency = queue_frequency;`n        src->stream = stream;",
            "src->queue_frequency = queue_frequency;`n        src->stream = stream;`n        src->resample_pos = 0.0;`n        src->resample_hist_valid = 0;"
        )

        $mojoText = $mojoText.Replace(
            "} else if (src->state != AL_PAUSED) {`r`n            src->offset = 0;",
            "} else if (src->state != AL_PAUSED) {`r`n            src->offset = 0;`r`n            src->resample_pos = 0.0;`r`n            src->resample_hist_valid = 0;"
        )
        $mojoText = $mojoText.Replace(
            "} else if (src->state != AL_PAUSED) {`n            src->offset = 0;",
            "} else if (src->state != AL_PAUSED) {`n            src->offset = 0;`n            src->resample_pos = 0.0;`n            src->resample_hist_valid = 0;"
        )

        # 6) Exact sub-sample AL_SEC_OFFSET / AL_SAMPLE_OFFSET / AL_BYTE_OFFSET helpers
        $offsetHelpers = @'
static void mojoal_set_source_offset(ALCcontext *ctx, ALsource *src, ALenum param, double val)
{
    if (val < 0.0) {
        set_al_error(ctx, AL_INVALID_VALUE);
        return;
    }

    SDL_AtomicLock(&src->lock);
    if ((src->type == AL_STATIC) && (src->buffer != NULL)) {
        const ALbuffer *buf = src->buffer;
        if ((buf->channels > 0) && (buf->frequency > 0) && (buf->len > 0)) {
            const int int_fs = buf->channels * (int) sizeof (float);
            const int in_frames = buf->len / int_fs;
            const int caller_bps = (buf->bits > 0) ? (buf->bits / 8) : (int) sizeof (float);
            const int caller_fs = buf->channels * caller_bps;
            double exact_frame = 0.0;
            ALint frame = 0;
            ALsizei byte_off = 0;

            if (param == AL_SEC_OFFSET) {
                exact_frame = val * (double) buf->frequency;
            } else if (param == AL_SAMPLE_OFFSET) {
                exact_frame = val;
            } else if (param == AL_BYTE_OFFSET) {
                exact_frame = (caller_fs > 0) ? (val / (double) caller_fs) : 0.0;
            }

            if (exact_frame < 0.0) exact_frame = 0.0;
            if ((in_frames > 0) && (exact_frame >= (double) in_frames)) {
                exact_frame = (double) (in_frames - 1);
            }
            frame = (ALint) exact_frame;
            byte_off = (ALsizei) (frame * int_fs);

            if (src->stream) {
                SDL_AudioStreamClear(src->stream);
            }
            src->offset = byte_off;
            src->resample_pos = exact_frame;
            src->resample_hist_valid = 0;
            if ((src->state != AL_PLAYING) && (src->state != AL_PAUSED)) {
                src->offset_latched = AL_TRUE;
            }
        }
    } else if (src->type == AL_STREAMING) {
        if ((val == 0.0) && (src->state != AL_PLAYING)) {
            src->offset = 0;
            src->resample_pos = 0.0;
            src->resample_hist_valid = 0;
            if (src->stream) {
                SDL_AudioStreamClear(src->stream);
            }
        }
    }
    SDL_AtomicUnlock(&src->lock);
}

static void mojoal_get_source_offset(ALCcontext *ctx, ALsource *src, ALenum param, ALfloat *out_f, ALint *out_i)
{
    double sec_off = 0.0;
    ALint sample_off = 0;
    ALint byte_off = 0;

    SDL_AtomicLock(&src->lock);
    if ((src->state == AL_PLAYING) || (src->state == AL_PAUSED) || ((src->state == AL_INITIAL) && src->offset_latched)) {
        if ((src->type == AL_STATIC) && (src->buffer != NULL)) {
            const ALbuffer *buf = src->buffer;
            if ((buf->channels > 0) && (buf->frequency > 0) && (buf->len > 0)) {
                const int int_fs = buf->channels * (int) sizeof (float);
                const int in_frames = buf->len / int_fs;
                const int caller_bps = (buf->bits > 0) ? (buf->bits / 8) : (int) sizeof (float);
                double cur_frames = (src->resample_pos > 0.0) ? src->resample_pos : ((double) src->offset / (double) int_fs);
                if (cur_frames < 0.0) cur_frames = 0.0;
                if (cur_frames > (double) in_frames) cur_frames = (double) in_frames;

                sample_off = (ALint) cur_frames;
                byte_off = sample_off * buf->channels * caller_bps;
                sec_off = cur_frames / (double) buf->frequency;
            }
        } else if ((src->type == AL_STREAMING) && (src->queue_channels > 0) && (src->queue_frequency > 0)) {
            const int int_fs = src->queue_channels * (int) sizeof (float);
            int caller_bps = 2;
            Sint64 processed_frames = 0;
            double cur_buf_frames = 0.0;
            double total_frames = 0.0;
            BufferQueueItem *item;

            obtain_newly_queued_buffers(&src->buffer_queue);
            SDL_AtomicLock(&src->buffer_queue_lock);
            obtain_newly_queued_buffers(&src->buffer_queue_processed);
            for (item = src->buffer_queue_processed.head; item != NULL; item = (BufferQueueItem *) item->next) {
                if (item->buffer) {
                    processed_frames += (Sint64) (item->buffer->len / int_fs);
                    if (item->buffer->bits > 0) {
                        caller_bps = item->buffer->bits / 8;
                    }
                }
            }
            SDL_AtomicUnlock(&src->buffer_queue_lock);

            if (src->buffer_queue.head && src->buffer_queue.head->buffer && (src->buffer_queue.head->buffer->bits > 0)) {
                caller_bps = src->buffer_queue.head->buffer->bits / 8;
            }

            cur_buf_frames = (src->resample_pos > 0.0) ? src->resample_pos : ((double) src->offset / (double) int_fs);
            total_frames = (double) processed_frames + cur_buf_frames;
            if (total_frames < 0.0) total_frames = 0.0;

            sample_off = (ALint) total_frames;
            byte_off = sample_off * src->queue_channels * caller_bps;
            sec_off = total_frames / (double) src->queue_frequency;
        }
    }
    SDL_AtomicUnlock(&src->lock);

    if (out_f) {
        if (param == AL_SEC_OFFSET) *out_f = (ALfloat) sec_off;
        else if (param == AL_SAMPLE_OFFSET) *out_f = (ALfloat) sample_off;
        else *out_f = (ALfloat) byte_off;
    }
    if (out_i) {
        if (param == AL_SEC_OFFSET) *out_i = (ALint) sec_off;
        else if (param == AL_SAMPLE_OFFSET) *out_i = sample_off;
        else *out_i = byte_off;
    }
}

void alSourcefv(ALuint name, ALenum param, const ALfloat *values)
'@
        $mojoText = $mojoText.Replace("void alSourcefv(ALuint name, ALenum param, const ALfloat *values)", $offsetHelpers.Trim())

        $reSetOffsets = '(void alSource[fi]v\([\s\S]*?case AL_SEC_OFFSET:\s*case AL_SAMPLE_OFFSET:\s*case AL_BYTE_OFFSET:\s*)FIXME\("offsets"\);\s*break;'
        $mojoText = [regex]::Replace($mojoText, $reSetOffsets, '$1mojoal_set_source_offset(ctx, src, param, (double) *values); return;')

        $reGetFloatOffsets = '(void alGetSourcefv\([\s\S]*?case AL_SEC_OFFSET:\s*case AL_SAMPLE_OFFSET:\s*case AL_BYTE_OFFSET:\s*)FIXME\("offsets"\);\s*break;'
        $mojoText = [regex]::Replace($mojoText, $reGetFloatOffsets, '$1mojoal_get_source_offset(ctx, src, param, values, NULL); return;')

        $reGetIntOffsets = '(void alGetSourceiv\([\s\S]*?case AL_SEC_OFFSET:\s*case AL_SAMPLE_OFFSET:\s*case AL_BYTE_OFFSET:\s*)FIXME\("offsets"\);\s*break;[^\r\n]*'
        $mojoText = [regex]::Replace($mojoText, $reGetIntOffsets, '$1mojoal_get_source_offset(ctx, src, param, NULL, values); return;')

        $mojoText = $mojoText.Replace(
            "source_mark_all_buffers_processed(src);`n            src->state = AL_STOPPED;",
            "source_mark_all_buffers_processed(src);`n            src->state = AL_STOPPED;`n            src->offset = 0;`n            src->offset_latched = AL_FALSE;`n            src->resample_pos = 0.0;`n            src->resample_hist_valid = 0;`n            if (src->stream) { SDL_AudioStreamClear(src->stream); }"
        )
        $mojoText = $mojoText.Replace(
            "source_mark_all_buffers_processed(src);`r`n            src->state = AL_STOPPED;",
            "source_mark_all_buffers_processed(src);`r`n            src->state = AL_STOPPED;`r`n            src->offset = 0;`r`n            src->offset_latched = AL_FALSE;`r`n            src->resample_pos = 0.0;`r`n            src->resample_hist_valid = 0;`r`n            if (src->stream) { SDL_AudioStreamClear(src->stream); }"
        )
        $mojoText = $mojoText.Replace(
            "src->state = AL_INITIAL;`n        src->offset = 0;",
            "src->state = AL_INITIAL;`n        src->offset = 0;`n        src->offset_latched = AL_FALSE;`n        src->resample_pos = 0.0;`n        src->resample_hist_valid = 0;`n        if (src->stream) { SDL_AudioStreamClear(src->stream); }"
        )
        $mojoText = $mojoText.Replace(
            "src->state = AL_INITIAL;`r`n        src->offset = 0;",
            "src->state = AL_INITIAL;`r`n        src->offset = 0;`r`n        src->offset_latched = AL_FALSE;`r`n        src->resample_pos = 0.0;`r`n        src->resample_hist_valid = 0;`r`n        if (src->stream) { SDL_AudioStreamClear(src->stream); }"
        )

        [System.IO.File]::WriteAllText($mojoalC, $mojoText, [System.Text.UTF8Encoding]::new($false))
        Write-Host "[Patched] $mojoalC -> 4-point Hermite cubic resampler + AL_PITCH + 0 dB mono vocal balance + soft-knee limiter + AL offsets"
    }
}

$oalBindingsCpp = Join-Path $limeRoot "project\src\media\openal\OpenALBindings.cpp"
if (Test-Path $oalBindingsCpp) {
    $oalText = [System.IO.File]::ReadAllText($oalBindingsCpp)
    $oalText = $oalText.Replace("ALfloat data;", "ALfloat data = 0.0f;")
    $oalText = $oalText.Replace("ALint data;", "ALint data = 0;")
    [System.IO.File]::WriteAllText($oalBindingsCpp, $oalText, [System.Text.UTF8Encoding]::new($false))
    Write-Host "[Patched] $oalBindingsCpp -> zero-initialized stack return variables in lime_al_get_sourcef/i"
}

# 6d. Patch SDL_winrtapp_direct3d.cpp & SDL_winrtvideo.cpp:
#     - Always mark BackRequestedEventArgs->Handled = true so pressing Xbox controller 'B' button
#       navigates back inside Psych Engine menus instead of suspending/minimizing to the Xbox Dashboard!
#     - Switch Xbox Series X|S HDMI output cleanly between 60Hz and 120Hz (HdmiDisplayHdrOption::None first,
#       falling back to 1-arg RequestSetCurrentDisplayModeAsync only if needed) on actual framerate changes
#       instead of forcing 120Hz unconditionally at startup, so the TV notifies on 60<->120 transitions.
$sdlWinrtAppCpp = Join-Path $limeRoot "project\lib\sdl\src\core\winrt\SDL_winrtapp_direct3d.cpp"
if (Test-Path $sdlWinrtAppCpp) {
    $appText = [System.IO.File]::ReadAllText($sdlWinrtAppCpp)
    if ($appText.Contains("PSYCH_UWP_HDMI_120HZ") -and -not $appText.Contains("PSYCH_UWP_HDMI_120HZ_V7")) {
        if (Test-Path (Join-Path $limeRoot ".git")) {
            & git -C $limeRoot checkout -- "project/lib/sdl/src/core/winrt/SDL_winrtapp_direct3d.cpp"
            Write-Host "[Reset] Restored clean SDL_winrtapp_direct3d.cpp from git before applying V7 patch"
            $appText = [System.IO.File]::ReadAllText($sdlWinrtAppCpp)
        }
    }
    $appModified = $false

    $oldBackCheck = 'if (SDL_GetHintBoolean(SDL_HINT_WINRT_HANDLE_BACK_BUTTON, SDL_FALSE)) {'
    $newBackCheck = 'if (SDL_TRUE) {'
    if ($appText.Contains($oldBackCheck)) {
        $appText = $appText.Replace($oldBackCheck, $newBackCheck)
        $appModified = $true
    }

    $oldAcBack = @"
    SDL_SendKeyboardKey(SDL_PRESSED, SDL_SCANCODE_AC_BACK);
    SDL_SendKeyboardKey(SDL_RELEASED, SDL_SCANCODE_AC_BACK);
"@
    $newAcBack = @"
    bool hasWgiGamepad = false;
    try {
        auto pads = Windows::Gaming::Input::Gamepad::Gamepads;
        hasWgiGamepad = (pads != nullptr && pads->Size > 0);
    } catch (...) {}
    if (!hasWgiGamepad) {
        SDL_SendKeyboardKey(SDL_PRESSED, SDL_SCANCODE_AC_BACK);
        SDL_SendKeyboardKey(SDL_RELEASED, SDL_SCANCODE_AC_BACK);
    }
"@
    if ($appText -match 'SDL_SendKeyboardKey\(SDL_PRESSED,\s*SDL_SCANCODE_AC_BACK\);' -and -not $appText.Contains("hasWgiGamepad")) {
        $appText = [regex]::Replace(
            $appText,
            'SDL_SendKeyboardKey\(SDL_PRESSED,\s*SDL_SCANCODE_AC_BACK\);\s*SDL_SendKeyboardKey\(SDL_RELEASED,\s*SDL_SCANCODE_AC_BACK\);',
            $newAcBack.Trim()
        )
        $appModified = $true
    }

    if (-not $appText.Contains("PSYCH_UWP_HDMI_120HZ_V7")) {
        $appText = $appText.Replace(
            "            if (SDL_GetKeyboardFocus() != window) {`r`n                SDL_SetKeyboardFocus(window);`r`n            }",
            "            if (SDL_GetKeyboardFocus() != window) {`r`n                SDL_SetKeyboardFocus(window);`r`n            }`r`n            SDL_SendWindowEvent(window, SDL_WINDOWEVENT_FOCUS_GAINED, 0, 0);`r`n#if NTDDI_VERSION >= NTDDI_WIN10`r`n            WINRT_OnWindowActiveState(1, (int)args->WindowActivationState);`r`n#endif"
        )
        $appText = $appText.Replace(
            "            if (SDL_GetKeyboardFocus() != window) {`n                SDL_SetKeyboardFocus(window);`n            }",
            "            if (SDL_GetKeyboardFocus() != window) {`n                SDL_SetKeyboardFocus(window);`n            }`n            SDL_SendWindowEvent(window, SDL_WINDOWEVENT_FOCUS_GAINED, 0, 0);`n#if NTDDI_VERSION >= NTDDI_WIN10`n            WINRT_OnWindowActiveState(1, (int)args->WindowActivationState);`n#endif"
        )
        $appText = $appText.Replace(
            "            if (SDL_GetKeyboardFocus() == window) {`r`n                SDL_SetKeyboardFocus(NULL);`r`n            }",
            "            if (SDL_GetKeyboardFocus() == window) {`r`n                SDL_SetKeyboardFocus(NULL);`r`n            }`r`n            SDL_SendWindowEvent(window, SDL_WINDOWEVENT_FOCUS_LOST, 0, 0);`r`n#if NTDDI_VERSION >= NTDDI_WIN10`r`n            WINRT_OnWindowActiveState(0, (int)args->WindowActivationState);`r`n#endif"
        )
        $appText = $appText.Replace(
            "            if (SDL_GetKeyboardFocus() == window) {`n                SDL_SetKeyboardFocus(NULL);`n            }",
            "            if (SDL_GetKeyboardFocus() == window) {`n                SDL_SetKeyboardFocus(NULL);`n            }`n            SDL_SendWindowEvent(window, SDL_WINDOWEVENT_FOCUS_LOST, 0, 0);`n#if NTDDI_VERSION >= NTDDI_WIN10`n            WINRT_OnWindowActiveState(0, (int)args->WindowActivationState);`n#endif"
        )

        $visHookOld = 'm_windowVisible = args->Visible;'
        $visHookNew = @'
m_windowVisible = args->Visible;
#if NTDDI_VERSION >= NTDDI_WIN10
    WINRT_OnVisibilityState(args->Visible ? 1 : 0);
#endif
'@
        if (-not $appText.Contains($visHookOld)) {
            throw "[Patch Failed] Could not find m_windowVisible hook in $sdlWinrtAppCpp"
        }
        $appText = $appText.Replace($visHookOld, $visHookNew.Trim())

        $hdmi120V6Run = @'
/* PSYCH_UWP_HDMI_120HZ_V7 */
#include <cstdio>
#include <cstdarg>
#include <cstring>
#if NTDDI_VERSION >= NTDDI_WIN10
#include <fileapifromapp.h>
#include <dxgi1_2.h>
#include <dxgi1_5.h>
#pragma comment(lib, "dxgi.lib")
#endif

extern "C" {
volatile int WINRT_ActiveRefreshRateHz = 60;
volatile int WINRT_TargetRefreshRateHz = 60;
volatile int WINRT_ConfirmedHdmiHz = 0;
}

#if NTDDI_VERSION >= NTDDI_WIN10
static INIT_ONCE g_fpsLogOnce = INIT_ONCE_STATIC_INIT;
static CRITICAL_SECTION g_fpsLogLock;
static ULONGLONG g_fpsLogStartTick = 0;
static ULONGLONG g_fpsLogPathTick = 0;
static std::wstring g_fpsLogPath;
static std::wstring g_fpsLogTruncatedPath;
static DWORD g_fpsLogBytes = 0;
static const DWORD WINRT_FPS_LOG_MAX_BYTES = 262144;

static BOOL CALLBACK WINRT_InitFpsLogCb(PINIT_ONCE, PVOID, PVOID*)
{
    InitializeCriticalSection(&g_fpsLogLock);
    g_fpsLogStartTick = GetTickCount64();
    return TRUE;
}

static std::wstring WINRT_ResolveFpsLogPath()
{
    const ULONGLONG now = GetTickCount64();
    if (!g_fpsLogPath.empty() && (now - g_fpsLogPathTick) < 15000ULL) {
        return g_fpsLogPath;
    }
    g_fpsLogPathTick = now;

    const wchar_t driveOrder[] = L"DEFGHIJKMNOPQRSUVWYZ";
    for (size_t i = 0; driveOrder[i] != 0; ++i) {
        std::wstring xboxDir = std::wstring(1, driveOrder[i]) + L":\\xbox";
        WIN32_FILE_ATTRIBUTE_DATA fad = {};
        if (GetFileAttributesExFromAppW(xboxDir.c_str(), GetFileExInfoStandard, &fad) &&
            (fad.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
            g_fpsLogPath = xboxDir + L"\\xbox_fps_debug.log";
            return g_fpsLogPath;
        }
        if (GetFileAttributesExW(xboxDir.c_str(), GetFileExInfoStandard, &fad) &&
            (fad.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
            g_fpsLogPath = xboxDir + L"\\xbox_fps_debug.log";
            return g_fpsLogPath;
        }
    }

    try {
        auto localFolder = Windows::Storage::ApplicationData::Current->LocalFolder;
        if (localFolder != nullptr && localFolder->Path != nullptr) {
            std::wstring lp = localFolder->Path->Data();
            while (lp.size() > 3 && lp.back() == L'\\') lp.pop_back();
            g_fpsLogPath = lp + L"\\xbox_fps_debug.log";
            return g_fpsLogPath;
        }
    } catch (...) {}
    return L"";
}

extern "C" void WINRT_FpsLogLine(const char* msg)
{
    if (!msg || !msg[0]) return;
    InitOnceExecuteOnce(&g_fpsLogOnce, WINRT_InitFpsLogCb, nullptr, nullptr);

    char outBuf[768];
    const ULONGLONG relMs = GetTickCount64() - g_fpsLogStartTick;
    int len = _snprintf_s(outBuf, sizeof(outBuf), _TRUNCATE, "[+%llums] %s\r\n", (unsigned long long)relMs, msg);
    if (len <= 0) return;
    const DWORD byteLen = (len >= (int)sizeof(outBuf)) ? (DWORD)(sizeof(outBuf) - 1) : (DWORD)len;

    EnterCriticalSection(&g_fpsLogLock);
    if (g_fpsLogBytes < WINRT_FPS_LOG_MAX_BYTES) {
        std::wstring path = WINRT_ResolveFpsLogPath();
        if (!path.empty()) {
            DWORD disp = OPEN_ALWAYS;
            if (g_fpsLogTruncatedPath != path) {
                disp = CREATE_ALWAYS;
                g_fpsLogTruncatedPath = path;
                g_fpsLogBytes = 0;
            }
            CREATEFILE2_EXTENDED_PARAMETERS ext = {};
            ext.dwSize = sizeof(ext);
            ext.dwFileAttributes = FILE_ATTRIBUTE_NORMAL;
            ext.dwFileFlags = FILE_FLAG_SEQUENTIAL_SCAN;
            HANDLE h = CreateFile2FromAppW(path.c_str(), GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, disp, &ext);
            if (h != INVALID_HANDLE_VALUE) {
                LARGE_INTEGER zero = {};
                SetFilePointerEx(h, zero, nullptr, FILE_END);
                DWORD written = 0;
                WriteFile(h, outBuf, byteLen, &written, nullptr);
                g_fpsLogBytes += written;
                CloseHandle(h);
            }
        }
    }
    LeaveCriticalSection(&g_fpsLogLock);
}

static void WINRT_FpsLogf(const char* fmt, ...)
{
    char buf[640];
    va_list args;
    va_start(args, fmt);
    vsnprintf_s(buf, sizeof(buf), _TRUNCATE, fmt, args);
    va_end(args);
    WINRT_FpsLogLine(buf);
}

static volatile LONG g_winrtHdmiSeq = 0;
static volatile LONG g_winrtHdmiPending = 0;
static volatile LONG g_winrtHdmiRetryCount = 0;
static volatile LONG g_winrtHdmiExhausted = 0;
static volatile LONG g_winrtHdmiLastAttemptTarget = 0;
static volatile ULONGLONG g_winrtHdmiLastTryTick = 0;
static bool g_winrtHdmiModesLogged = false;
static const LONG WINRT_HDMI_MAX_RETRIES = 3;
static const ULONGLONG WINRT_HDMI_RETRY_COOLDOWN_MS = 3000ULL;

static void WINRT_UpdateSDLDisplayRefreshRate(int hz)
{
    WINRT_ActiveRefreshRateHz = hz;
    SDL_VideoDevice *videodev = SDL_GetVideoDevice();
    if (videodev && videodev->num_displays > 0) {
        for (int i = 0; i < videodev->num_displays; ++i) {
            videodev->displays[i].desktop_mode.refresh_rate = hz;
            videodev->displays[i].current_mode.refresh_rate = hz;
        }
    }
}

static bool WINRT_HzMatches(double actualHz, int targetHz)
{
    return (actualHz >= (double)targetHz - 2.0 && actualHz <= (double)targetHz + 1.0);
}

static bool WINRT_SameHdmiMode(
    Windows::Graphics::Display::Core::HdmiDisplayMode^ a,
    Windows::Graphics::Display::Core::HdmiDisplayMode^ b)
{
    if (a == nullptr || b == nullptr) return false;
    return a->ResolutionWidthInRawPixels == b->ResolutionWidthInRawPixels &&
           a->ResolutionHeightInRawPixels == b->ResolutionHeightInRawPixels &&
           a->RefreshRate == b->RefreshRate &&
           a->BitsPerPixel == b->BitsPerPixel &&
           a->PixelEncoding == b->PixelEncoding &&
           a->ColorSpace == b->ColorSpace;
}

static void WINRT_LogHdmiModesOnce(Windows::Graphics::Display::Core::HdmiDisplayInformation^ hdmi)
{
    if (g_winrtHdmiModesLogged) return;
    g_winrtHdmiModesLogged = true;
    if (hdmi == nullptr) {
        WINRT_FpsLogLine("hdmi_modes hdmi=null");
        return;
    }
    try {
        auto cur = hdmi->GetCurrentDisplayMode();
        if (cur != nullptr) {
            WINRT_FpsLogf(
                "hdmi_cur %ux%u @%.3fHz bpp=%u enc=%d cs=%d sdrLum=%d stereo=%d",
                (unsigned)cur->ResolutionWidthInRawPixels,
                (unsigned)cur->ResolutionHeightInRawPixels,
                cur->RefreshRate,
                (unsigned)cur->BitsPerPixel,
                (int)cur->PixelEncoding,
                (int)cur->ColorSpace,
                cur->IsSdrLuminanceSupported ? 1 : 0,
                cur->StereoEnabled ? 1 : 0
            );
        } else {
            WINRT_FpsLogLine("hdmi_cur null");
        }
        auto modes = hdmi->GetSupportedDisplayModes();
        if (modes == nullptr || modes->Size == 0) {
            WINRT_FpsLogLine("hdmi_modes count=0");
            return;
        }
        unsigned int count120 = 0;
        for (unsigned int i = 0; i < modes->Size; ++i) {
            auto m = modes->GetAt(i);
            if (m != nullptr && m->RefreshRate >= 110.0) ++count120;
        }
        WINRT_FpsLogf("hdmi_modes total=%u ge110Hz=%u", (unsigned)modes->Size, count120);
        unsigned int logged = 0;
        for (unsigned int i = 0; i < modes->Size && logged < 16; ++i) {
            auto m = modes->GetAt(i);
            if (m == nullptr) continue;
            if (count120 > 0) {
                if (m->RefreshRate < 110.0) continue;
            } else {
                if (m->RefreshRate < 50.0 || m->RefreshRate > 65.0) continue;
                if (logged >= 6) break;
            }
            WINRT_FpsLogf(
                "hdmi_mode[%u] %ux%u @%.3fHz bpp=%u enc=%d cs=%d sdrLum=%d stereo=%d",
                i,
                (unsigned)m->ResolutionWidthInRawPixels,
                (unsigned)m->ResolutionHeightInRawPixels,
                m->RefreshRate,
                (unsigned)m->BitsPerPixel,
                (int)m->PixelEncoding,
                (int)m->ColorSpace,
                m->IsSdrLuminanceSupported ? 1 : 0,
                m->StereoEnabled ? 1 : 0
            );
            ++logged;
        }
    } catch (Platform::Exception^ ex) {
        WINRT_FpsLogf("hdmi_modes_ex hr=0x%08X", (unsigned)ex->HResult);
    } catch (...) {
        WINRT_FpsLogLine("hdmi_modes_ex unknown");
    }
}

static Windows::Foundation::IAsyncOperation<bool>^ WINRT_StartBestRefreshRequest(
    int targetHz,
    int attempt,
    int* outStatus)
{
    if (outStatus) *outStatus = -4;
    try {
        auto hdmi = Windows::Graphics::Display::Core::HdmiDisplayInformation::GetForCurrentView();
        if (hdmi == nullptr) {
            if (outStatus) *outStatus = -1;
            return nullptr;
        }
        WINRT_LogHdmiModesOnce(hdmi);

        auto cur = hdmi->GetCurrentDisplayMode();
        if (cur != nullptr && WINRT_HzMatches(cur->RefreshRate, targetHz)) {
            if (cur->ColorSpace != Windows::Graphics::Display::Core::HdmiDisplayColorSpace::BT2020 || attempt >= 2) {
                WINRT_ConfirmedHdmiHz = targetHz;
                WINRT_UpdateSDLDisplayRefreshRate(targetHz);
                WINRT_FpsLogf("hdmi_already_ok target=%d curHz=%.3f cs=%d", targetHz, cur->RefreshRate, (int)cur->ColorSpace);
                if (outStatus) *outStatus = 1;
                return nullptr;
            }
        }

        auto modes = hdmi->GetSupportedDisplayModes();
        if (modes == nullptr || modes->Size == 0) {
            if (outStatus) *outStatus = -2;
            return nullptr;
        }

        const double minHz = (double)targetHz - 2.0;
        const double maxHz = (double)targetHz + 1.0;
        const double exactHzMin = (double)targetHz - 0.05;

        Windows::Graphics::Display::Core::HdmiDisplayMode^ bestSdr1 = nullptr;
        Windows::Graphics::Display::Core::HdmiDisplayMode^ bestSdr2 = nullptr;
        Windows::Graphics::Display::Core::HdmiDisplayMode^ bestMatchCur = nullptr;
        Windows::Graphics::Display::Core::HdmiDisplayMode^ bestAny = nullptr;
        int scoreSdr1 = -1;
        int scoreSdr2 = -1;
        int scoreMatchCur = -1;
        int scoreAny = -1;

        for (unsigned int i = 0; i < modes->Size; ++i) {
            auto m = modes->GetAt(i);
            if (m == nullptr || m->StereoEnabled) continue;
            if (m->RefreshRate < minHz || m->RefreshRate > maxHz) continue;

            int sdrScore = 0;
            if (m->IsSdrLuminanceSupported) sdrScore += 50000;
            if (cur != nullptr &&
                m->ResolutionWidthInRawPixels == cur->ResolutionWidthInRawPixels &&
                m->ResolutionHeightInRawPixels == cur->ResolutionHeightInRawPixels) {
                sdrScore += 40000;
            } else if (m->ResolutionHeightInRawPixels >= 1080) {
                sdrScore += (int)m->ResolutionHeightInRawPixels * 2;
            } else {
                sdrScore += (int)m->ResolutionHeightInRawPixels;
            }
            if (cur != nullptr && m->PixelEncoding == cur->PixelEncoding) sdrScore += 2000;
            if (m->BitsPerPixel == 24) sdrScore += 1500;
            else if (cur != nullptr && m->BitsPerPixel == cur->BitsPerPixel) sdrScore += 500;
            if (m->ColorSpace != Windows::Graphics::Display::Core::HdmiDisplayColorSpace::BT2020) sdrScore += 1000;
            if (m->RefreshRate >= exactHzMin) sdrScore += 10;

            if (sdrScore > scoreSdr1) {
                scoreSdr2 = scoreSdr1;
                bestSdr2 = bestSdr1;
                scoreSdr1 = sdrScore;
                bestSdr1 = m;
            } else if (sdrScore > scoreSdr2) {
                scoreSdr2 = sdrScore;
                bestSdr2 = m;
            }

            int matchScore = 0;
            if (cur != nullptr) {
                if (m->ResolutionWidthInRawPixels == cur->ResolutionWidthInRawPixels &&
                    m->ResolutionHeightInRawPixels == cur->ResolutionHeightInRawPixels) matchScore += 40000;
                if (m->ColorSpace == cur->ColorSpace) matchScore += 20000;
                if (m->PixelEncoding == cur->PixelEncoding) matchScore += 10000;
                if (m->BitsPerPixel == cur->BitsPerPixel) matchScore += 5000;
            }
            matchScore += (int)m->ResolutionHeightInRawPixels;
            if (m->RefreshRate >= exactHzMin) matchScore += 10;
            if (matchScore > scoreMatchCur) {
                scoreMatchCur = matchScore;
                bestMatchCur = m;
            }

            int anyScore = (int)m->ResolutionHeightInRawPixels * 2 + (m->RefreshRate >= exactHzMin ? 10 : 0);
            if (bestAny == nullptr || anyScore > scoreAny) {
                scoreAny = anyScore;
                bestAny = m;
            }
        }

        if (bestSdr1 == nullptr && bestMatchCur == nullptr && bestAny == nullptr) {
            if (outStatus) *outStatus = -3;
            return nullptr;
        }

        Windows::Graphics::Display::Core::HdmiDisplayMode^ chosen = nullptr;
        bool useHdrNone = false;
        if (attempt == 0 && bestSdr1 != nullptr) {
            chosen = bestSdr1;
            useHdrNone = true;
        } else if (attempt == 1 && bestSdr2 != nullptr && !WINRT_SameHdmiMode(bestSdr2, bestSdr1)) {
            chosen = bestSdr2;
            useHdrNone = true;
        } else if (attempt == 2 && bestMatchCur != nullptr) {
            chosen = bestMatchCur;
            useHdrNone = false;
        } else if (attempt == 3 && bestAny != nullptr && !WINRT_SameHdmiMode(bestAny, bestMatchCur)) {
            chosen = bestAny;
            useHdrNone = false;
        } else {
            if (outStatus) *outStatus = -3;
            return nullptr;
        }

        WINRT_FpsLogf(
            "hdmi_req target=%d att=%d hdrNone=%d mode=%ux%u @%.3fHz bpp=%u enc=%d cs=%d",
            targetHz,
            attempt,
            useHdrNone ? 1 : 0,
            (unsigned)chosen->ResolutionWidthInRawPixels,
            (unsigned)chosen->ResolutionHeightInRawPixels,
            chosen->RefreshRate,
            (unsigned)chosen->BitsPerPixel,
            (int)chosen->PixelEncoding,
            (int)chosen->ColorSpace
        );
        if (outStatus) *outStatus = 0;
        if (useHdrNone) {
            return hdmi->RequestSetCurrentDisplayModeAsync(
                chosen,
                Windows::Graphics::Display::Core::HdmiDisplayHdrOption::None
            );
        }
        return hdmi->RequestSetCurrentDisplayModeAsync(chosen);
    } catch (Platform::Exception^ ex) {
        WINRT_FpsLogf("hdmi_req_ex target=%d att=%d hr=0x%08X", targetHz, attempt, (unsigned)ex->HResult);
        if (outStatus) *outStatus = -4;
    } catch (...) {
        WINRT_FpsLogf("hdmi_req_ex target=%d att=%d unknown", targetHz, attempt);
        if (outStatus) *outStatus = -4;
    }
    return nullptr;
}

static void WINRT_RunHdmiAttemptOnUi(
    LONG seq,
    int normHz,
    int attempt,
    Windows::UI::Core::CoreDispatcher^ disp)
{
    if (seq != g_winrtHdmiSeq) return;
    if (attempt > 3) {
        InterlockedExchange(&g_winrtHdmiPending, 0);
        if (g_winrtHdmiRetryCount >= WINRT_HDMI_MAX_RETRIES) {
            InterlockedExchange(&g_winrtHdmiExhausted, 1);
            WINRT_FpsLogf("hdmi_exhausted target=%d retries=%ld", normHz, g_winrtHdmiRetryCount);
        }
        return;
    }

    int startStatus = -4;
    auto op = WINRT_StartBestRefreshRequest(normHz, attempt, &startStatus);
    if (op == nullptr) {
        if (startStatus == 1) {
            InterlockedExchange(&g_winrtHdmiPending, 0);
            InterlockedExchange(&g_winrtHdmiExhausted, 0);
            return;
        }
        if (startStatus == -3 && attempt < 3) {
            WINRT_RunHdmiAttemptOnUi(seq, normHz, attempt + 1, disp);
            return;
        }
        InterlockedExchange(&g_winrtHdmiPending, 0);
        if (startStatus == -2 || startStatus == -3) {
            InterlockedExchange(&g_winrtHdmiExhausted, 1);
            WINRT_FpsLogf("hdmi_abort target=%d status=%d", normHz, startStatus);
        } else {
            WINRT_FpsLogf("hdmi_defer target=%d status=%d", normHz, startStatus);
        }
        return;
    }

    op->Completed = ref new Windows::Foundation::AsyncOperationCompletedHandler<bool>(
        [seq, normHz, attempt, disp](Windows::Foundation::IAsyncOperation<bool>^ info, Windows::Foundation::AsyncStatus st) {
            auto continueOnUi = [seq, normHz, attempt, disp, info, st]() {
                if (seq != g_winrtHdmiSeq) return;
                bool ok = false;
                if (st == Windows::Foundation::AsyncStatus::Completed) {
                    try { ok = info->GetResults(); } catch (...) {}
                }
                double curHz = 0.0;
                unsigned int curW = 0, curH = 0;
                int curCs = -1;
                unsigned int curBpp = 0;
                try {
                    auto hdmi = Windows::Graphics::Display::Core::HdmiDisplayInformation::GetForCurrentView();
                    if (hdmi != nullptr) {
                        auto cur = hdmi->GetCurrentDisplayMode();
                        if (cur != nullptr) {
                            curHz = cur->RefreshRate;
                            curW = cur->ResolutionWidthInRawPixels;
                            curH = cur->ResolutionHeightInRawPixels;
                            curCs = (int)cur->ColorSpace;
                            curBpp = cur->BitsPerPixel;
                        }
                    }
                } catch (...) {}

                WINRT_FpsLogf(
                    "hdmi_done target=%d att=%d st=%d ok=%d cur=%.3fHz %ux%u cs=%d bpp=%u",
                    normHz, attempt, (int)st, ok ? 1 : 0, curHz, curW, curH, curCs, curBpp
                );

                if (ok && (curHz <= 0.0 || WINRT_HzMatches(curHz, normHz))) {
                    WINRT_ConfirmedHdmiHz = normHz;
                    WINRT_UpdateSDLDisplayRefreshRate(normHz);
                    InterlockedExchange(&g_winrtHdmiPending, 0);
                    InterlockedExchange(&g_winrtHdmiExhausted, 0);
                    return;
                }
                WINRT_RunHdmiAttemptOnUi(seq, normHz, attempt + 1, disp);
            };

            if (disp != nullptr && !disp->HasThreadAccess) {
                try {
                    disp->RunAsync(
                        Windows::UI::Core::CoreDispatcherPriority::Normal,
                        ref new Windows::UI::Core::DispatchedHandler(continueOnUi)
                    );
                    return;
                } catch (...) {
                    WINRT_FpsLogf("hdmi_dispatch_fail target=%d att=%d", normHz, attempt);
                }
            }
            continueOnUi();
        }
    );
}

extern "C" void WINRT_RequestRefreshRateEx(int targetHz, int force)
{
    const int normHz = (targetHz >= 115) ? 120 : 60;
    const int prevTarget = WINRT_TargetRefreshRateHz;
    WINRT_TargetRefreshRateHz = normHz;

    if (force || prevTarget != normHz || g_winrtHdmiLastAttemptTarget != normHz) {
        InterlockedExchange(&g_winrtHdmiLastAttemptTarget, normHz);
        InterlockedExchange(&g_winrtHdmiRetryCount, 0);
        InterlockedExchange(&g_winrtHdmiExhausted, 0);
    }

    if (!force) {
        if (WINRT_ConfirmedHdmiHz == normHz) return;
        if (g_winrtHdmiPending != 0) return;
        if (g_winrtHdmiExhausted != 0) return;
        const ULONGLONG now = GetTickCount64();
        if (g_winrtHdmiLastTryTick != 0 && (now - g_winrtHdmiLastTryTick) < WINRT_HDMI_RETRY_COOLDOWN_MS) {
            return;
        }
        if (g_winrtHdmiRetryCount >= WINRT_HDMI_MAX_RETRIES) {
            InterlockedExchange(&g_winrtHdmiExhausted, 1);
            return;
        }
    }

    CoreWindow^ win = nullptr;
    try { win = CoreWindow::GetForCurrentThread(); } catch (...) {}
    if (win == nullptr) {
        WINRT_FpsLogf("hdmi_defer no_corewindow target=%d force=%d", normHz, force ? 1 : 0);
        return;
    }

    const ULONGLONG now = GetTickCount64();
    g_winrtHdmiLastTryTick = now;
    if (!force) {
        InterlockedIncrement(&g_winrtHdmiRetryCount);
    }
    const LONG seq = InterlockedIncrement(&g_winrtHdmiSeq);
    InterlockedExchange(&g_winrtHdmiPending, 1);
    WINRT_RunHdmiAttemptOnUi(seq, normHz, 0, win->Dispatcher);
}

extern "C" void WINRT_RequestRefreshRateAsync(int targetHz)
{
    WINRT_RequestRefreshRateEx(targetHz, 1);
}

extern "C" int WINRT_GetConfirmedHdmiHz()
{
    return WINRT_ConfirmedHdmiHz;
}

extern "C" int WINRT_GetHdmiAttemptsExhausted()
{
    return (int)g_winrtHdmiExhausted;
}

static void WINRT_RetryRefreshRateIfNeeded(const char* reason)
{
    const int targetHz = WINRT_TargetRefreshRateHz;
    if (WINRT_ConfirmedHdmiHz != targetHz) {
        WINRT_FpsLogf("hdmi_retry reason=%s target=%d conf=%d", reason ? reason : "?", targetHz, WINRT_ConfirmedHdmiHz);
        WINRT_RequestRefreshRateEx(targetHz, 0);
    }
}

extern "C" void WINRT_OnVisibilityState(int visible)
{
    WINRT_FpsLogf("vis=%d targetHz=%d confHz=%d", visible, WINRT_TargetRefreshRateHz, WINRT_ConfirmedHdmiHz);
    if (visible) {
        InterlockedExchange(&g_winrtHdmiExhausted, 0);
        InterlockedExchange(&g_winrtHdmiRetryCount, 0);
        WINRT_RetryRefreshRateIfNeeded("visibility");
    }
}

extern "C" void WINRT_OnWindowActiveState(int active, int state)
{
    WINRT_FpsLogf("act=%d state=%d targetHz=%d confHz=%d", active, state, WINRT_TargetRefreshRateHz, WINRT_ConfirmedHdmiHz);
    if (active) {
        InterlockedExchange(&g_winrtHdmiExhausted, 0);
        InterlockedExchange(&g_winrtHdmiRetryCount, 0);
        WINRT_RetryRefreshRateIfNeeded("activated");
    }
}

extern "C" void WINRT_Request120HzAsync()
{
    WINRT_RequestRefreshRateEx(120, 1);
}

static INIT_ONCE g_flipOnce = INIT_ONCE_STATIC_INIT;
static CRITICAL_SECTION g_flipLock;
static unsigned long long g_flipTicksSum = 0;
static unsigned long long g_flipTicksMax = 0;
static unsigned int g_flipCount = 0;

static BOOL CALLBACK WINRT_InitFlipCb(PINIT_ONCE, PVOID, PVOID*)
{
    InitializeCriticalSection(&g_flipLock);
    return TRUE;
}

extern "C" void WINRT_RecordFlipTicks(unsigned long long dt)
{
    InitOnceExecuteOnce(&g_flipOnce, WINRT_InitFlipCb, nullptr, nullptr);
    EnterCriticalSection(&g_flipLock);
    g_flipTicksSum += dt;
    if (dt > g_flipTicksMax) g_flipTicksMax = dt;
    g_flipCount++;
    LeaveCriticalSection(&g_flipLock);
}

extern "C" void WINRT_TakeFlipStats(unsigned long long* outSum, unsigned long long* outMax, unsigned int* outCount)
{
    InitOnceExecuteOnce(&g_flipOnce, WINRT_InitFlipCb, nullptr, nullptr);
    EnterCriticalSection(&g_flipLock);
    if (outSum) *outSum = g_flipTicksSum;
    if (outMax) *outMax = g_flipTicksMax;
    if (outCount) *outCount = g_flipCount;
    g_flipTicksSum = 0;
    g_flipTicksMax = 0;
    g_flipCount = 0;
    LeaveCriticalSection(&g_flipLock);
}

/* DXGI SwapChain upgrade hook for ANGLE.WindowsStore 2.1.13:
 * moonlight-xbox achieves 120 FPS on Xbox Series X|S with BufferCount=5 + FLIP_DISCARD + Present(0, 0).
 * ANGLE 2.1.13 uses BufferCount=2 + FLIP_SEQUENTIAL + Present1(0, 0, &dirtyRect), which caps at 60Hz on Xbox.
 */
typedef HRESULT (STDMETHODCALLTYPE *PFN_CreateSCForCoreWindow)(
    IDXGIFactory2* self,
    IUnknown* pDevice,
    IUnknown* pWindow,
    const DXGI_SWAP_CHAIN_DESC1* pDesc,
    IDXGIOutput* pRestrictToOutput,
    IDXGISwapChain1** ppSwapChain
);
typedef HRESULT (STDMETHODCALLTYPE *PFN_Present)(IDXGISwapChain* self, UINT SyncInterval, UINT Flags);
typedef HRESULT (STDMETHODCALLTYPE *PFN_ResizeBuffers)(IDXGISwapChain* self, UINT BufferCount, UINT Width, UINT Height, DXGI_FORMAT NewFormat, UINT SwapChainFlags);
typedef HRESULT (STDMETHODCALLTYPE *PFN_Present1)(IDXGISwapChain1* self, UINT SyncInterval, UINT PresentFlags, const DXGI_PRESENT_PARAMETERS* pPresentParameters);

static PFN_CreateSCForCoreWindow g_origCreateSCForCoreWindow = nullptr;
static PFN_Present g_origPresent = nullptr;
static PFN_ResizeBuffers g_origResizeBuffers = nullptr;
static PFN_Present1 g_origPresent1 = nullptr;
static bool g_winrtDxgiHooksInstalled = false;
static bool g_winrtDxgiFlipDiscard = false;
static bool g_winrtAllowTearingSupported = false;
static UINT g_winrtTargetBuffers = 2;
static volatile LONG g_winrtPresentLogCount = 0;
static volatile LONG g_winrtPresentErrLogCount = 0;
static volatile LONG g_winrtPresentLastTargetHz = 0;

static bool WINRT_PatchVtableSlot(void* pObj, size_t idx, void* newFn, void** outOrig, const char* tag)
{
    if (!pObj) return false;
    void** vt = *reinterpret_cast<void***>(pObj);
    if (!vt) return false;
    if (vt[idx] == newFn) return true;
    void* orig = vt[idx];
    ULONG oldProt = 0;
    if (!VirtualProtectFromApp(&vt[idx], sizeof(void*), PAGE_READWRITE, &oldProt)) {
        WINRT_FpsLogf("dxgi_hook_fail tag=%s slot=%u err=%lu", tag, (unsigned)idx, (unsigned long)GetLastError());
        return false;
    }
    if (outOrig && *outOrig == nullptr) {
        *outOrig = orig;
    }
    InterlockedExchangePointer(&vt[idx], newFn);
    ULONG tmpProt = 0;
    VirtualProtectFromApp(&vt[idx], sizeof(void*), oldProt, &tmpProt);
    WINRT_FpsLogf("dxgi_hook_ok tag=%s slot=%u orig=%p new=%p", tag, (unsigned)idx, orig, newFn);
    return true;
}

static HRESULT STDMETHODCALLTYPE WINRT_Hook_Present(IDXGISwapChain* self, UINT SyncInterval, UINT Flags)
{
    const int tgtHz = WINRT_TargetRefreshRateHz;
    if (tgtHz != g_winrtPresentLastTargetHz) {
        InterlockedExchange(&g_winrtPresentLastTargetHz, tgtHz);
        InterlockedExchange(&g_winrtPresentLogCount, 0);
    }
    const UINT usedSi = g_winrtDxgiFlipDiscard ? 0u : SyncInterval;
    const UINT usedFlags = g_winrtDxgiFlipDiscard ? 0u : Flags;
    LARGE_INTEGER q0 = {}, q1 = {}, qf = {};
    const LONG lc = InterlockedIncrement(&g_winrtPresentLogCount);
    const bool doLog = (lc <= 5);
    if (doLog) {
        QueryPerformanceFrequency(&qf);
        QueryPerformanceCounter(&q0);
    }
    HRESULT hr = g_origPresent ? g_origPresent(self, usedSi, usedFlags) : E_FAIL;
    if (doLog || (FAILED(hr) && InterlockedIncrement(&g_winrtPresentErrLogCount) <= 5)) {
        double ms = 0.0;
        if (doLog && qf.QuadPart > 0) {
            QueryPerformanceCounter(&q1);
            ms = (double)(q1.QuadPart - q0.QuadPart) * 1000.0 / (double)qf.QuadPart;
        }
        WINRT_FpsLogf("dxgi_present origSi=%u origF=0x%X usedSi=%u usedF=0x%X fd=%d hr=0x%08X ms=%.2f",
            SyncInterval, Flags, usedSi, usedFlags, g_winrtDxgiFlipDiscard ? 1 : 0, (unsigned)hr, ms);
    }
    return hr;
}

static HRESULT STDMETHODCALLTYPE WINRT_Hook_Present1(IDXGISwapChain1* self, UINT SyncInterval, UINT PresentFlags, const DXGI_PRESENT_PARAMETERS* pPresentParameters)
{
    const int tgtHz = WINRT_TargetRefreshRateHz;
    if (tgtHz != g_winrtPresentLastTargetHz) {
        InterlockedExchange(&g_winrtPresentLastTargetHz, tgtHz);
        InterlockedExchange(&g_winrtPresentLogCount, 0);
    }
    const UINT dirtyCnt = (pPresentParameters != nullptr) ? pPresentParameters->DirtyRectsCount : 0u;
    const UINT usedSi = g_winrtDxgiFlipDiscard ? 0u : SyncInterval;
    const UINT usedFlags = g_winrtDxgiFlipDiscard ? 0u : PresentFlags;
    LARGE_INTEGER q0 = {}, q1 = {}, qf = {};
    const LONG lc = InterlockedIncrement(&g_winrtPresentLogCount);
    const bool doLog = (lc <= 5);
    if (doLog) {
        QueryPerformanceFrequency(&qf);
        QueryPerformanceCounter(&q0);
    }
    HRESULT hr = E_FAIL;
    if (g_winrtDxgiFlipDiscard) {
        if (g_origPresent) {
            hr = g_origPresent(self, usedSi, usedFlags);
        } else if (g_origPresent1) {
            DXGI_PRESENT_PARAMETERS empty = { 0, nullptr, nullptr, nullptr };
            hr = g_origPresent1(self, usedSi, usedFlags, &empty);
        }
    } else if (g_origPresent1) {
        hr = g_origPresent1(self, SyncInterval, PresentFlags, pPresentParameters);
    }
    if (doLog || (FAILED(hr) && InterlockedIncrement(&g_winrtPresentErrLogCount) <= 5)) {
        double ms = 0.0;
        if (doLog && qf.QuadPart > 0) {
            QueryPerformanceCounter(&q1);
            ms = (double)(q1.QuadPart - q0.QuadPart) * 1000.0 / (double)qf.QuadPart;
        }
        WINRT_FpsLogf("dxgi_present1 origSi=%u origF=0x%X dirty=%u usedSi=%u usedF=0x%X fd=%d hr=0x%08X ms=%.2f",
            SyncInterval, PresentFlags, dirtyCnt, usedSi, usedFlags, g_winrtDxgiFlipDiscard ? 1 : 0, (unsigned)hr, ms);
    }
    return hr;
}

static HRESULT STDMETHODCALLTYPE WINRT_Hook_ResizeBuffers(IDXGISwapChain* self, UINT BufferCount, UINT Width, UINT Height, DXGI_FORMAT NewFormat, UINT SwapChainFlags)
{
    UINT usedBufs = BufferCount;
    if (g_winrtDxgiFlipDiscard && BufferCount > 0 && BufferCount < g_winrtTargetBuffers) {
        usedBufs = g_winrtTargetBuffers;
    }
    HRESULT hr = g_origResizeBuffers ? g_origResizeBuffers(self, usedBufs, Width, Height, NewFormat, SwapChainFlags) : E_FAIL;
    WINRT_FpsLogf("dxgi_resize reqBufs=%u usedBufs=%u %ux%u fmt=%u flags=0x%X hr=0x%08X",
        BufferCount, usedBufs, Width, Height, (unsigned)NewFormat, SwapChainFlags, (unsigned)hr);
    return hr;
}

static HRESULT STDMETHODCALLTYPE WINRT_Hook_CreateSCForCoreWindow(
    IDXGIFactory2* self,
    IUnknown* pDevice,
    IUnknown* pWindow,
    const DXGI_SWAP_CHAIN_DESC1* pDesc,
    IDXGIOutput* pRestrictToOutput,
    IDXGISwapChain1** ppSwapChain)
{
    if (!g_origCreateSCForCoreWindow || !pDesc || !ppSwapChain) {
        return E_FAIL;
    }
    WINRT_FpsLogf(
        "dxgi_sc_req %ux%u fmt=%u bufs=%u eff=%u scale=%u alpha=%u flags=0x%X tearingSup=%d",
        pDesc->Width, pDesc->Height, (unsigned)pDesc->Format, pDesc->BufferCount,
        (unsigned)pDesc->SwapEffect, (unsigned)pDesc->Scaling, (unsigned)pDesc->AlphaMode,
        pDesc->Flags, g_winrtAllowTearingSupported ? 1 : 0
    );

    const UINT tryBufs[2] = { 5u, 3u };
    for (int i = 0; i < 2; ++i) {
        DXGI_SWAP_CHAIN_DESC1 modDesc = *pDesc;
        modDesc.BufferCount = tryBufs[i];
        modDesc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
        IDXGISwapChain1* sc = nullptr;
        HRESULT hr = g_origCreateSCForCoreWindow(self, pDevice, pWindow, &modDesc, pRestrictToOutput, &sc);
        if (SUCCEEDED(hr) && sc != nullptr) {
            bool okP = WINRT_PatchVtableSlot(sc, 8, (void*)&WINRT_Hook_Present, (void**)&g_origPresent, "Present");
            bool okR = WINRT_PatchVtableSlot(sc, 13, (void*)&WINRT_Hook_ResizeBuffers, (void**)&g_origResizeBuffers, "ResizeBuffers");
            bool okP1 = WINRT_PatchVtableSlot(sc, 22, (void*)&WINRT_Hook_Present1, (void**)&g_origPresent1, "Present1");
            if (okP1) {
                g_winrtDxgiFlipDiscard = true;
                g_winrtTargetBuffers = modDesc.BufferCount;
                InterlockedExchange(&g_winrtPresentLogCount, 0);
                *ppSwapChain = sc;
                WINRT_FpsLogf("dxgi_sc_created bufs=%u eff=%u flags=0x%X okP=%d okR=%d okP1=%d hr=0x%08X",
                    modDesc.BufferCount, (unsigned)modDesc.SwapEffect, modDesc.Flags, okP ? 1 : 0, okR ? 1 : 0, 1, (unsigned)hr);
                return hr;
            }
            sc->Release();
            WINRT_FpsLogf("dxgi_sc_rollback_present1_hook_failed bufs=%u", modDesc.BufferCount);
            break;
        }
        WINRT_FpsLogf("dxgi_sc_try_fail bufs=%u eff=%u hr=0x%08X", modDesc.BufferCount, (unsigned)modDesc.SwapEffect, (unsigned)hr);
    }

    g_winrtDxgiFlipDiscard = false;
    g_winrtTargetBuffers = pDesc->BufferCount;
    HRESULT hrOrig = g_origCreateSCForCoreWindow(self, pDevice, pWindow, pDesc, pRestrictToOutput, ppSwapChain);
    if (SUCCEEDED(hrOrig) && *ppSwapChain != nullptr) {
        WINRT_PatchVtableSlot(*ppSwapChain, 8, (void*)&WINRT_Hook_Present, (void**)&g_origPresent, "PresentOrig");
        WINRT_PatchVtableSlot(*ppSwapChain, 22, (void*)&WINRT_Hook_Present1, (void**)&g_origPresent1, "Present1Orig");
    }
    WINRT_FpsLogf("dxgi_sc_orig bufs=%u eff=%u flags=0x%X hr=0x%08X",
        pDesc->BufferCount, (unsigned)pDesc->SwapEffect, pDesc->Flags, (unsigned)hrOrig);
    return hrOrig;
}

static void WINRT_InstallDxgiHooks()
{
    if (g_winrtDxgiHooksInstalled) return;
    g_winrtDxgiHooksInstalled = true;
    IDXGIFactory2* fac2 = nullptr;
    HRESULT hr = CreateDXGIFactory2(0, __uuidof(IDXGIFactory2), (void**)&fac2);
    if (FAILED(hr) || !fac2) {
        WINRT_FpsLogf("dxgi_factory_fail hr=0x%08X", (unsigned)hr);
        return;
    }
    IDXGIFactory5* fac5 = nullptr;
    if (SUCCEEDED(fac2->QueryInterface(__uuidof(IDXGIFactory5), (void**)&fac5)) && fac5 != nullptr) {
        BOOL tearing = FALSE;
        if (SUCCEEDED(fac5->CheckFeatureSupport(DXGI_FEATURE_PRESENT_ALLOW_TEARING, &tearing, sizeof(tearing)))) {
            g_winrtAllowTearingSupported = (tearing == TRUE);
        }
        fac5->Release();
    }
    bool ok = WINRT_PatchVtableSlot(fac2, 16, (void*)&WINRT_Hook_CreateSCForCoreWindow, (void**)&g_origCreateSCForCoreWindow, "CreateSCForCoreWindow");
    WINRT_FpsLogf("dxgi_init ok=%d tearingSup=%d", ok ? 1 : 0, g_winrtAllowTearingSupported ? 1 : 0);
    fac2->Release();
}
#else
extern "C" void WINRT_FpsLogLine(const char*) {}
extern "C" void WINRT_RequestRefreshRateEx(int, int) {}
extern "C" void WINRT_RequestRefreshRateAsync(int) {}
extern "C" int WINRT_GetConfirmedHdmiHz() { return 0; }
extern "C" int WINRT_GetHdmiAttemptsExhausted() { return 1; }
extern "C" void WINRT_OnVisibilityState(int) {}
extern "C" void WINRT_OnWindowActiveState(int, int) {}
extern "C" void WINRT_Request120HzAsync() {}
extern "C" void WINRT_RecordFlipTicks(unsigned long long) {}
extern "C" void WINRT_TakeFlipStats(unsigned long long* s, unsigned long long* m, unsigned int* c) { if (s) *s = 0; if (m) *m = 0; if (c) *c = 0; }
static void WINRT_InstallDxgiHooks() {}
#endif

void SDL_WinRTApp::Run()
{
    WINRT_FpsLogLine("=== Xbox FPS debug session start (V7 DXGI) ===");
    WINRT_InstallDxgiHooks();
    SDL_SetMainReady();
'@
        $newAppText = [regex]::Replace($appText, 'void\s+SDL_WinRTApp::Run\(\)\s*\{\s*SDL_SetMainReady\(\);', $hdmi120V6Run.Trim(), 1)
        if ($newAppText -eq $appText) {
            throw "[Patch Failed] Could not inject PSYCH_UWP_HDMI_120HZ_V7 into SDL_WinRTApp::Run()"
        }
        $appText = $newAppText

        $oldResuming = 'SDL_SendAppEvent(SDL_APP_DIDENTERFOREGROUND);'
        $newResuming = @'
SDL_SendAppEvent(SDL_APP_DIDENTERFOREGROUND);
#if NTDDI_VERSION >= NTDDI_WIN10
    WINRT_FpsLogf("resume targetHz=%d confHz=%d", WINRT_TargetRefreshRateHz, WINRT_ConfirmedHdmiHz);
    WINRT_RequestRefreshRateEx(WINRT_TargetRefreshRateHz, 1);
#endif
'@
        if (-not $appText.Contains($oldResuming)) {
            throw "[Patch Failed] Could not find OnResuming hook in $sdlWinrtAppCpp"
        }
        $appText = $appText.Replace($oldResuming, $newResuming.Trim())
        $appModified = $true
    }

    if ($appModified) {
        if (-not $appText.Contains("PSYCH_UWP_HDMI_120HZ_V7") -or -not $appText.Contains("WINRT_FpsLogLine") -or -not $appText.Contains("WINRT_OnVisibilityState") -or -not $appText.Contains("WINRT_OnWindowActiveState") -or -not $appText.Contains("WINRT_InstallDxgiHooks")) {
            throw "[Patch Failed] Incomplete V7 injection in $sdlWinrtAppCpp"
        }
        [System.IO.File]::WriteAllText($sdlWinrtAppCpp, $appText, [System.Text.UTF8Encoding]::new($false))
        Write-Host "[Patched] $sdlWinrtAppCpp -> B button Handled=true + V7 DXGI FLIP_DISCARD(5) hook + flip stats + 60/120Hz HDMI switch"
    }
}

$sdlWinrtVideoCpp = Join-Path $limeRoot "project\lib\sdl\src\video\winrt\SDL_winrtvideo.cpp"
if (Test-Path $sdlWinrtVideoCpp) {
    $vidText = [System.IO.File]::ReadAllText($sdlWinrtVideoCpp)
    if (-not $vidText.Contains("WINRT_ActiveRefreshRateHz")) {
        $newVidText = ([regex]'extern "C"').Replace(
            $vidText,
            'extern "C" volatile int WINRT_ActiveRefreshRateHz;' + "`r`n" + 'extern "C"',
            1
        )
        $oldModeCopy = 'WINRT_DXGIModeToSDLDisplayMode(&closestMatch, &display.desktop_mode);'
        $newModeCopy = @'
WINRT_DXGIModeToSDLDisplayMode(&closestMatch, &display.desktop_mode);
        if (WINRT_ActiveRefreshRateHz >= 118) {
            display.desktop_mode.refresh_rate = 120;
        }
'@
        if (-not $newVidText.Contains($oldModeCopy)) {
            throw "[Patch Failed] Could not find WINRT_DXGIModeToSDLDisplayMode in $sdlWinrtVideoCpp"
        }
        $newVidText = $newVidText.Replace($oldModeCopy, $newModeCopy.Trim())
        [System.IO.File]::WriteAllText($sdlWinrtVideoCpp, $newVidText, [System.Text.UTF8Encoding]::new($false))
        Write-Host "[Patched] $sdlWinrtVideoCpp -> propagate 120Hz HDMI refresh rate to SDL_DisplayMode"
    }
}

# 6e. Patch SDLApplication.cpp:
#     - Verified libEGL.dll eglSwapInterval(0) (only latches true when EGL_DRAW surface is bound & EGL_TRUE returned,
#       re-applies on surface change, queries EGL_MIN/MAX_SWAP_INTERVAL & eglGetError)
#     - ANGLE DXGI IDXGIDevice1::SetMaximumFrameLatency(2) via eglGetProcAddress (with GetProcAddress fallback)
#     - Validate CREATE_WAITABLE_TIMER_HIGH_RESOLUTION at startup (never fall back to 15.625ms flags=0 timer!)
#     - Unstick Xbox Guide focus state on SHOWN/EXPOSED/gamepad activity + log state changes
#     - Lightweight 2s summary log to <USB>:/xbox/xbox_fps_debug.log (zero per-frame disk I/O!)
$sdlAppCpp = Join-Path $limeRoot "project\src\backend\sdl\SDLApplication.cpp"
if (Test-Path $sdlAppCpp) {
    $sdlAppText = [System.IO.File]::ReadAllText($sdlAppCpp)
    if ($sdlAppText.Contains("PSYCH_UWP_QPC_120") -and -not $sdlAppText.Contains("PSYCH_UWP_QPC_120_V8")) {
        if (Test-Path (Join-Path $limeRoot ".git")) {
            & git -C $limeRoot checkout -- "project/src/backend/sdl/SDLApplication.cpp"
            Write-Host "[Reset] Restored clean SDLApplication.cpp from git before applying V8 patch"
            $sdlAppText = [System.IO.File]::ReadAllText($sdlAppCpp)
        }
    }
    if (-not $sdlAppText.Contains("PSYCH_UWP_QPC_120_V8")) {
        $winrtHeaderInject = @'
#include <system/System.h>
#ifdef HX_WINRT
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <Windows.h>
#include <d3d11.h>
#include <dxgi.h>
#include <cstdio>
extern "C" void WINRT_FpsLogLine(const char* msg);
extern "C" void WINRT_RequestRefreshRateEx(int targetHz, int force);
extern "C" int WINRT_GetConfirmedHdmiHz();
extern "C" int WINRT_GetHdmiAttemptsExhausted();
extern "C" void WINRT_TakeFlipStats(unsigned long long* outSum, unsigned long long* outMax, unsigned int* outCount);
extern "C" volatile int WINRT_ActiveRefreshRateHz;
extern "C" volatile int WINRT_TargetRefreshRateHz;

static bool g_winrtSwapZeroApplied = false;
static bool g_winrtDxgiLatencyApplied = false;
static void* g_winrtLastEglDpy = nullptr;
static void* g_winrtLastEglSurf = nullptr;
static ULONGLONG g_winrtLastSwapTryTick = 0;
static int g_winrtSwapZeroOk = 0;
static unsigned int g_winrtLastEglErr = 0;
static int g_winrtLastSdlSwapInt = -999;
static int g_winrtMinSwapInt = -1;
static int g_winrtMaxSwapInt = -1;
static HRESULT g_winrtDxgiLatHr = E_FAIL;
static UINT g_winrtDxgiPrevLat = 0;
static bool g_winrtGuideOverlayOpen = false;
static bool g_winrtLastInBackground = false;
static HANDLE g_winrtWaitTimer = nullptr;
static bool g_winrtWaitTimerInit = false;
static double g_winrtTimerTestMs = -1.0;
static int g_winrtDesiredHz = 0;

static void WINRT_ConfigureAngleSwapChain()
{
	if (SDL_GL_GetCurrentContext () == NULL) return;

	static HMODULE hEgl = nullptr;
	if (!hEgl) {
		hEgl = LoadPackagedLibrary (L"libEGL.dll", 0);
	}
	if (!hEgl) {
		ULONGLONG now = GetTickCount64 ();
		if (g_winrtLastSwapTryTick == 0 || (now - g_winrtLastSwapTryTick) >= 2000ULL) {
			g_winrtLastSwapTryTick = now;
			WINRT_FpsLogLine ("egl_fail LoadPackagedLibrary(libEGL.dll) returned null");
		}
		return;
	}

	typedef void* (__stdcall *eglGetCurDpyFn)(void);
	typedef void* (__stdcall *eglGetCurSurfFn)(int);
	typedef void* (__stdcall *eglGetCurCtxFn)(void);
	typedef unsigned int (__stdcall *eglSwapIntFn)(void*, int);
	typedef unsigned int (__stdcall *eglGetErrFn)(void);
	typedef void* (__stdcall *eglGetProcAddrFn)(const char*);
	typedef unsigned int (__stdcall *eglQueryCtxFn)(void*, void*, int, int*);
	typedef unsigned int (__stdcall *eglChooseCfgFn)(void*, const int*, void**, int, int*);
	typedef unsigned int (__stdcall *eglGetCfgAttribFn)(void*, void*, int, int*);
	typedef unsigned int (__stdcall *eglQueryDpyAttribFn)(void*, int, intptr_t*);
	typedef unsigned int (__stdcall *eglQueryDevAttribFn)(void*, int, intptr_t*);

	static auto pGetDpy = (eglGetCurDpyFn)GetProcAddress (hEgl, "eglGetCurrentDisplay");
	static auto pGetSurf = (eglGetCurSurfFn)GetProcAddress (hEgl, "eglGetCurrentSurface");
	static auto pGetCtx = (eglGetCurCtxFn)GetProcAddress (hEgl, "eglGetCurrentContext");
	static auto pSwapInt = (eglSwapIntFn)GetProcAddress (hEgl, "eglSwapInterval");
	static auto pGetErr = (eglGetErrFn)GetProcAddress (hEgl, "eglGetError");
	static auto pGetProc = (eglGetProcAddrFn)GetProcAddress (hEgl, "eglGetProcAddress");
	static auto pQryCtx = (eglQueryCtxFn)GetProcAddress (hEgl, "eglQueryContext");
	static auto pChooseCfg = (eglChooseCfgFn)GetProcAddress (hEgl, "eglChooseConfig");
	static auto pGetCfgAttrib = (eglGetCfgAttribFn)GetProcAddress (hEgl, "eglGetConfigAttrib");

	void* dpy = pGetDpy ? pGetDpy () : nullptr;
	void* surf = pGetSurf ? pGetSurf (0x3059 /* EGL_DRAW */) : nullptr;
	if (!dpy || !surf) {
		g_winrtSwapZeroApplied = false;
		ULONGLONG now = GetTickCount64 ();
		if (g_winrtLastSwapTryTick == 0 || (now - g_winrtLastSwapTryTick) >= 2000ULL) {
			g_winrtLastSwapTryTick = now;
			char b[160];
			snprintf (b, sizeof (b), "egl_wait dpy=%p surf=%p", dpy, surf);
			WINRT_FpsLogLine (b);
		}
		return;
	}

	if (dpy != g_winrtLastEglDpy || surf != g_winrtLastEglSurf) {
		g_winrtSwapZeroApplied = false;
		g_winrtLastEglDpy = dpy;
		g_winrtLastEglSurf = surf;
	}

	if (!g_winrtSwapZeroApplied) {
		ULONGLONG now = GetTickCount64 ();
		if (g_winrtSwapZeroOk == 0 && g_winrtLastSwapTryTick != 0 && (now - g_winrtLastSwapTryTick) < 500ULL) {
			return;
		}
		g_winrtLastSwapTryTick = now;

		int sdlRet = SDL_GL_SetSwapInterval (0);
		unsigned int eglOk = 0;
		unsigned int eglErr = 0;
		if (pSwapInt) {
			eglOk = pSwapInt (dpy, 0);
			eglErr = pGetErr ? pGetErr () : 0;
		}
		g_winrtLastSdlSwapInt = SDL_GL_GetSwapInterval ();
		g_winrtSwapZeroOk = (eglOk == 1) ? 1 : 0;
		g_winrtLastEglErr = eglErr;

		if (pGetCtx && pQryCtx && pChooseCfg && pGetCfgAttrib) {
			void* ctx = pGetCtx ();
			int cfgId = 0;
			if (ctx && pQryCtx (dpy, ctx, 0x3028 /* EGL_CONFIG_ID */, &cfgId)) {
				const int attribs[] = { 0x3028, cfgId, 0x3038 /* EGL_NONE */ };
				void* cfg = nullptr;
				int numCfg = 0;
				if (pChooseCfg (dpy, attribs, &cfg, 1, &numCfg) && numCfg > 0 && cfg) {
					pGetCfgAttrib (dpy, cfg, 0x303B /* EGL_MIN_SWAP_INTERVAL */, &g_winrtMinSwapInt);
					pGetCfgAttrib (dpy, cfg, 0x303C /* EGL_MAX_SWAP_INTERVAL */, &g_winrtMaxSwapInt);
				}
			}
		}

		if (!g_winrtDxgiLatencyApplied) {
			eglQueryDpyAttribFn pQryDpy = nullptr;
			eglQueryDevAttribFn pQryDev = nullptr;
			if (pGetProc) {
				pQryDpy = (eglQueryDpyAttribFn)pGetProc ("eglQueryDisplayAttribEXT");
				pQryDev = (eglQueryDevAttribFn)pGetProc ("eglQueryDeviceAttribEXT");
			}
			if (!pQryDpy) pQryDpy = (eglQueryDpyAttribFn)GetProcAddress (hEgl, "eglQueryDisplayAttribEXT");
			if (!pQryDev) pQryDev = (eglQueryDevAttribFn)GetProcAddress (hEgl, "eglQueryDeviceAttribEXT");
			if (pQryDpy && pQryDev) {
				intptr_t eglDev = 0;
				intptr_t d3dDevPtr = 0;
				if (pQryDpy (dpy, 0x322C /* EGL_DEVICE_EXT */, &eglDev) && eglDev != 0 &&
				    pQryDev ((void*)eglDev, 0x33A1 /* EGL_D3D11_DEVICE_ANGLE */, &d3dDevPtr) && d3dDevPtr != 0) {
					IUnknown* unk = reinterpret_cast<IUnknown*> (d3dDevPtr);
					IDXGIDevice1* dxgiDev1 = nullptr;
					HRESULT hrQi = unk->QueryInterface (__uuidof (IDXGIDevice1), (void**)&dxgiDev1);
					if (SUCCEEDED (hrQi) && dxgiDev1 != nullptr) {
						UINT prevLat = 0;
						dxgiDev1->GetMaximumFrameLatency (&prevLat);
						g_winrtDxgiPrevLat = prevLat;
						g_winrtDxgiLatHr = dxgiDev1->SetMaximumFrameLatency (3);
						dxgiDev1->Release ();
						if (SUCCEEDED (g_winrtDxgiLatHr)) {
							g_winrtDxgiLatencyApplied = true;
						}
					} else {
						g_winrtDxgiLatHr = hrQi;
					}
				}
			}
		}

		if (eglOk == 1) {
			g_winrtSwapZeroApplied = true;
		}
		char b[320];
		snprintf (
			b, sizeof (b),
			"egl_cfg dpy=%p surf=%p sdlRet=%d sdlSi=%d eglOk=%u err=0x%X minSi=%d maxSi=%d dxgiPrev=%u dxgiHr=0x%lX",
			dpy, surf, sdlRet, g_winrtLastSdlSwapInt, eglOk, eglErr,
			g_winrtMinSwapInt, g_winrtMaxSwapInt, g_winrtDxgiPrevLat, (unsigned long)g_winrtDxgiLatHr
		);
		WINRT_FpsLogLine (b);
	}
}

static void WINRT_InitHighResTimerOnce (double ticksPerMs)
{
	if (g_winrtWaitTimerInit) return;
	g_winrtWaitTimerInit = true;
	HANDLE h = CreateWaitableTimerExW (nullptr, nullptr, 0x00000002 /* CREATE_WAITABLE_TIMER_HIGH_RESOLUTION */, TIMER_ALL_ACCESS);
	if (!h) {
		g_winrtWaitTimer = nullptr;
		g_winrtTimerTestMs = -1.0;
		WINRT_FpsLogLine ("timer_init hiRes=0 create_failed");
		return;
	}
	LARGE_INTEGER dueTime;
	dueTime.QuadPart = -10000LL; /* 1.0 ms test */
	Uint64 t0 = SDL_GetPerformanceCounter ();
	if (SetWaitableTimer (h, &dueTime, 0, nullptr, nullptr, FALSE)) {
		WaitForSingleObjectEx (h, 20, FALSE);
	}
	double actualMs = (double)(SDL_GetPerformanceCounter () - t0) / ticksPerMs;
	g_winrtTimerTestMs = actualMs;
	if (actualMs > 4.0) {
		/* Quantized to 15.625ms by OS/Xbox sandbox: do NOT use for 8.33ms pacing */
		CloseHandle (h);
		g_winrtWaitTimer = nullptr;
	} else {
		g_winrtWaitTimer = h;
	}
	char b[128];
	snprintf (b, sizeof (b), "timer_init hiRes=%d testMs=%.3f", g_winrtWaitTimer ? 1 : 0, actualMs);
	WINRT_FpsLogLine (b);
}

static inline void WINRT_TrackEventForGuideState (const SDL_Event *ev)
{
	if (!ev) return;
	bool prev = g_winrtGuideOverlayOpen;
	unsigned int winEv = 0;
	if (ev->type == SDL_WINDOWEVENT) {
		winEv = (unsigned int)ev->window.event;
		if (ev->window.event == SDL_WINDOWEVENT_FOCUS_LOST || ev->window.event == SDL_WINDOWEVENT_MINIMIZED) {
			g_winrtGuideOverlayOpen = true;
		} else if (ev->window.event == SDL_WINDOWEVENT_FOCUS_GAINED || ev->window.event == SDL_WINDOWEVENT_RESTORED ||
		           ev->window.event == SDL_WINDOWEVENT_SHOWN || ev->window.event == SDL_WINDOWEVENT_EXPOSED) {
			g_winrtGuideOverlayOpen = false;
		}
	} else if (ev->type == SDL_CONTROLLERBUTTONDOWN || ev->type == SDL_CONTROLLERBUTTONUP ||
	           ev->type == SDL_JOYBUTTONDOWN || ev->type == SDL_JOYHATMOTION ||
	           ev->type == SDL_KEYDOWN || ev->type == SDL_MOUSEBUTTONDOWN) {
		g_winrtGuideOverlayOpen = false;
	}
	if (prev != g_winrtGuideOverlayOpen) {
		char b[128];
		snprintf (b, sizeof (b), "guide=%d ev=%u winEv=%u", g_winrtGuideOverlayOpen ? 1 : 0, (unsigned)ev->type, winEv);
		WINRT_FpsLogLine (b);
	}
}
#endif
/* PSYCH_UWP_QPC_120_V8 */
'@
        if (-not $sdlAppText.Contains("#include <system/System.h>")) {
            throw "[Patch Failed] Could not find #include <system/System.h> in $sdlAppCpp"
        }
        $sdlAppText = $sdlAppText.Replace("#include <system/System.h>", $winrtHeaderInject.Trim())

        $newSetFrameRate = @'
	void SDLApplication::SetFrameRate (double frameRate) {

		if (frameRate > 0) {

			framePeriod = 1000.0 / frameRate;

		} else {

			framePeriod = 1000.0;

		}

		#ifdef HX_WINRT
		const int desiredHz = (frameRate >= 115.0) ? 120 : 60;
		const bool hzChanged = (g_winrtDesiredHz != desiredHz);
		g_winrtDesiredHz = desiredHz;
		g_winrtSwapZeroApplied = false;
		g_winrtLastEglSurf = nullptr;
		{
			char b[160];
			snprintf (
				b, sizeof (b),
				"set_fps fr=%.2f per=%.3f desiredHz=%d prevChanged=%d confHz=%d",
				frameRate, framePeriod, desiredHz, hzChanged ? 1 : 0, WINRT_GetConfirmedHdmiHz ()
			);
			WINRT_FpsLogLine (b);
		}
		WINRT_ConfigureAngleSwapChain ();
		if (hzChanged || WINRT_GetConfirmedHdmiHz () != desiredHz) {
			WINRT_RequestRefreshRateEx (desiredHz, hzChanged ? 1 : 0);
		}
		#endif

	}
'@
        $newSdlAppText = [regex]::Replace($sdlAppText, 'void\s+SDLApplication::SetFrameRate\s*\(double\s+frameRate\)\s*\{[\s\S]*?framePeriod\s*=\s*1000\.0;\s*\}\s*\}', $newSetFrameRate.Trim(), 1)
        if ($newSdlAppText -eq $sdlAppText) {
            throw "[Patch Failed] Could not patch SDLApplication::SetFrameRate in $sdlAppCpp"
        }
        $sdlAppText = $newSdlAppText

        $winrtUpdateBlock = @'
	bool SDLApplication::Update () {

		SDL_Event event;
		event.type = -1;

		#ifdef HX_WINRT
		{
			static Uint64 qpcFreq = 0;
			static Uint64 qpcLast = 0;
			static double qpcNext = 0.0;
			static double qpcDeltaCarry = 0.0;
			static Uint64 statWinStart = 0;
			static Uint64 statPrevFrameTick = 0;
			static unsigned int statFrames = 0;
			static double statFrameMsSum = 0.0;
			static double statFrameMsMin = 99999.0;
			static double statFrameMsMax = 0.0;
			static double statWaitMsSum = 0.0;
			static double statUpdMsSum = 0.0;
			static double statUpdMsMax = 0.0;
			static double statRenMsSum = 0.0;
			static double statRenMsMax = 0.0;

			if (qpcFreq == 0) {
				qpcFreq = SDL_GetPerformanceFrequency ();
				if (qpcFreq == 0) qpcFreq = 1000;
				qpcLast = SDL_GetPerformanceCounter ();
				qpcNext = (double)qpcLast;
				statWinStart = qpcLast;
				statPrevFrameTick = qpcLast;
			}

			const double ticksPerMs = (double)qpcFreq / 1000.0;
			WINRT_InitHighResTimerOnce (ticksPerMs);

			while (SDL_PollEvent (&event)) {
				WINRT_TrackEventForGuideState (&event);
				if (event.type == SDL_WINDOWEVENT &&
				    (event.window.event == SDL_WINDOWEVENT_FOCUS_GAINED || event.window.event == SDL_WINDOWEVENT_RESTORED)) {
					qpcLast = SDL_GetPerformanceCounter ();
					qpcNext = (double)qpcLast;
				}
				HandleEvent (&event);
				event.type = -1;
				if (!active)
					return active;
			}

			if (inBackground != g_winrtLastInBackground) {
				g_winrtLastInBackground = inBackground;
				char b[64];
				snprintf (b, sizeof (b), "bg=%d", inBackground ? 1 : 0);
				WINRT_FpsLogLine (b);
			}

			if (inBackground) {
				System::GCEnterBlocking ();
				SDL_Delay (15);
				System::GCExitBlocking ();
				qpcLast = SDL_GetPerformanceCounter ();
				qpcNext = (double)qpcLast;
				statPrevFrameTick = qpcLast;
				return active;
			}

			/* Enforce swapInterval=0 & IDXGIDevice1 MaxFrameLatency=2 so 60/120 FPS never caps at 61 FPS */
			WINRT_ConfigureAngleSwapChain ();

			if (g_winrtDesiredHz > 0 && !g_winrtGuideOverlayOpen &&
			    WINRT_GetConfirmedHdmiHz () != g_winrtDesiredHz &&
			    !WINRT_GetHdmiAttemptsExhausted ()) {
				WINRT_RequestRefreshRateEx (g_winrtDesiredHz, 0);
			}

			const double periodTicks = framePeriod * ticksPerMs;
			Uint64 now = SDL_GetPerformanceCounter ();

			if (g_winrtGuideOverlayOpen) {
				Uint64 wt0 = now;
				System::GCEnterBlocking ();
				SDL_Delay (16);
				System::GCExitBlocking ();
				while (SDL_PollEvent (&event)) {
					WINRT_TrackEventForGuideState (&event);
					HandleEvent (&event);
					event.type = -1;
					if (!active)
						return active;
				}
				now = SDL_GetPerformanceCounter ();
				double waitMs = (double)(now - wt0) / ticksPerMs;
				double elapsedMs = ((double)(now - qpcLast) / ticksPerMs);
				if (elapsedMs < 0.0) elapsedMs = 0.0;
				if (elapsedMs > 250.0) elapsedMs = 250.0;
				qpcLast = now;
				qpcNext = (double)now + periodTicks;
				qpcDeltaCarry = 0.0;
				currentUpdate = SDL_GetTicks ();
				lastUpdate = currentUpdate;
				applicationEvent.type = UPDATE;
				applicationEvent.deltaTime = (int)elapsedMs;
				Uint64 u0 = SDL_GetPerformanceCounter ();
				ApplicationEvent::Dispatch (&applicationEvent);
				Uint64 r0 = SDL_GetPerformanceCounter ();
				RenderEvent::Dispatch (&renderEvent);
				Uint64 r1 = SDL_GetPerformanceCounter ();

				double updMs = (double)(r0 - u0) / ticksPerMs;
				double renMs = (double)(r1 - r0) / ticksPerMs;
				double fmMs = (double)(r1 - statPrevFrameTick) / ticksPerMs;
				statPrevFrameTick = r1;
				statFrames++;
				statFrameMsSum += fmMs;
				if (fmMs < statFrameMsMin) statFrameMsMin = fmMs;
				if (fmMs > statFrameMsMax) statFrameMsMax = fmMs;
				statWaitMsSum += waitMs;
				statUpdMsSum += updMs;
				if (updMs > statUpdMsMax) statUpdMsMax = updMs;
				statRenMsSum += renMs;
				if (renMs > statRenMsMax) statRenMsMax = renMs;
				double winMs = (double)(r1 - statWinStart) / ticksPerMs;
				if (winMs >= 2000.0 && statFrames > 0) {
					double avg = statFrameMsSum / (double)statFrames;
					unsigned long long flSum = 0, flMax = 0; unsigned int flCnt = 0;
					WINRT_TakeFlipStats (&flSum, &flMax, &flCnt);
					double flAvgMs = (flCnt > 0) ? ((double)flSum / ticksPerMs / (double)flCnt) : 0.0;
					double flMaxMs = (double)flMax / ticksPerMs;
					char sb[448];
					snprintf (
						sb, sizeof (sb),
						"stat f=%u avg=%.2f min=%.2f max=%.2f estFps=%.1f | wait=%.2f upd=%.2f(max %.2f) ren=%.2f(max %.2f) flip=%.2f(max %.2f) | per=%.2f tgtHz=%d actHz=%d confHz=%d guide=1 bg=0 hiRes=%d swapOk=%d err=0x%X sdlSi=%d minSi=%d maxSi=%d dxgiHr=0x%lX",
						statFrames, avg, statFrameMsMin, statFrameMsMax, (avg > 0.01 ? 1000.0 / avg : 0.0),
						statWaitMsSum / (double)statFrames,
						statUpdMsSum / (double)statFrames, statUpdMsMax,
						statRenMsSum / (double)statFrames, statRenMsMax,
						flAvgMs, flMaxMs,
						framePeriod, WINRT_TargetRefreshRateHz, WINRT_ActiveRefreshRateHz, WINRT_GetConfirmedHdmiHz (),
						g_winrtWaitTimer ? 1 : 0, g_winrtSwapZeroOk, g_winrtLastEglErr,
						SDL_GL_GetSwapInterval (), g_winrtMinSwapInt, g_winrtMaxSwapInt, (unsigned long)g_winrtDxgiLatHr
					);
					WINRT_FpsLogLine (sb);
					statWinStart = SDL_GetPerformanceCounter ();
					statPrevFrameTick = statWinStart;
					statFrames = 0;
					statFrameMsSum = 0.0; statFrameMsMin = 99999.0; statFrameMsMax = 0.0;
					statWaitMsSum = 0.0; statUpdMsSum = 0.0; statUpdMsMax = 0.0;
					statRenMsSum = 0.0; statRenMsMax = 0.0;
				}
				return active;
			}

			if (qpcNext > (double)now + periodTicks * 2.0) {
				qpcNext = (double)now + periodTicks;
			}

			Uint64 waitStart = now;
			if ((double)now < qpcNext) {
				double remainMs = (qpcNext - (double)now) / ticksPerMs;
				if (g_winrtWaitTimer != nullptr && remainMs > 2.0) {
					double sleepMs = remainMs - 1.3;
					if (sleepMs > 30.0) sleepMs = 30.0;
					LARGE_INTEGER dueTime;
					dueTime.QuadPart = -(LONGLONG)(sleepMs * 10000.0);
					System::GCEnterBlocking ();
					if (SetWaitableTimer (g_winrtWaitTimer, &dueTime, 0, nullptr, nullptr, FALSE)) {
						WaitForSingleObjectEx (g_winrtWaitTimer, 25, FALSE);
					}
					System::GCExitBlocking ();
				} else if (remainMs > 17.0) {
					System::GCEnterBlocking ();
					while ((double)SDL_GetPerformanceCounter () < qpcNext) {
						double r = (qpcNext - (double)SDL_GetPerformanceCounter ()) / ticksPerMs;
						if (r <= 17.0) break;
						SDL_Delay (1);
					}
					System::GCExitBlocking ();
				}

				for (;;) {
					now = SDL_GetPerformanceCounter ();
					double r = (qpcNext - (double)now) / ticksPerMs;
					if (r <= 0.0)
						break;
					if (r > 1.5) {
						SwitchToThread ();
					} else {
						YieldProcessor ();
					}
				}
			}

			now = SDL_GetPerformanceCounter ();
			double waitMs = (double)(now - waitStart) / ticksPerMs;
			double elapsedMs = ((double)(now - qpcLast) / ticksPerMs) + qpcDeltaCarry;
			if (elapsedMs < 0.0) elapsedMs = 0.0;
			if (elapsedMs > 250.0) elapsedMs = 250.0;
			int deltaInt = (int)elapsedMs;
			qpcDeltaCarry = elapsedMs - (double)deltaInt;
			qpcLast = now;

			qpcNext += periodTicks;
			if (qpcNext <= (double)now - periodTicks) {
				qpcNext = (double)now + periodTicks;
			}

			currentUpdate = SDL_GetTicks ();
			lastUpdate = currentUpdate;

			applicationEvent.type = UPDATE;
			applicationEvent.deltaTime = deltaInt;
			Uint64 u0 = SDL_GetPerformanceCounter ();
			ApplicationEvent::Dispatch (&applicationEvent);
			Uint64 r0 = SDL_GetPerformanceCounter ();
			RenderEvent::Dispatch (&renderEvent);
			Uint64 r1 = SDL_GetPerformanceCounter ();

			double updMs = (double)(r0 - u0) / ticksPerMs;
			double renMs = (double)(r1 - r0) / ticksPerMs;
			double fmMs = (double)(r1 - statPrevFrameTick) / ticksPerMs;
			statPrevFrameTick = r1;
			statFrames++;
			statFrameMsSum += fmMs;
			if (fmMs < statFrameMsMin) statFrameMsMin = fmMs;
			if (fmMs > statFrameMsMax) statFrameMsMax = fmMs;
			statWaitMsSum += waitMs;
			statUpdMsSum += updMs;
			if (updMs > statUpdMsMax) statUpdMsMax = updMs;
			statRenMsSum += renMs;
			if (renMs > statRenMsMax) statRenMsMax = renMs;

			double winMs = (double)(r1 - statWinStart) / ticksPerMs;
			if (winMs >= 2000.0 && statFrames > 0) {
				double avg = statFrameMsSum / (double)statFrames;
				unsigned long long flSum = 0, flMax = 0; unsigned int flCnt = 0;
				WINRT_TakeFlipStats (&flSum, &flMax, &flCnt);
				double flAvgMs = (flCnt > 0) ? ((double)flSum / ticksPerMs / (double)flCnt) : 0.0;
				double flMaxMs = (double)flMax / ticksPerMs;
				char sb[448];
				snprintf (
					sb, sizeof (sb),
					"stat f=%u avg=%.2f min=%.2f max=%.2f estFps=%.1f | wait=%.2f upd=%.2f(max %.2f) ren=%.2f(max %.2f) flip=%.2f(max %.2f) | per=%.2f tgtHz=%d actHz=%d confHz=%d guide=0 bg=0 hiRes=%d swapOk=%d err=0x%X sdlSi=%d minSi=%d maxSi=%d dxgiHr=0x%lX",
					statFrames, avg, statFrameMsMin, statFrameMsMax, (avg > 0.01 ? 1000.0 / avg : 0.0),
					statWaitMsSum / (double)statFrames,
					statUpdMsSum / (double)statFrames, statUpdMsMax,
					statRenMsSum / (double)statFrames, statRenMsMax,
					flAvgMs, flMaxMs,
					framePeriod, WINRT_TargetRefreshRateHz, WINRT_ActiveRefreshRateHz, WINRT_GetConfirmedHdmiHz (),
					g_winrtWaitTimer ? 1 : 0, g_winrtSwapZeroOk, g_winrtLastEglErr,
					SDL_GL_GetSwapInterval (), g_winrtMinSwapInt, g_winrtMaxSwapInt, (unsigned long)g_winrtDxgiLatHr
				);
				WINRT_FpsLogLine (sb);
				statWinStart = SDL_GetPerformanceCounter ();
				statPrevFrameTick = statWinStart;
				statFrames = 0;
				statFrameMsSum = 0.0; statFrameMsMin = 99999.0; statFrameMsMax = 0.0;
				statWaitMsSum = 0.0; statUpdMsSum = 0.0; statUpdMsMax = 0.0;
				statRenMsSum = 0.0; statRenMsMax = 0.0;
			}
			return active;
		}
		#endif
'@
        $newSdlAppText = [regex]::Replace(
            $sdlAppText,
            'bool\s+SDLApplication::Update\s*\(\)\s*\{\s*SDL_Event\s+event;\s*event\.type\s*=\s*-1;',
            $winrtUpdateBlock.Trim(),
            1
        )
        if ($newSdlAppText -eq $sdlAppText) {
            throw "[Patch Failed] Could not patch SDLApplication::Update in $sdlAppCpp"
        }
        $sdlAppText = $newSdlAppText
        if (-not $sdlAppText.Contains("PSYCH_UWP_QPC_120_V8") -or -not $sdlAppText.Contains("WINRT_ConfigureAngleSwapChain") -or -not $sdlAppText.Contains("stat f=%u avg=%.2f")) {
            throw "[Patch Failed] Incomplete V8 injection in $sdlAppCpp"
        }
        [System.IO.File]::WriteAllText($sdlAppCpp, $sdlAppText, [System.Text.UTF8Encoding]::new($false))
        Write-Host "[Patched] $sdlAppCpp -> V8 verified eglSwapInterval(0) + ANGLE latency=3 + flip split stats + 2s xbox_fps_debug.log"
    }
}

# 6f. Patch SDL_winrtkeyboard.cpp:
#     Filter out Windows::System::VirtualKey::Gamepad* (195..218) and Navigation* (136..143)
#     from CoreWindow KeyDown/KeyUp so Xbox controller presses don't synthesize fake keyboard keys!
$sdlWinrtKbdCpp = Join-Path $limeRoot "project\lib\sdl\src\video\winrt\SDL_winrtkeyboard.cpp"
if (Test-Path $sdlWinrtKbdCpp) {
    $kbdText = [System.IO.File]::ReadAllText($sdlWinrtKbdCpp)
    if (-not $kbdText.Contains("vk >= 195 && vk <= 218")) {
        $oldKeyLine = 'SDL_Scancode sdlScancode = WINRT_TranslateKeycode((int)args->VirtualKey, args->KeyStatus.ScanCode);'
        $newKeyLine = @'
const int vk = (int)args->VirtualKey;
    if ((vk >= 195 && vk <= 218) || (vk >= 136 && vk <= 143)) { return; }
    if (args->KeyStatus.ScanCode == 0) {
        try {
            auto pads = Windows::Gaming::Input::Gamepad::Gamepads;
            if (pads != nullptr && pads->Size > 0) { return; }
        } catch (...) {}
    }
    SDL_Scancode sdlScancode = WINRT_TranslateKeycode(vk, args->KeyStatus.ScanCode);
'@
        $kbdText = $kbdText.Replace($oldKeyLine, $newKeyLine.Trim())
        [System.IO.File]::WriteAllText($sdlWinrtKbdCpp, $kbdText, [System.Text.UTF8Encoding]::new($false))
        Write-Host "[Patched] $sdlWinrtKbdCpp -> filtered VirtualKey::Gamepad* and ScanCode==0 ghost keyboard events"
    }
}

# 7. Patch HXCPP msvc-toolchain.xml:
#    - Ensure /ZW uses /MD dynamic UWP CRT
#    - Link WindowsApp.lib instead of desktop user32.lib/kernel32.lib so Xbox Series OS loads API sets cleanly
$msvcToolchain = Join-Path $hxcppRoot "toolchain\msvc-toolchain.xml"
if (Test-Path $msvcToolchain) {
    $tcText = [System.IO.File]::ReadAllText($msvcToolchain)
    $modified = $false

    if ($tcText.Contains('<set name="ABI" value="-ZW" unless="ABI" />')) {
        $tcText = $tcText.Replace('<set name="ABI" value="-ZW" unless="ABI" />', '<set name="ABI" value="-ZW -MD" unless="ABI" />')
        $modified = $true
    }

    $winrtLinkerPattern = '(<linker id="exe" exe="link\.exe" if="winrt">[\s\S]*?)<flag value="user32\.lib"/>'
    if ($tcText -match $winrtLinkerPattern) {
        $uwpLinkerFlags = @(
            '<flag value="WindowsApp.lib"/>',
            '  <flag value="-NODEFAULTLIB:kernel32.lib"/>',
            '  <flag value="-NODEFAULTLIB:user32.lib"/>',
            '  <flag value="-NODEFAULTLIB:gdi32.lib"/>',
            '  <flag value="-NODEFAULTLIB:winspool.lib"/>',
            '  <flag value="-NODEFAULTLIB:comdlg32.lib"/>',
            '  <flag value="-NODEFAULTLIB:advapi32.lib"/>',
            '  <flag value="-NODEFAULTLIB:shell32.lib"/>',
            '  <flag value="-NODEFAULTLIB:ole32.lib"/>',
            '  <flag value="-NODEFAULTLIB:oleaut32.lib"/>',
            '  <flag value="-NODEFAULTLIB:uuid.lib"/>'
        ) -join "`r`n"
        $tcText = [regex]::Replace($tcText, $winrtLinkerPattern, "`$1$uwpLinkerFlags")
        $modified = $true
    }

    if ($modified) {
        [System.IO.File]::WriteAllText($msvcToolchain, $tcText, [System.Text.UTF8Encoding]::new($false))
        Write-Host "[Patched] $msvcToolchain -> configured UWP /ZW -MD & WindowsApp.lib Xbox linker"
    }
}

# 8. Patch HXCPP msvc-winrt64-setup.bat so VS2022 always resolves platform.winmd and Windows.winmd
$winrtSetupBat = Join-Path $hxcppRoot "toolchain\msvc-winrt64-setup.bat"
if (Test-Path $winrtSetupBat) {
    $batText = [System.IO.File]::ReadAllText($winrtSetupBat)
    if (-not $batText.Contains("UnionMetadata")) {
        $oldLibPath = '@set "LIBPATH=%VCTOOLSINSTALLDIR%lib\x86\store\references;!LIBPATH!"'
        $newLibPath = '@set "LIBPATH=%VCTOOLSINSTALLDIR%lib\x64\store\references;%VCTOOLSINSTALLDIR%lib\x86\store\references;%WindowsSdkDir%UnionMetadata\%WindowsSDKVersion%;%WindowsSdkDir%UnionMetadata;!LIBPATH!"'
        if ($batText.Contains($oldLibPath)) {
            $batText = $batText.Replace($oldLibPath, $newLibPath)
            [System.IO.File]::WriteAllText($winrtSetupBat, $batText, [System.Text.UTF8Encoding]::new($false))
            Write-Host "[Patched] $winrtSetupBat -> added x64 store references & UnionMetadata to LIBPATH"
        }
    }
}

# 8b. Patch Lime SDL_rwops.c on WinRT:
#     Enable Direct-USB <fileapifromapp.h> CreateFile2FromAppW + broker fallback + 64KB buffered FILE* in SDL_RWFromFile
#     so BitmapData.fromFile, Image.fromFile, Sound.fromFile, VorbisFile.fromFile (streaming .ogg),
#     and Font.fromFile read directly from USB drives (<USB>:/xbox/mods/...) at native PC speed!
$sdlRwopsC = Join-Path $limeRoot "project\lib\sdl\src\file\SDL_rwops.c"
if (Test-Path $sdlRwopsC) {
    $rwText = [System.IO.File]::ReadAllText($sdlRwopsC)
    if ($rwText.Contains("PSYCH_UWP_RWOPS_FROMAPP") -and -not $rwText.Contains("PSYCH_UWP_RWOPS_FROMAPP_V3")) {
        if (Test-Path (Join-Path $limeRoot ".git")) {
            & git -C $limeRoot checkout -- "project/lib/sdl/src/file/SDL_rwops.c"
            Write-Host "[Reset] Restored clean SDL_rwops.c from git before applying V3 patch"
            $rwText = [System.IO.File]::ReadAllText($sdlRwopsC)
        }
    }
    if (-not $rwText.Contains("PSYCH_UWP_RWOPS_FROMAPP_V3")) {
        $winrtRwHelper = @'
#ifdef __WINRT__
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <Windows.h>
#include <fileapifromapp.h>
#include <io.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>

extern void* (*g_psych_uwp_broker_open_fn)(const wchar_t*, unsigned long, unsigned long, unsigned long);

/* PSYCH_UWP_RWOPS_FROMAPP_V3 */
static FILE *
winrt_open_fromapp_fp(const char *file, const char *mode)
{
    FILE *fp = NULL;
    wchar_t wmode[16];
    wchar_t stackPath[520];
    wchar_t *wpath = stackPath;
    int wlen = 0;
    int mlen = 0;
    int i = 0;
    DWORD access = GENERIC_READ;
    DWORD disp = OPEN_EXISTING;
    int osfFlags = _O_RDONLY;
    int hasW = 0, hasA = 0, hasPlus = 0, hasB = 0;
    CREATEFILE2_EXTENDED_PARAMETERS ext;
    HANDLE hFile = INVALID_HANDLE_VALUE;
    int fd = -1;
    static const DWORD shareAttempts[3] = {
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        FILE_SHARE_READ | FILE_SHARE_WRITE,
        FILE_SHARE_READ
    };

    if (!file || !*file || !mode || !*mode) {
        return NULL;
    }

    fopen_s(&fp, file, mode);
    if (fp != NULL) {
        return fp;
    }

    mlen = MultiByteToWideChar(CP_UTF8, 0, mode, -1, wmode, 16);
    if (mlen <= 0) {
        return NULL;
    }

    wlen = MultiByteToWideChar(CP_UTF8, 0, file, -1, NULL, 0);
    if (wlen <= 0) {
        return NULL;
    }
    if (wlen > 512) {
        wpath = (wchar_t *)SDL_malloc((size_t)wlen * sizeof(wchar_t));
        if (!wpath) {
            return NULL;
        }
    }
    MultiByteToWideChar(CP_UTF8, 0, file, -1, wpath, wlen);
    for (i = 0; wpath[i] != 0; ++i) {
        if (wpath[i] == L'/') {
            wpath[i] = L'\\';
        }
    }

    if (_wfopen_s(&fp, wpath, wmode) == 0 && fp != NULL) {
        if (wpath != stackPath) {
            SDL_free(wpath);
        }
        return fp;
    }

    for (i = 0; wmode[i] != 0; ++i) {
        if (wmode[i] == L'w') hasW = 1;
        else if (wmode[i] == L'a') hasA = 1;
        else if (wmode[i] == L'+') hasPlus = 1;
        else if (wmode[i] == L'b') hasB = 1;
    }
    if (hasW) {
        access = hasPlus ? (GENERIC_READ | GENERIC_WRITE) : GENERIC_WRITE;
        disp = CREATE_ALWAYS;
        osfFlags = hasPlus ? _O_RDWR : _O_WRONLY;
    } else if (hasA) {
        access = (GENERIC_READ | GENERIC_WRITE);
        disp = OPEN_ALWAYS;
        osfFlags = (hasPlus ? _O_RDWR : _O_WRONLY) | _O_APPEND;
    } else if (hasPlus) {
        access = (GENERIC_READ | GENERIC_WRITE);
        disp = OPEN_EXISTING;
        osfFlags = _O_RDWR;
    }
    osfFlags |= (hasB ? _O_BINARY : _O_TEXT);

    memset(&ext, 0, sizeof(ext));
    ext.dwSize = sizeof(ext);
    ext.dwFileAttributes = FILE_ATTRIBUTE_NORMAL;
    ext.dwFileFlags = FILE_FLAG_SEQUENTIAL_SCAN;

    DWORD lastErr = ERROR_SUCCESS;
    hFile = CreateFile2FromAppW(wpath, access, shareAttempts[0], disp, &ext);
    lastErr = (hFile == INVALID_HANDLE_VALUE) ? GetLastError() : ERROR_SUCCESS;
    for (i = 1; i < 3 && hFile == INVALID_HANDLE_VALUE && (lastErr == ERROR_SHARING_VIOLATION || lastErr == ERROR_ACCESS_DENIED); ++i) {
        hFile = CreateFile2FromAppW(wpath, access, shareAttempts[i], disp, &ext);
        lastErr = (hFile == INVALID_HANDLE_VALUE) ? GetLastError() : ERROR_SUCCESS;
    }
    if (hFile == INVALID_HANDLE_VALUE && lastErr == ERROR_ACCESS_DENIED && g_psych_uwp_broker_open_fn != NULL) {
        hFile = (HANDLE)g_psych_uwp_broker_open_fn(wpath, (unsigned long)access, (unsigned long)FILE_SHARE_READ, (unsigned long)disp);
    }
    if (wpath != stackPath) {
        SDL_free(wpath);
    }
    if (hFile == INVALID_HANDLE_VALUE) {
        return NULL;
    }

    fd = _open_osfhandle((intptr_t)hFile, osfFlags);
    if (fd == -1) {
        CloseHandle(hFile);
        return NULL;
    }
    fp = _wfdopen(fd, wmode);
    if (!fp) {
        _close(fd);
        return NULL;
    }
    if (!hasW && !hasA && !hasPlus) {
        setvbuf(fp, NULL, _IOFBF, 65536);
    }
    return fp;
}
#endif
'@
        $rwIncludeAnchor = '#include "SDL_rwops.h"'
        if (-not $rwText.Contains($rwIncludeAnchor)) {
            throw "Could not find SDL_rwops.h anchor in $sdlRwopsC"
        }
        $rwText = $rwText.Replace($rwIncludeAnchor, "$rwIncludeAnchor`r`n$winrtRwHelper")

        $oldWinrtOpen = '(?s)#elif\s+__WINRT__\s+FILE\s*\*fp\s*=\s*NULL;\s+fopen_s\(&fp,\s*file,\s*mode\);'
        $newWinrtOpen = "#elif __WINRT__`r`n        FILE *fp = winrt_open_fromapp_fp(file, mode);"
        if ($rwText -notmatch $oldWinrtOpen) {
            throw "Could not locate __WINRT__ fopen_s block in $sdlRwopsC"
        }
        $rwText = [regex]::Replace($rwText, $oldWinrtOpen, $newWinrtOpen, 1)
        [System.IO.File]::WriteAllText($sdlRwopsC, $rwText, [System.Text.UTF8Encoding]::new($false))
        Write-Host "[Patched] $sdlRwopsC -> enabled Direct-USB CreateFile2FromAppW + broker fallback + 64KB buffer in SDL_RWFromFile"
    }
}

# 8c. Patch Lime SDLSystem.cpp on WinRT:
#     lime::fopen() uses _wfopen() inside #ifdef HX_WINDOWS, which affects HX_WINRT too!
#     Route lime::fopen() through lime_winrt_wfopen_fromapp (CreateFile2FromAppW + broker fallback + 64KB buffer)
#     and define the shared g_psych_uwp_broker_open_fn hook inside liblime-19.lib.
$sdlSystemCpp = Join-Path $limeRoot "project\src\backend\sdl\SDLSystem.cpp"
if (Test-Path $sdlSystemCpp) {
    $sysLimeText = [System.IO.File]::ReadAllText($sdlSystemCpp)
    if ($sysLimeText.Contains("PSYCH_UWP_SDLSYSTEM_FROMAPP") -and -not $sysLimeText.Contains("PSYCH_UWP_SDLSYSTEM_FROMAPP_V2")) {
        if (Test-Path (Join-Path $limeRoot ".git")) {
            & git -C $limeRoot checkout -- "project/src/backend/sdl/SDLSystem.cpp"
            Write-Host "[Reset] Restored clean SDLSystem.cpp from git before applying V2 patch"
            $sysLimeText = [System.IO.File]::ReadAllText($sdlSystemCpp)
        }
    }
    if (-not $sysLimeText.Contains("PSYCH_UWP_SDLSYSTEM_FROMAPP_V2")) {
        $sysLimeAnchor = '#include <system/System.h>'
        if (-not $sysLimeText.Contains($sysLimeAnchor)) {
            throw "Could not locate #include <system/System.h> in $sdlSystemCpp"
        }
        $sysLimeHelper = @'
#include <system/System.h>
#ifdef HX_WINRT
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <Windows.h>
#include <fileapifromapp.h>
#include <io.h>
#include <fcntl.h>

extern "C" {
typedef void* (*PsychUwpBrokerOpenHandleFn)(const wchar_t*, unsigned long, unsigned long, unsigned long);
PsychUwpBrokerOpenHandleFn g_psych_uwp_broker_open_fn = nullptr;
}

/* PSYCH_UWP_SDLSYSTEM_FROMAPP_V2 */
static FILE* lime_winrt_wfopen_fromapp(const wchar_t* wpath, const wchar_t* wmode)
{
    if (!wpath || !*wpath || !wmode || !*wmode) return NULL;
    FILE* fp = ::_wfopen(wpath, wmode);
    if (fp != NULL) return fp;

    std::wstring norm(wpath);
    for (size_t i = 0; i < norm.size(); ++i) {
        if (norm[i] == L'/') norm[i] = L'\\';
    }

    DWORD access = GENERIC_READ;
    DWORD disp = OPEN_EXISTING;
    int osfFlags = _O_RDONLY;
    bool hasW = false, hasA = false, hasPlus = false, hasB = false;
    for (const wchar_t* p = wmode; *p; ++p) {
        if (*p == L'w') hasW = true;
        else if (*p == L'a') hasA = true;
        else if (*p == L'+') hasPlus = true;
        else if (*p == L'b') hasB = true;
    }
    if (hasW) {
        access = hasPlus ? (GENERIC_READ | GENERIC_WRITE) : GENERIC_WRITE;
        disp = CREATE_ALWAYS;
        osfFlags = hasPlus ? _O_RDWR : _O_WRONLY;
    } else if (hasA) {
        access = (GENERIC_READ | GENERIC_WRITE);
        disp = OPEN_ALWAYS;
        osfFlags = (hasPlus ? _O_RDWR : _O_WRONLY) | _O_APPEND;
    } else if (hasPlus) {
        access = (GENERIC_READ | GENERIC_WRITE);
        disp = OPEN_EXISTING;
        osfFlags = _O_RDWR;
    }
    osfFlags |= (hasB ? _O_BINARY : _O_TEXT);

    CREATEFILE2_EXTENDED_PARAMETERS ext = {};
    ext.dwSize = sizeof(ext);
    ext.dwFileAttributes = FILE_ATTRIBUTE_NORMAL;
    ext.dwFileFlags = FILE_FLAG_SEQUENTIAL_SCAN;

    static const DWORD shareAttempts[3] = {
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        FILE_SHARE_READ | FILE_SHARE_WRITE,
        FILE_SHARE_READ
    };
    HANDLE hFile = CreateFile2FromAppW(norm.c_str(), access, shareAttempts[0], disp, &ext);
    DWORD lastErr = (hFile == INVALID_HANDLE_VALUE) ? GetLastError() : ERROR_SUCCESS;
    for (int i = 1; i < 3 && hFile == INVALID_HANDLE_VALUE && (lastErr == ERROR_SHARING_VIOLATION || lastErr == ERROR_ACCESS_DENIED); ++i) {
        hFile = CreateFile2FromAppW(norm.c_str(), access, shareAttempts[i], disp, &ext);
        lastErr = (hFile == INVALID_HANDLE_VALUE) ? GetLastError() : ERROR_SUCCESS;
    }
    if (hFile == INVALID_HANDLE_VALUE && lastErr == ERROR_ACCESS_DENIED && g_psych_uwp_broker_open_fn != nullptr) {
        hFile = (HANDLE)g_psych_uwp_broker_open_fn(norm.c_str(), (unsigned long)access, (unsigned long)FILE_SHARE_READ, (unsigned long)disp);
    }
    if (hFile == INVALID_HANDLE_VALUE) {
        return NULL;
    }

    int fd = _open_osfhandle((intptr_t)hFile, osfFlags);
    if (fd == -1) {
        CloseHandle(hFile);
        return NULL;
    }
    fp = _wfdopen(fd, wmode);
    if (!fp) {
        _close(fd);
        return NULL;
    }
    if (!hasW && !hasA && !hasPlus) {
        setvbuf(fp, NULL, _IOFBF, 65536);
    }
    return fp;
}
#endif
'@
        $sysLimeText = $sysLimeText.Replace($sysLimeAnchor, $sysLimeHelper.Trim())

        $wfopenCallPattern = 'result\s*=\s*::_wfopen\s*\(\s*wfilename->c_str\s*\(\s*\)\s*,\s*wmode->c_str\s*\(\s*\)\s*\)\s*;'
        if ($sysLimeText -notmatch $wfopenCallPattern) {
            throw "Could not locate ::_wfopen(wfilename->c_str(), wmode->c_str()) in $sdlSystemCpp"
        }
        $wfopenCallReplacement = @'
#ifdef HX_WINRT
		result = lime_winrt_wfopen_fromapp (wfilename->c_str(), wmode->c_str());
		#else
		result = ::_wfopen (wfilename->c_str(), wmode->c_str());
		#endif
'@
        $sysLimeText = [regex]::Replace($sysLimeText, $wfopenCallPattern, $wfopenCallReplacement.Trim(), 1)
        [System.IO.File]::WriteAllText($sdlSystemCpp, $sysLimeText, [System.Text.UTF8Encoding]::new($false))
        Write-Host "[Patched] $sdlSystemCpp -> enabled Direct-USB CreateFile2FromAppW + broker fallback in lime::fopen"
    }
}

# 8d. Patch Lime Font.cpp on WinRT:
#     Read font files from lime::fopen() -> FILE_HANDLE* into memory and use FT_New_Memory_Face()
#     instead of FT_New_Face() (which uses unpatched FreeType fopen() and fails on Xbox USB paths).
$limeFontCpp = Join-Path $limeRoot "project\src\text\Font.cpp"
if (Test-Path $limeFontCpp) {
    $fontText = [System.IO.File]::ReadAllText($limeFontCpp)
    if (-not $fontText.Contains("PSYCH_UWP_FONT_MEMORY_FACE")) {
        $fontBlockPattern = '(?s)if\s*\(\s*file->isFile\s*\(\s*\)\s*\)\s*\{\s*error\s*=\s*FT_New_Face\s*\(\s*library,\s*resource->path,\s*faceIndex,\s*&face\s*\);\s*\}\s*else\s*\{\s*Bytes\s+data;\s*data\.ReadFile\s*\(\s*resource->path\s*\);\s*faceMemory\s*=\s*\(unsigned\s+char\*\)\s*malloc\s*\(\s*data\.length\s*\);\s*memcpy\s*\(\s*faceMemory,\s*data\.b,\s*data\.length\s*\);\s*lime::fclose\s*\(\s*file\s*\);\s*file\s*=\s*0;\s*error\s*=\s*FT_New_Memory_Face\s*\(\s*library,\s*faceMemory,\s*data\.length,\s*faceIndex,\s*&face\s*\);\s*\}'
        if ($fontText -notmatch $fontBlockPattern) {
            throw "Could not locate file->isFile() / FT_New_Face block in $limeFontCpp"
        }
        $fontBlockReplacement = @'
/* PSYCH_UWP_FONT_MEMORY_FACE */
					#ifdef HX_WINRT
					lime::fseek (file, 0, SEEK_END);
					long fontSize = lime::ftell (file);
					lime::fseek (file, 0, SEEK_SET);
					if (fontSize > 0) {
						faceMemory = (unsigned char*)malloc ((size_t)fontSize);
						if (faceMemory) {
							size_t readLen = lime::fread (faceMemory, 1, (size_t)fontSize, file);
							lime::fclose (file);
							file = 0;
							if (readLen == (size_t)fontSize) {
								error = FT_New_Memory_Face (library, faceMemory, (FT_Long)readLen, faceIndex, &face);
							} else {
								free (faceMemory);
								faceMemory = NULL;
								error = 1;
							}
						} else {
							lime::fclose (file);
							file = 0;
							error = 1;
						}
					} else {
						lime::fclose (file);
						file = 0;
						error = 1;
					}
					#else
					if (file->isFile ()) {

						error = FT_New_Face (library, resource->path, faceIndex, &face);

					} else {

						Bytes data;
						data.ReadFile (resource->path);
						faceMemory = (unsigned char*)malloc (data.length);
						memcpy (faceMemory, data.b, data.length);

						lime::fclose (file);
						file = 0;

						error = FT_New_Memory_Face (library, faceMemory, data.length, faceIndex, &face);

					}
					#endif
'@
        $fontText = [regex]::Replace($fontText, $fontBlockPattern, $fontBlockReplacement.Trim(), 1)
        [System.IO.File]::WriteAllText($limeFontCpp, $fontText, [System.Text.UTF8Encoding]::new($false))
        Write-Host "[Patched] $limeFontCpp -> enabled FT_New_Memory_Face from lime::fopen on WinRT"
    }
}

# 9. Build pure ANSI C Lua 5.1.5 static library (lua51-uwp64.lib) + bit/jit compat for linc_luajit on winrt
#    (Xbox UWP forbids LuaJIT's dynamic RWX codegen pages, while standard ANSI C Lua 5.1 runs 100% natively!)
$lincLuaRoot = $null
try {
    $lincLuaRoot = Get-HaxelibPath "linc_luajit"
} catch {
    Write-Host "linc_luajit not installed; skipping UWP Lua 5.1.5 build."
}

if ($lincLuaRoot -and (Test-Path $lincLuaRoot)) {
    Write-Host "linc_luajit root: $lincLuaRoot"
    $uwpLuaDir = Join-Path $lincLuaRoot "lib\lua_uwp51"
    $uwpLuaLibDir = Join-Path $lincLuaRoot "lib\lua\lib\WinRT64"
    $uwpLuaLib = Join-Path $uwpLuaLibDir "lua51-uwp64.lib"

    $existingCompatC = Join-Path $uwpLuaDir "lua-5.1.5\src\luajit_uwp_compat.c"
    $needsLuaBuild = (-not (Test-Path $uwpLuaLib)) -or (-not (Test-Path $existingCompatC)) -or (-not ([System.IO.File]::ReadAllText($existingCompatC)).Contains("lua_uwp_fopen_v3"))
    if ($needsLuaBuild) {
        if (Test-Path (Join-Path $uwpLuaDir "lua-5.1.5")) {
            Remove-Item -Recurse -Force (Join-Path $uwpLuaDir "lua-5.1.5")
        }
        if (Test-Path (Join-Path $uwpLuaDir "obj64")) {
            Remove-Item -Recurse -Force (Join-Path $uwpLuaDir "obj64")
        }
        New-Item -ItemType Directory -Force -Path $uwpLuaDir | Out-Null
        New-Item -ItemType Directory -Force -Path $uwpLuaLibDir | Out-Null

        $luaTgz = Join-Path $uwpLuaDir "lua-5.1.5.tar.gz"
        $downloadedLua = (Test-Path $luaTgz) -and ((Get-Item $luaTgz).Length -gt 100000)
        if (-not $downloadedLua) {
            foreach ($luaUrl in @(
                "https://www.lua.org/ftp/lua-5.1.5.tar.gz",
                "https://mirrors.kernel.org/slackware/slackware64-14.2/source/d/lua/lua-5.1.5.tar.gz"
            )) {
                try {
                    Invoke-WebRequest -Uri $luaUrl -UseBasicParsing -OutFile $luaTgz
                    if ((Test-Path $luaTgz) -and ((Get-Item $luaTgz).Length -gt 100000)) {
                        $downloadedLua = $true
                        break
                    }
                } catch {}
            }
        }
        if (-not $downloadedLua) {
            throw "Failed to download lua-5.1.5.tar.gz"
        }

        & tar -xzf $luaTgz -C $uwpLuaDir
        $luaSrc = Join-Path $uwpLuaDir "lua-5.1.5\src"

        # Provide lua.hpp in lua-5.1.5/src for linc_lua.h / linc_lua.cpp
        $luaHpp = @'
extern "C" {
#include "lua.h"
#include "lualib.h"
#include "lauxlib.h"
}
'@
        [System.IO.File]::WriteAllText((Join-Path $luaSrc "lua.hpp"), $luaHpp, [System.Text.UTF8Encoding]::new($false))

        # Patch lua.h with LUAJIT_VERSION and LuaJIT compat declarations
        $luaHPath = Join-Path $luaSrc "lua.h"
        $luaH = [System.IO.File]::ReadAllText($luaHPath)
        if (-not $luaH.Contains("LUAJIT_VERSION")) {
            $luaH = $luaH.Replace('#define LUA_RELEASE	"Lua 5.1.5"', "#define LUA_RELEASE`t`"Lua 5.1.5`"`r`n#define LUAJIT_VERSION`t`"Lua 5.1.5 (UWP)`"")
            [System.IO.File]::WriteAllText($luaHPath, $luaH, [System.Text.UTF8Encoding]::new($false))
        }

        # Patch lualib.h with luaopen_bit / luaopen_jit / luaopen_ffi declarations
        $lualibHPath = Join-Path $luaSrc "lualib.h"
        $lualibH = [System.IO.File]::ReadAllText($lualibHPath)
        if (-not $lualibH.Contains("luaopen_bit")) {
            $extraOpen = @'
#define LUA_BITLIBNAME	"bit"
LUALIB_API int (luaopen_bit) (lua_State *L);
#define LUA_JITLIBNAME	"jit"
LUALIB_API int (luaopen_jit) (lua_State *L);
LUALIB_API int (luaopen_ffi) (lua_State *L);
'@
            $lualibH = $lualibH.Replace("#ifndef lua_assert", "$extraOpen`r`n#ifndef lua_assert")
            [System.IO.File]::WriteAllText($lualibHPath, $lualibH, [System.Text.UTF8Encoding]::new($false))
        }

        # Patch lauxlib.h with LuaJIT 5.2-compat declarations
        $lauxHPath = Join-Path $luaSrc "lauxlib.h"
        $lauxH = [System.IO.File]::ReadAllText($lauxHPath)
        if (-not $lauxH.Contains("luaL_traceback")) {
            $extraAux = @'
LUALIB_API int (luaL_fileresult) (lua_State *L, int stat, const char *fname);
LUALIB_API int (luaL_execresult) (lua_State *L, int stat);
LUALIB_API int (luaL_loadfilex) (lua_State *L, const char *filename, const char *mode);
LUALIB_API int (luaL_loadbufferx) (lua_State *L, const char *buff, size_t sz, const char *name, const char *mode);
LUALIB_API void (luaL_traceback) (lua_State *L, lua_State *L1, const char *msg, int level);
'@
            $lauxH = $lauxH.Replace("#endif", "$extraAux`r`n#endif")
            [System.IO.File]::WriteAllText($lauxHPath, $lauxH, [System.Text.UTF8Encoding]::new($false))
        }

        # Patch loslib.c to avoid banned desktop system() / tmpnam()
        $loslibPath = Join-Path $luaSrc "loslib.c"
        $loslib = [System.IO.File]::ReadAllText($loslibPath)
        $loslib = $loslib.Replace("lua_pushinteger(L, system(luaL_optstring(L, 1, NULL)));", "lua_pushinteger(L, -1);")
        $loslib = $loslib.Replace("err = (lua_tmpnam(buff, err) != 0);", "strcpy(buff, `"lua_uwp_tmp`"); err = 0;")
        [System.IO.File]::WriteAllText($loslibPath, $loslib, [System.Text.UTF8Encoding]::new($false))

        # Add luajit_uwp_compat.c implementing bit.*, jit.*, luaL_* helpers, and Direct-USB lua_uwp_fopen
        $compatC = @'
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <Windows.h>
#include <fileapifromapp.h>
#include <io.h>
#include <fcntl.h>
#include <stdlib.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#define LUA_LIB
#include "lua.h"
#include "lauxlib.h"
#include "lualib.h"

/* lua_uwp_fopen_v3 */
extern void* (*g_psych_uwp_broker_open_fn)(const wchar_t*, unsigned long, unsigned long, unsigned long);

FILE *lua_uwp_fopen(const char *filename, const char *mode) {
    FILE *fp = NULL;
    wchar_t wmode[16];
    wchar_t stackPath[520];
    wchar_t *wpath = stackPath;
    int wlen = 0, mlen = 0, i = 0;
    DWORD access = GENERIC_READ, disp = OPEN_EXISTING;
    int osfFlags = _O_RDONLY;
    int hasW = 0, hasA = 0, hasPlus = 0, hasB = 0;
    CREATEFILE2_EXTENDED_PARAMETERS ext;
    HANDLE hFile = INVALID_HANDLE_VALUE;
    int fd = -1;
    static const DWORD shareAttempts[3] = {
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        FILE_SHARE_READ | FILE_SHARE_WRITE,
        FILE_SHARE_READ
    };

    if (!filename || !*filename || !mode || !*mode) return NULL;
    fp = fopen(filename, mode);
    if (fp != NULL) return fp;

    mlen = MultiByteToWideChar(CP_UTF8, 0, mode, -1, wmode, 16);
    if (mlen <= 0) return NULL;
    wlen = MultiByteToWideChar(CP_UTF8, 0, filename, -1, NULL, 0);
    if (wlen <= 0) return NULL;
    if (wlen > 512) {
        wpath = (wchar_t *)malloc((size_t)wlen * sizeof(wchar_t));
        if (!wpath) return NULL;
    }
    MultiByteToWideChar(CP_UTF8, 0, filename, -1, wpath, wlen);
    for (i = 0; wpath[i] != 0; ++i) {
        if (wpath[i] == L'/') wpath[i] = L'\\';
    }
    fp = _wfopen(wpath, wmode);
    if (fp != NULL) {
        if (wpath != stackPath) free(wpath);
        return fp;
    }

    for (i = 0; wmode[i] != 0; ++i) {
        if (wmode[i] == L'w') hasW = 1;
        else if (wmode[i] == L'a') hasA = 1;
        else if (wmode[i] == L'+') hasPlus = 1;
        else if (wmode[i] == L'b') hasB = 1;
    }
    if (hasW) {
        access = hasPlus ? (GENERIC_READ | GENERIC_WRITE) : GENERIC_WRITE;
        disp = CREATE_ALWAYS;
        osfFlags = hasPlus ? _O_RDWR : _O_WRONLY;
    } else if (hasA) {
        access = (GENERIC_READ | GENERIC_WRITE);
        disp = OPEN_ALWAYS;
        osfFlags = (hasPlus ? _O_RDWR : _O_WRONLY) | _O_APPEND;
    } else if (hasPlus) {
        access = (GENERIC_READ | GENERIC_WRITE);
        disp = OPEN_EXISTING;
        osfFlags = _O_RDWR;
    }
    osfFlags |= (hasB ? _O_BINARY : _O_TEXT);

    memset(&ext, 0, sizeof(ext));
    ext.dwSize = sizeof(ext);
    ext.dwFileAttributes = FILE_ATTRIBUTE_NORMAL;
    ext.dwFileFlags = FILE_FLAG_SEQUENTIAL_SCAN;
    DWORD lastErr = ERROR_SUCCESS;
    hFile = CreateFile2FromAppW(wpath, access, shareAttempts[0], disp, &ext);
    lastErr = (hFile == INVALID_HANDLE_VALUE) ? GetLastError() : ERROR_SUCCESS;
    for (i = 1; i < 3 && hFile == INVALID_HANDLE_VALUE && (lastErr == ERROR_SHARING_VIOLATION || lastErr == ERROR_ACCESS_DENIED); ++i) {
        hFile = CreateFile2FromAppW(wpath, access, shareAttempts[i], disp, &ext);
        lastErr = (hFile == INVALID_HANDLE_VALUE) ? GetLastError() : ERROR_SUCCESS;
    }
    if (hFile == INVALID_HANDLE_VALUE && lastErr == ERROR_ACCESS_DENIED && g_psych_uwp_broker_open_fn != NULL) {
        hFile = (HANDLE)g_psych_uwp_broker_open_fn(wpath, (unsigned long)access, (unsigned long)FILE_SHARE_READ, (unsigned long)disp);
    }
    if (wpath != stackPath) free(wpath);
    if (hFile == INVALID_HANDLE_VALUE) return NULL;

    fd = _open_osfhandle((intptr_t)hFile, osfFlags);
    if (fd == -1) { CloseHandle(hFile); return NULL; }
    fp = _wfdopen(fd, wmode);
    if (!fp) { _close(fd); return NULL; }
    if (!hasW && !hasA && !hasPlus) {
        setvbuf(fp, NULL, _IOFBF, 65536);
    }
    return fp;
}

FILE *lua_uwp_freopen(const char *filename, const char *mode, FILE *oldfp) {
    FILE *fp = freopen(filename, mode, oldfp);
    if (fp != NULL) return fp;
    return lua_uwp_fopen(filename, mode);
}

static int32_t uwp_tobit32(lua_State *L, int idx) {
    lua_Number n = luaL_checknumber(L, idx);
    return (int32_t)(uint32_t)(int64_t)n;
}

static int bit_tobit(lua_State *L) { lua_pushinteger(L, uwp_tobit32(L, 1)); return 1; }
static int bit_bnot(lua_State *L)  { lua_pushinteger(L, ~uwp_tobit32(L, 1)); return 1; }
static int bit_band(lua_State *L)  {
    int i, n = lua_gettop(L);
    int32_t r = uwp_tobit32(L, 1);
    for (i = 2; i <= n; ++i) r &= uwp_tobit32(L, i);
    lua_pushinteger(L, r);
    return 1;
}
static int bit_bor(lua_State *L)   {
    int i, n = lua_gettop(L);
    int32_t r = uwp_tobit32(L, 1);
    for (i = 2; i <= n; ++i) r |= uwp_tobit32(L, i);
    lua_pushinteger(L, r);
    return 1;
}
static int bit_bxor(lua_State *L)  {
    int i, n = lua_gettop(L);
    int32_t r = uwp_tobit32(L, 1);
    for (i = 2; i <= n; ++i) r ^= uwp_tobit32(L, i);
    lua_pushinteger(L, r);
    return 1;
}
static int bit_lshift(lua_State *L)  {
    uint32_t x = (uint32_t)uwp_tobit32(L, 1);
    uint32_t sh = (uint32_t)uwp_tobit32(L, 2) & 31u;
    lua_pushinteger(L, (int32_t)(x << sh));
    return 1;
}
static int bit_rshift(lua_State *L)  {
    uint32_t x = (uint32_t)uwp_tobit32(L, 1);
    uint32_t sh = (uint32_t)uwp_tobit32(L, 2) & 31u;
    lua_pushinteger(L, (int32_t)(x >> sh));
    return 1;
}
static int bit_arshift(lua_State *L) {
    int32_t x = uwp_tobit32(L, 1);
    uint32_t sh = (uint32_t)uwp_tobit32(L, 2) & 31u;
    lua_pushinteger(L, (int32_t)(x >> sh));
    return 1;
}
static int bit_rol(lua_State *L) {
    uint32_t x = (uint32_t)uwp_tobit32(L, 1);
    uint32_t sh = (uint32_t)uwp_tobit32(L, 2) & 31u;
    lua_pushinteger(L, (int32_t)((x << sh) | (x >> ((32u - sh) & 31u))));
    return 1;
}
static int bit_ror(lua_State *L) {
    uint32_t x = (uint32_t)uwp_tobit32(L, 1);
    uint32_t sh = (uint32_t)uwp_tobit32(L, 2) & 31u;
    lua_pushinteger(L, (int32_t)((x >> sh) | (x << ((32u - sh) & 31u))));
    return 1;
}
static int bit_bswap(lua_State *L) {
    uint32_t x = (uint32_t)uwp_tobit32(L, 1);
    x = ((x & 0x000000FFu) << 24) | ((x & 0x0000FF00u) << 8) |
        ((x & 0x00FF0000u) >> 8)  | ((x & 0xFF000000u) >> 24);
    lua_pushinteger(L, (int32_t)x);
    return 1;
}
static int bit_tohex(lua_State *L) {
    uint32_t x = (uint32_t)uwp_tobit32(L, 1);
    int n = (int)luaL_optinteger(L, 2, 8);
    const char *hexdig = "0123456789abcdef";
    char buf[8];
    int i;
    if (n < 0) { n = -n; hexdig = "0123456789ABCDEF"; }
    if (n > 8) n = 8;
    if (n < 1) n = 1;
    for (i = n - 1; i >= 0; --i) { buf[i] = hexdig[x & 15u]; x >>= 4; }
    lua_pushlstring(L, buf, (size_t)n);
    return 1;
}

static const luaL_Reg bit_funcs[] = {
    {"tobit", bit_tobit}, {"bnot", bit_bnot}, {"band", bit_band},
    {"bor", bit_bor}, {"bxor", bit_bxor}, {"lshift", bit_lshift},
    {"rshift", bit_rshift}, {"arshift", bit_arshift}, {"rol", bit_rol},
    {"ror", bit_ror}, {"bswap", bit_bswap}, {"tohex", bit_tohex},
    {NULL, NULL}
};

LUALIB_API int luaopen_bit(lua_State *L) {
    luaL_register(L, LUA_BITLIBNAME, bit_funcs);
    return 1;
}

static int jit_noop(lua_State *L) { (void)L; return 0; }
static int jit_status(lua_State *L) { lua_pushboolean(L, 0); return 1; }

static const luaL_Reg jit_funcs[] = {
    {"on", jit_noop}, {"off", jit_noop}, {"flush", jit_noop},
    {"status", jit_status}, {NULL, NULL}
};

LUALIB_API int luaopen_jit(lua_State *L) {
    luaL_register(L, LUA_JITLIBNAME, jit_funcs);
    lua_pushliteral(L, LUAJIT_VERSION); lua_setfield(L, -2, "version");
    lua_pushinteger(L, 20100);          lua_setfield(L, -2, "version_num");
    lua_pushliteral(L, "Windows");      lua_setfield(L, -2, "os");
    lua_pushliteral(L, "x64");          lua_setfield(L, -2, "arch");
    return 1;
}

LUALIB_API int luaopen_ffi(lua_State *L) {
    return luaL_error(L, "FFI is not available on Xbox UWP");
}

LUALIB_API int luaL_fileresult(lua_State *L, int stat, const char *fname) {
    int en = errno;
    if (stat) { lua_pushboolean(L, 1); return 1; }
    lua_pushnil(L);
    if (fname) lua_pushfstring(L, "%s: %s", fname, strerror(en));
    else lua_pushstring(L, strerror(en));
    lua_pushinteger(L, en);
    return 3;
}

LUALIB_API int luaL_execresult(lua_State *L, int stat) {
    lua_pushnil(L);
    lua_pushliteral(L, "exec", 4);
    lua_pushinteger(L, stat);
    return 3;
}

LUALIB_API int luaL_loadfilex(lua_State *L, const char *filename, const char *mode) {
    (void)mode;
    return luaL_loadfile(L, filename);
}

LUALIB_API int luaL_loadbufferx(lua_State *L, const char *buff, size_t sz, const char *name, const char *mode) {
    (void)mode;
    return luaL_loadbuffer(L, buff, sz, name);
}

LUALIB_API void luaL_traceback(lua_State *L, lua_State *L1, const char *msg, int level) {
    lua_Debug ar;
    int top = lua_gettop(L);
    int numlevels = 0;
    if (msg) lua_pushfstring(L, "%s\n", msg);
    lua_pushliteral(L, "stack traceback:");
    while (lua_getstack(L1, level++, &ar)) {
        if (++numlevels > 20) { lua_pushliteral(L, "\n\t..."); break; }
        lua_getinfo(L1, "Snl", &ar);
        lua_pushfstring(L, "\n\t%s:", ar.short_src);
        if (ar.currentline > 0) lua_pushfstring(L, "%d:", ar.currentline);
        if (*ar.namewhat != '\0') lua_pushfstring(L, " in function '%s'", ar.name);
        else if (*ar.what == 'm') lua_pushliteral(L, " in main chunk");
        else lua_pushfstring(L, " in <%s:%d>", ar.short_src, ar.linedefined);
        lua_concat(L, lua_gettop(L) - top);
    }
    lua_concat(L, lua_gettop(L) - top);
}
'@
        # Fix accidental 3-arg lua_pushliteral(L, "exec", 4) -> lua_pushliteral(L, "exit")
        $compatC = $compatC.Replace('lua_pushliteral(L, "exec", 4);', 'lua_pushliteral(L, "exit");')
        [System.IO.File]::WriteAllText((Join-Path $luaSrc "luajit_uwp_compat.c"), $compatC, [System.Text.UTF8Encoding]::new($false))

        # Route fopen/freopen in lauxlib.c and liolib.c through lua_uwp_fopen / lua_uwp_freopen for Direct-USB Lua scripts
        $uwpFopenDecl = @'
extern FILE *lua_uwp_fopen(const char *filename, const char *mode);
extern FILE *lua_uwp_freopen(const char *filename, const char *mode, FILE *oldfp);
#define fopen(f, m) lua_uwp_fopen((f), (m))
#define freopen(f, m, s) lua_uwp_freopen((f), (m), (s))
'@
        foreach ($ioFile in @("lauxlib.c", "liolib.c")) {
            $ioPath = Join-Path $luaSrc $ioFile
            if (Test-Path $ioPath) {
                $ioText = [System.IO.File]::ReadAllText($ioPath)
                if (-not $ioText.Contains("lua_uwp_fopen")) {
                    $ioText = $ioText.Replace('#include "lauxlib.h"', "#include `"lauxlib.h`"`r`n$uwpFopenDecl")
                    [System.IO.File]::WriteAllText($ioPath, $ioText, [System.Text.UTF8Encoding]::new($false))
                }
            }
        }

        # Register bit and jit libraries in linit.c
        $linitPath = Join-Path $luaSrc "linit.c"
        $linit = [System.IO.File]::ReadAllText($linitPath)
        if (-not $linit.Contains("LUA_BITLIBNAME")) {
            $linit = $linit.Replace(
                "{LUA_DBLIBNAME, luaopen_debug},",
                "{LUA_DBLIBNAME, luaopen_debug},`r`n  {LUA_BITLIBNAME, luaopen_bit},`r`n  {LUA_JITLIBNAME, luaopen_jit},"
            )
            [System.IO.File]::WriteAllText($linitPath, $linit, [System.Text.UTF8Encoding]::new($false))
        }

        # Locate vcvars64.bat via vswhere (-all handles --norestart pending state) + filesystem fallback (VS2019/VS2022)
        $vcvars = $null
        $pf86 = [Environment]::GetFolderPath("ProgramFilesX86")
        $pf64 = $env:ProgramW6432
        if (-not $pf64) { $pf64 = $env:ProgramFiles }
        $vswhere = Join-Path $pf86 "Microsoft Visual Studio\Installer\vswhere.exe"
        if (Test-Path $vswhere) {
            $vsPath = (& $vswhere -latest -all -products * -property installationPath) | Select-Object -First 1
            if ($vsPath) {
                $candidate = Join-Path $vsPath "VC\Auxiliary\Build\vcvars64.bat"
                if (Test-Path $candidate) { $vcvars = $candidate }
            }
        }
        if (-not $vcvars) {
            $foundVc = Get-ChildItem -Path "$pf64\Microsoft Visual Studio\*\*\VC\Auxiliary\Build\vcvars64.bat", "$pf86\Microsoft Visual Studio\*\*\VC\Auxiliary\Build\vcvars64.bat" -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | Select-Object -First 1
            if ($foundVc) { $vcvars = $foundVc.FullName }
        }
        if (-not $vcvars -or -not (Test-Path $vcvars)) {
            throw "Could not locate vcvars64.bat"
        }

        $objDir = Join-Path $uwpLuaDir "obj64"
        New-Item -ItemType Directory -Force -Path $objDir | Out-Null
        $cFiles = Get-ChildItem $luaSrc -Filter "*.c" | Where-Object { $_.Name -notin @("lua.c", "luac.c", "print.c") } | ForEach-Object { "`"$($_.FullName)`"" }
        $cList = $cFiles -join " "

        $buildBatPath = Join-Path $uwpLuaDir "build_uwp_lua.bat"
        $buildBat = @"
@echo off
call "$vcvars" >nul
cd /d "$objDir"
cl.exe /nologo /c /O2 /MD /DLUA_ANSI /DHX_WINRT /DWINAPI_FAMILY=WINAPI_FAMILY_APP /D_CRT_SECURE_NO_WARNINGS /I"$luaSrc" $cList
if errorlevel 1 exit /b 1
lib.exe /nologo /OUT:"$uwpLuaLib" "$objDir\*.obj"
if errorlevel 1 exit /b 1
"@
        [System.IO.File]::WriteAllText($buildBatPath, $buildBat, [System.Text.UTF8Encoding]::new($false))
        & cmd.exe /c "`"$buildBatPath`""
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path $uwpLuaLib)) {
            throw "Failed building $uwpLuaLib (exit code $LASTEXITCODE)"
        }
        Write-Host "[Built] $uwpLuaLib ($((Get-Item $uwpLuaLib).Length) bytes)"
    }

    # Patch linc_lua.h, linc_lua.cpp, and linc_lua.xml for HX_WINRT
    $lincLuaH = Join-Path $lincLuaRoot "linc\linc_lua.h"
    if (Test-Path $lincLuaH) {
        $lhText = [System.IO.File]::ReadAllText($lincLuaH)
        if (-not $lhText.Contains("lua_uwp51")) {
            $lhText = $lhText.Replace(
                '#include "../lib/lua/src/lua.hpp"',
                "#ifdef HX_WINRT`r`n#include `"../lib/lua_uwp51/lua-5.1.5/src/lua.hpp`"`r`n#else`r`n#include `"../lib/lua/src/lua.hpp`"`r`n#endif"
            )
            [System.IO.File]::WriteAllText($lincLuaH, $lhText, [System.Text.UTF8Encoding]::new($false))
            Write-Host "[Patched] $lincLuaH -> use lua_uwp51 headers on HX_WINRT"
        }
    }

    $lincLuaCpp = Join-Path $lincLuaRoot "linc\linc_lua.cpp"
    if (Test-Path $lincLuaCpp) {
        $lcText = [System.IO.File]::ReadAllText($lincLuaCpp)
        $lcModified = $false
        if (-not $lcText.Contains("lua_uwp51")) {
            $lcText = $lcText.Replace(
                '#include "../lib/lua/src/lua.hpp"',
                "#ifdef HX_WINRT`r`n#include `"../lib/lua_uwp51/lua-5.1.5/src/lua.hpp`"`r`n#else`r`n#include `"../lib/lua/src/lua.hpp`"`r`n#endif"
            )
            $lcModified = $true
        }
        if ($lcText.Contains("::String(LUA_VERSION)")) {
            $lcText = $lcText.Replace("::String(LUA_VERSION)", "::String((const char*)LUA_VERSION)")
            $lcModified = $true
        }
        if ($lcText.Contains("::String(LUAJIT_VERSION)")) {
            $lcText = $lcText.Replace("::String(LUAJIT_VERSION)", "::String((const char*)LUAJIT_VERSION)")
            $lcModified = $true
        }
        foreach ($intField in @("linedefined", "lastlinedefined", "currentline", "nups")) {
            if ($lcText.Contains("dbg.$intField != NULL")) {
                $lcText = $lcText.Replace("dbg.$intField != NULL", "dbg.$intField != 0")
                $lcModified = $true
            }
        }
        if ($lcModified) {
            [System.IO.File]::WriteAllText($lincLuaCpp, $lcText, [System.Text.UTF8Encoding]::new($false))
            Write-Host "[Patched] $lincLuaCpp -> fixed int!=NULL under /ZW and routed lua_uwp51 headers"
        }
    }

    $lincLuaXml = Join-Path $lincLuaRoot "linc\linc_lua.xml"
    if (Test-Path $lincLuaXml) {
        $lxText = [System.IO.File]::ReadAllText($lincLuaXml)
        if (-not $lxText.Contains("lua51-uwp64.lib")) {
            $lxText = $lxText.Replace(
                '<section if="windows" unless="mingw">',
                "<section if=`"winrt`">`r`n            <lib name='`${LINC_LUA_PATH}lib/lua/lib/WinRT64/lua51-uwp64.lib' />`r`n        </section>`r`n        <section if=`"windows`" unless=`"mingw || winrt`">"
            )
            [System.IO.File]::WriteAllText($lincLuaXml, $lxText, [System.Text.UTF8Encoding]::new($false))
            Write-Host "[Patched] $lincLuaXml -> link lua51-uwp64.lib on winrt"
        }
    }
}

Write-Host "UWP / Xbox Series toolchain patching complete!"
$sysPatchScript = Join-Path $PSScriptRoot "patch-hxcpp-sys.ps1"
if (Test-Path $sysPatchScript) {
    & $sysPatchScript
}
