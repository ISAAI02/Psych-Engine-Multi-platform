package backend;

#if winrt
@:cppFileCode('
#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <Windows.h>
#include <fileapifromapp.h>
#include <roapi.h>
#include <string>
#include <vector>
#include <memory>
#include <thread>
#include <atomic>
#include <mutex>
#include <cstdio>
#include <cstring>
#include <cstdlib>
#include <cstdint>
#include <cwctype>
#include <algorithm>
#pragma comment(lib, "ws2_32.lib")

namespace psych_uwp_ftp {

struct UsbRootEntry {
	std::wstring win32Path;   // e.g. D:\\xbox\\mods
	std::string driveLetter;  // e.g. "D" (empty for internal fallback)
	std::string volumeLabel;  // e.g. "TOSHIBA"
	std::string virtName;     // e.g. "TOSHIBA_D" (used when >= 2 drives)
	bool isInternal = false;
};

static std::mutex g_lifecycleMutex;
static std::mutex g_stateMutex;
static std::atomic<bool> g_running(false);
static std::atomic<bool> g_wsaReady(false);
static std::atomic<int> g_port(2121);
static std::atomic<int> g_activeClients(0);
static std::atomic<int> g_changeCount(0);
static std::thread g_acceptThread;

static std::vector<UsbRootEntry> g_roots;
static std::string g_rootUtf8;
static std::string g_rootLabel = "USB";
static std::string g_localIp = "0.0.0.0";
static std::string g_lastError;

// Cached drive labels for compact Mods/Freeplay badges
static std::mutex g_badgeMutex;
static std::vector<UsbRootEntry> g_cachedBadgeDrives;
static ULONGLONG g_badgeCacheTick = 0;
static std::atomic<bool> g_badgeRefreshInFlight(false);

static const int MAX_CLIENTS = 6;
static const int IO_BUF_SIZE = 524288; // 512 KB streaming chunks
static const int SOCK_BUF_BYTES = 1048576; // 1 MB socket send/recv buffers

static std::wstring Utf8ToWide(const std::string& s)
{
	if (s.empty()) return L"";
	int needed = MultiByteToWideChar(CP_UTF8, 0, s.c_str(), (int)s.size(), nullptr, 0);
	if (needed <= 0) return L"";
	std::wstring out((size_t)needed, (wchar_t)0);
	MultiByteToWideChar(CP_UTF8, 0, s.c_str(), (int)s.size(), &out[0], needed);
	return out;
}

static std::string WideToUtf8(const std::wstring& ws)
{
	if (ws.empty()) return "";
	int needed = WideCharToMultiByte(CP_UTF8, 0, ws.c_str(), (int)ws.size(), nullptr, 0, nullptr, nullptr);
	if (needed <= 0) return "";
	std::string out((size_t)needed, (char)0);
	WideCharToMultiByte(CP_UTF8, 0, ws.c_str(), (int)ws.size(), &out[0], needed, nullptr, nullptr);
	return out;
}

static std::string ToUpperAscii(const std::string& s)
{
	std::string out = s;
	for (size_t i = 0; i < out.size(); ++i) {
		unsigned char c = (unsigned char)out[i];
		if (c >= \'a\' && c <= \'z\') out[i] = (char)(c - 32);
	}
	return out;
}

static std::string ToLowerAscii(const std::string& s)
{
	std::string out = s;
	for (size_t i = 0; i < out.size(); ++i) {
		unsigned char c = (unsigned char)out[i];
		if (c >= \'A\' && c <= \'Z\') out[i] = (char)(c + 32);
	}
	return out;
}

static std::string TrimCrLf(const std::string& s)
{
	size_t end = s.size();
	while (end > 0 && (s[end - 1] == \'\\r\' || s[end - 1] == \'\\n\')) --end;
	return s.substr(0, end);
}

static std::string TrimSpaces(const std::string& s)
{
	size_t start = 0;
	while (start < s.size() && (s[start] == \' \' || s[start] == \'\\t\')) ++start;
	size_t end = s.size();
	while (end > start && (s[end - 1] == \' \' || s[end - 1] == \'\\t\' || s[end - 1] == \'\\r\' || s[end - 1] == \'\\n\')) --end;
	return s.substr(start, end - start);
}

static std::string SanitizeVirtLabel(const std::string& raw, const std::string& driveLetter)
{
	std::string clean;
	for (size_t i = 0; i < raw.size() && clean.size() < 24; ++i) {
		unsigned char c = (unsigned char)raw[i];
		if (c == \'(\') break; // DisplayName often ends with " (E:)"
		if (c < 0x20 || c == \':\' || c == \'<\' || c == \'>\' || c == \'"\' || c == \'|\' || c == \'?\' || c == \'*\' || c == \'/\' || c == \'\\\\\') {
			continue;
		}
		clean.push_back((c == \' \') ? \'_\' : (char)c);
	}
	while (!clean.empty() && clean.back() == \'_\') clean.pop_back();
	if (clean.empty()) return "USB_" + driveLetter;
	return clean + "_" + driveLetter;
}

static std::string CleanDisplayLabel(const std::string& raw, const std::string& driveLetter)
{
	std::string clean;
	for (size_t i = 0; i < raw.size() && clean.size() < 28; ++i) {
		unsigned char c = (unsigned char)raw[i];
		if (c == \'(\') break;
		if (c < 0x20) continue;
		clean.push_back((char)c);
	}
	clean = TrimSpaces(clean);
	if (clean.empty()) return "USB";
	return clean;
}

static std::wstring NormalizeWin32NoTrail(std::wstring p)
{
	for (size_t i = 0; i < p.size(); ++i) {
		if (p[i] == L\'/\') p[i] = L\'\\\\\';
	}
	while (p.size() > 3 && p.back() == L\'\\\\\') p.pop_back();
	return p;
}

static bool GetAttrsAnyW(const wchar_t* path, WIN32_FILE_ATTRIBUTE_DATA* outFad)
{
	if (!path || !*path || !outFad) return false;
	if (GetFileAttributesExFromAppW(path, GetFileExInfoStandard, outFad)) return true;
	return GetFileAttributesExW(path, GetFileExInfoStandard, outFad) != FALSE;
}

static bool DirExistsAnyW(const std::wstring& path)
{
	WIN32_FILE_ATTRIBUTE_DATA fad = {};
	if (!GetAttrsAnyW(path.c_str(), &fad)) return false;
	return (fad.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
}

static bool FileExistsAnyW(const std::wstring& path)
{
	WIN32_FILE_ATTRIBUTE_DATA fad = {};
	if (!GetAttrsAnyW(path.c_str(), &fad)) return false;
	return (fad.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

static bool CreateDirAnyW(const wchar_t* path)
{
	if (!path || !*path) return false;
	if (CreateDirectoryFromAppW(path, nullptr)) return true;
	if (GetLastError() == ERROR_ALREADY_EXISTS) return true;
	if (CreateDirectoryW(path, nullptr)) return true;
	return GetLastError() == ERROR_ALREADY_EXISTS;
}

static bool DeleteFileAnyW(const wchar_t* path)
{
	if (!path || !*path) return false;
	return DeleteFileFromAppW(path) != FALSE;
}

static bool RemoveDirAnyW(const wchar_t* path)
{
	if (!path || !*path) return false;
	return RemoveDirectoryFromAppW(path) != FALSE;
}

static bool MovePathAnyW(const wchar_t* src, const wchar_t* dst)
{
	if (!src || !*src || !dst || !*dst) return false;
	if (FileExistsAnyW(dst)) {
		DeleteFileFromAppW(dst);
	}
	return MoveFileFromAppW(src, dst) != FALSE;
}

static HANDLE OpenFindFirstAnyW(const wchar_t* pattern, WIN32_FIND_DATAW* pFd)
{
	HANDLE h = FindFirstFileExFromAppW(pattern, FindExInfoBasic, pFd, FindExSearchNameMatch, nullptr, FIND_FIRST_EX_LARGE_FETCH);
	if (h == INVALID_HANDLE_VALUE) {
		h = FindFirstFileExW(pattern, FindExInfoBasic, pFd, FindExSearchNameMatch, nullptr, FIND_FIRST_EX_LARGE_FETCH);
	}
	return h;
}

static HANDLE OpenFileReadW(const wchar_t* path)
{
	CREATEFILE2_EXTENDED_PARAMETERS ext = {};
	ext.dwSize = sizeof(ext);
	ext.dwFileAttributes = FILE_ATTRIBUTE_NORMAL;
	ext.dwFileFlags = FILE_FLAG_SEQUENTIAL_SCAN;
	return CreateFile2FromAppW(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, OPEN_EXISTING, &ext);
}

static HANDLE OpenFileWriteW(const wchar_t* path, DWORD disposition)
{
	CREATEFILE2_EXTENDED_PARAMETERS ext = {};
	ext.dwSize = sizeof(ext);
	ext.dwFileAttributes = FILE_ATTRIBUTE_NORMAL;
	ext.dwFileFlags = FILE_FLAG_SEQUENTIAL_SCAN;
	return CreateFile2FromAppW(path, GENERIC_WRITE, FILE_SHARE_READ, disposition, &ext);
}

static bool EnsureWsa()
{
	if (g_wsaReady.load()) return true;
	WSADATA wsa = {};
	if (WSAStartup(MAKEWORD(2, 2), &wsa) == 0) {
		g_wsaReady.store(true);
		return true;
	}
	return false;
}

static void TuneControlSocket(SOCKET s)
{
	int nodelay = 1;
	setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (const char*)&nodelay, sizeof(nodelay));
	DWORD sndTimeout = 15000;
	setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, (const char*)&sndTimeout, sizeof(sndTimeout));
}

static void TuneDataSocket(SOCKET s)
{
	int nodelay = 1;
	setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (const char*)&nodelay, sizeof(nodelay));
	int bufSz = SOCK_BUF_BYTES;
	setsockopt(s, SOL_SOCKET, SO_RCVBUF, (const char*)&bufSz, sizeof(bufSz));
	setsockopt(s, SOL_SOCKET, SO_SNDBUF, (const char*)&bufSz, sizeof(bufSz));
	DWORD tvMs = 20000;
	setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, (const char*)&tvMs, sizeof(tvMs));
	setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, (const char*)&tvMs, sizeof(tvMs));
}

static bool IsPrivateLanIpv4(const std::string& ip)
{
	if (ip.rfind("192.168.", 0) == 0 || ip.rfind("10.", 0) == 0) return true;
	if (ip.rfind("172.", 0) == 0) {
		size_t dot = ip.find(\'.\', 4);
		if (dot != std::string::npos) {
			int second = atoi(ip.substr(4, dot - 4).c_str());
			if (second >= 16 && second <= 31) return true;
		}
	}
	return false;
}

static std::string DetectLocalLanIpv4()
{
	std::string best;
	std::string fallback;
	try {
		auto hostNames = Windows::Networking::Connectivity::NetworkInformation::GetHostNames();
		if (hostNames != nullptr) {
			const unsigned int n = hostNames->Size;
			for (unsigned int i = 0; i < n; ++i) {
				auto hn = hostNames->GetAt(i);
				if (hn == nullptr || hn->Type != Windows::Networking::HostNameType::Ipv4 || hn->RawName == nullptr)
					continue;
				std::string ip = WideToUtf8(hn->RawName->Data());
				if (ip.empty() || ip.rfind("127.", 0) == 0 || ip.rfind("169.254.", 0) == 0)
					continue;
				if (IsPrivateLanIpv4(ip)) {
					if (best.empty()) best = ip;
				} else if (fallback.empty()) {
					fallback = ip;
				}
			}
		}
	} catch (...) {}
	if (!best.empty()) return best;
	if (!fallback.empty()) return fallback;
	return "0.0.0.0";
}

static void SetLastErrorStr(const std::string& msg)
{
	std::lock_guard<std::mutex> lk(g_stateMutex);
	g_lastError = msg;
}

template <typename T>
struct FtpWaitState {
	HANDLE evt = nullptr;
	T res = T();
	FtpWaitState() { evt = CreateEventExW(nullptr, nullptr, CREATE_EVENT_MANUAL_RESET, EVENT_ALL_ACCESS); }
	~FtpWaitState() { if (evt) CloseHandle(evt); }
};

template <typename T>
static T WaitOpFtp(Windows::Foundation::IAsyncOperation<T>^ op, DWORD timeoutMs = 4000)
{
	if (op == nullptr) return T();
	auto state = std::make_shared<FtpWaitState<T>>();
	if (!state->evt) return T();
	op->Completed = ref new Windows::Foundation::AsyncOperationCompletedHandler<T>(
		[state](Windows::Foundation::IAsyncOperation<T>^ info, Windows::Foundation::AsyncStatus st) {
			if (st == Windows::Foundation::AsyncStatus::Completed) {
				try { state->res = info->GetResults(); } catch (...) {}
			}
			SetEvent(state->evt);
		});
	DWORD wr = WaitForSingleObjectEx(state->evt, timeoutMs, FALSE);
	if (wr != WAIT_OBJECT_0) {
		try { op->Cancel(); } catch (...) {}
		return T();
	}
	return state->res;
}

static void AddOrUpdateDrive(std::vector<UsbRootEntry>& out, const std::wstring& winPath, const std::string& rawDisplayName)
{
	std::wstring norm = NormalizeWin32NoTrail(winPath);
	if (norm.size() < 3 || norm.find(L"xbox_usb_not_connected") != std::wstring::npos) return;
	if (!DirExistsAnyW(norm)) return;

	std::string letter(1, (char)towupper(norm[0]));
	for (auto& existing : out) {
		if (existing.driveLetter == letter) {
			if (!rawDisplayName.empty() && existing.volumeLabel == "USB") {
				existing.volumeLabel = CleanDisplayLabel(rawDisplayName, letter);
				existing.virtName = SanitizeVirtLabel(rawDisplayName, letter);
			}
			return;
		}
	}

	UsbRootEntry entry;
	entry.win32Path = norm;
	entry.driveLetter = letter;
	entry.volumeLabel = CleanDisplayLabel(rawDisplayName, letter);
	entry.virtName = SanitizeVirtLabel(rawDisplayName, letter);
	entry.isInternal = false;
	out.push_back(std::move(entry));
}

static std::vector<UsbRootEntry> DiscoverAllUsbRoots(const std::string& preferredModsUtf8)
{
	std::vector<UsbRootEntry> out;

	// 1. Query KnownFolders::RemovableDevices to capture real volume DisplayNames
	try {
		auto rem = Windows::Storage::KnownFolders::RemovableDevices;
		if (rem != nullptr) {
			auto drives = WaitOpFtp(rem->GetFoldersAsync(), 3500);
			if (drives != nullptr) {
				const unsigned int cnt = drives->Size;
				for (unsigned int i = 0; i < cnt; ++i) {
					auto drv = drives->GetAt(i);
					if (drv == nullptr || drv->Path == nullptr) continue;
					std::wstring drvPath = NormalizeWin32NoTrail(drv->Path->Data());
					std::string disp = (drv->DisplayName != nullptr) ? WideToUtf8(drv->DisplayName->Data()) : "";
					if (drvPath.size() >= 2 && drvPath[1] == L\':\') {
						std::wstring modsCand = drvPath.substr(0, 2) + L"\\\\xbox\\\\mods";
						AddOrUpdateDrive(out, modsCand, disp);
					}
				}
			}
		}
	} catch (...) {}

	// 2. Include preferred root from StorageUtil if valid
	if (!preferredModsUtf8.empty()) {
		AddOrUpdateDrive(out, Utf8ToWide(preferredModsUtf8), "");
	}

	// 3. Probe all drive letters D:..Z: for xbox\\mods (even if empty!)
	const wchar_t driveOrder[] = L"DEFGHIJKMNOPQRSUVWYZ";
	for (size_t i = 0; driveOrder[i] != 0; ++i) {
		std::wstring cand = std::wstring(1, driveOrder[i]) + L":\\\\xbox\\\\mods";
		AddOrUpdateDrive(out, cand, "");
	}

	return out;
}

static bool ResolveModsRoots(const std::string& preferredModsUtf8, const std::string& localFallbackModsUtf8)
{
	std::vector<UsbRootEntry> found = DiscoverAllUsbRoots(preferredModsUtf8);
	std::string label;
	std::string rootSummary;

	if (found.empty() && !localFallbackModsUtf8.empty()) {
		std::wstring fbW = NormalizeWin32NoTrail(Utf8ToWide(localFallbackModsUtf8));
		if (!fbW.empty()) {
			CreateDirAnyW(fbW.c_str());
			if (DirExistsAnyW(fbW)) {
				UsbRootEntry local;
				local.win32Path = fbW;
				local.driveLetter = "";
				local.volumeLabel = "Interno";
				local.virtName = "Interno";
				local.isInternal = true;
				found.push_back(std::move(local));
			}
		}
	}

	if (found.empty()) {
		SetLastErrorStr("No se encontro xbox/mods ni carpeta local");
		return false;
	}

	if (found.size() == 1) {
		const auto& r = found[0];
		if (r.isInternal) {
			label = "Interno (sin USB)";
		} else {
			label = r.volumeLabel + " USB (" + r.driveLetter + ":)";
		}
		rootSummary = WideToUtf8(r.win32Path);
	} else {
		label = std::to_string((unsigned int)found.size()) + " USBs";
		for (size_t i = 0; i < found.size(); ++i) {
			if (i > 0) rootSummary += " | ";
			rootSummary += "/" + found[i].virtName;
		}
	}

	std::lock_guard<std::mutex> lk(g_stateMutex);
	g_roots = found;
	g_rootLabel = label;
	g_rootUtf8 = rootSummary;

	std::lock_guard<std::mutex> blk(g_badgeMutex);
	g_cachedBadgeDrives = found;
	g_badgeCacheTick = GetTickCount64();
	return true;
}

static std::string GetStorageBadgeForMod(const char* activeRootUtf8, const char* modFolderUtf8)
{
	std::string modName = modFolderUtf8 ? TrimSpaces(modFolderUtf8) : "";
	if (modName.empty()) {
		return "Base Game";
	}

	std::string activeStr = activeRootUtf8 ? activeRootUtf8 : "";
	if (activeStr.find("xbox_usb_not_connected") != std::string::npos || activeStr.empty()) {
		return "Interno: " + modName;
	}

	std::wstring activeW = NormalizeWin32NoTrail(Utf8ToWide(activeStr));
	if (activeW.size() < 2 || activeW[1] != L\':\') {
		return "Interno: " + modName;
	}
	std::string letter(1, (char)towupper(activeW[0]));

	// Never block UI scrolling: read cache immediately and refresh drive labels asynchronously every 15s
	bool needRefresh = false;
	std::vector<UsbRootEntry> snapshot;
	{
		std::lock_guard<std::mutex> blk(g_badgeMutex);
		ULONGLONG now = GetTickCount64();
		if (g_cachedBadgeDrives.empty() || (now - g_badgeCacheTick) > 15000ULL) {
			needRefresh = true;
		}
		snapshot = g_cachedBadgeDrives;
	}

	if (needRefresh && !g_badgeRefreshInFlight.exchange(true)) {
		std::string prefMods = activeStr + "\\\\mods";
		try {
			std::thread([prefMods]() {
				HRESULT hrCom = RoInitialize(RO_INIT_MULTITHREADED);
				try {
					std::vector<UsbRootEntry> refreshed = DiscoverAllUsbRoots(prefMods);
					std::lock_guard<std::mutex> blk(g_badgeMutex);
					g_cachedBadgeDrives = std::move(refreshed);
					g_badgeCacheTick = GetTickCount64();
				} catch (...) {}
				g_badgeRefreshInFlight.store(false);
				if (SUCCEEDED(hrCom)) RoUninitialize();
			}).detach();
		} catch (...) {
			g_badgeRefreshInFlight.store(false);
		}
	}

	for (const auto& d : snapshot) {
		if (!d.isInternal && d.driveLetter == letter) {
			return d.volumeLabel + " USB (" + d.driveLetter + ":): " + modName;
		}
	}
	return "USB (" + letter + ":): " + modName;
}

static bool IsValidSegment(const std::string& seg)
{
	if (seg.empty()) return false;
	for (size_t i = 0; i < seg.size(); ++i) {
		unsigned char c = (unsigned char)seg[i];
		if (c < 0x20 || c == \':\' || c == \'<\' || c == \'>\' || c == \'"\' || c == \'|\' || c == \'?\' || c == \'*\')
			return false;
	}
	return true;
}

static bool NormalizeVirtualPath(const std::string& cwd, const std::string& rawArg, std::string& outVirt, std::wstring& outWin32, bool& outIsVirtualRoot)
{
	outIsVirtualRoot = false;
	std::string combined = rawArg;
	for (size_t i = 0; i < combined.size(); ++i) {
		if (combined[i] == \'\\\\\') combined[i] = \'/\';
	}
	if (combined.empty()) {
		combined = cwd;
	} else if (combined[0] != \'/\') {
		if (cwd == "/") combined = "/" + combined;
		else combined = cwd + "/" + combined;
	}

	std::vector<std::string> parts;
	size_t i = 0;
	while (i < combined.size()) {
		while (i < combined.size() && combined[i] == \'/\') ++i;
		if (i >= combined.size()) break;
		size_t j = i;
		while (j < combined.size() && combined[j] != \'/\') ++j;
		std::string seg = combined.substr(i, j - i);
		i = j;
		if (seg == ".") continue;
		if (seg == "..") {
			if (!parts.empty()) parts.pop_back();
			continue;
		}
		if (!IsValidSegment(seg)) return false;
		parts.push_back(seg);
	}

	std::lock_guard<std::mutex> lk(g_stateMutex);
	if (g_roots.empty()) return false;

	if (g_roots.size() == 1) {
		outVirt = "/";
		std::wstring relW;
		for (size_t k = 0; k < parts.size(); ++k) {
			if (k > 0) outVirt += "/";
			outVirt += parts[k];
			relW += L"\\\\";
			relW += Utf8ToWide(parts[k]);
		}
		outWin32 = g_roots[0].win32Path + relW;
		return true;
	}

	// Multiple USB drives mounted under virtual root "/"
	if (parts.empty()) {
		outVirt = "/";
		outWin32.clear();
		outIsVirtualRoot = true;
		return true;
	}

	std::string mountLower = ToLowerAscii(parts[0]);
	const UsbRootEntry* matched = nullptr;
	for (const auto& r : g_roots) {
		if (ToLowerAscii(r.virtName) == mountLower) {
			matched = &r;
			break;
		}
	}
	if (!matched) return false;

	outVirt = "/" + matched->virtName;
	std::wstring relW;
	for (size_t k = 1; k < parts.size(); ++k) {
		outVirt += "/";
		outVirt += parts[k];
		relW += L"\\\\";
		relW += Utf8ToWide(parts[k]);
	}
	outWin32 = matched->win32Path + relW;
	return true;
}

static bool SendAll(SOCKET s, const char* data, int len)
{
	int sent = 0;
	while (sent < len) {
		int r = send(s, data + sent, len - sent, 0);
		if (r <= 0) return false;
		sent += r;
	}
	return true;
}

static bool SendReply(SOCKET s, const std::string& line)
{
	std::string msg = line + "\\r\\n";
	return SendAll(s, msg.c_str(), (int)msg.size());
}

static bool WaitReadable(SOCKET s, int timeoutMs)
{
	if (s == INVALID_SOCKET) return false;
	fd_set rfds;
	FD_ZERO(&rfds);
	FD_SET(s, &rfds);
	timeval tv = {};
	tv.tv_sec = timeoutMs / 1000;
	tv.tv_usec = (timeoutMs % 1000) * 1000;
	int r = select(0, &rfds, nullptr, nullptr, &tv);
	return r > 0;
}

static bool ParseDotInts4(const std::string& s, int outVals[4])
{
	size_t pos = 0;
	for (int i = 0; i < 4; ++i) {
		if (pos >= s.size() || s[pos] < \'0\' || s[pos] > \'9\') return false;
		int val = 0;
		while (pos < s.size() && s[pos] >= \'0\' && s[pos] <= \'9\') {
			val = val * 10 + (s[pos] - \'0\');
			if (val > 255) return false;
			++pos;
		}
		outVals[i] = val;
		if (i < 3) {
			if (pos >= s.size() || s[pos] != \'.\') return false;
			++pos;
		}
	}
	return pos == s.size();
}

static bool ParseCommaInts6(const std::string& s, int outVals[6])
{
	size_t pos = 0;
	for (int i = 0; i < 6; ++i) {
		if (pos >= s.size() || s[pos] < \'0\' || s[pos] > \'9\') return false;
		int val = 0;
		while (pos < s.size() && s[pos] >= \'0\' && s[pos] <= \'9\') {
			val = val * 10 + (s[pos] - \'0\');
			if (val > 255) return false;
			++pos;
		}
		outVals[i] = val;
		if (i < 5) {
			if (pos >= s.size() || s[pos] != \',\') return false;
			++pos;
		}
	}
	return pos == s.size();
}

static bool ParseRestOffset(const std::string& s, int64_t& outVal)
{
	if (s.empty()) return false;
	int64_t val = 0;
	for (size_t i = 0; i < s.size(); ++i) {
		if (s[i] < \'0\' || s[i] > \'9\') break;
		val = val * 10 + (s[i] - \'0\');
	}
	outVal = val;
	return true;
}

static void CloseSockSafe(SOCKET& s, bool isListener = false)
{
	if (s != INVALID_SOCKET) {
		if (!isListener) {
			shutdown(s, SD_SEND);
		}
		closesocket(s);
		s = INVALID_SOCKET;
	}
}

static std::string FormatMlsdTime(const FILETIME& ft)
{
	SYSTEMTIME st = {};
	if (!FileTimeToSystemTime(&ft, &st)) return "20270101000000";
	char buf[32] = {};
	snprintf(buf, sizeof(buf), "%04u%02u%02u%02u%02u%02u",
		st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond);
	return std::string(buf);
}

static std::string FormatListLine(const WIN32_FIND_DATAW& fd, const std::string& nameUtf8)
{
	static const char* MONTHS[12] = {
		"Jan", "Feb", "Mar", "Apr", "May", "Jun",
		"Jul", "Aug", "Sep", "Oct", "Nov", "Dec"
	};
	bool isDir = (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
	uint64_t size = ((uint64_t)fd.nFileSizeHigh << 32) | (uint64_t)fd.nFileSizeLow;
	SYSTEMTIME st = {};
	FileTimeToSystemTime(&fd.ftLastWriteTime, &st);
	const char* mon = (st.wMonth >= 1 && st.wMonth <= 12) ? MONTHS[st.wMonth - 1] : "Jan";
	char header[160] = {};
	snprintf(header, sizeof(header), "%s 1 xbox xbox %llu %s %02u %02u:%02u ",
		isDir ? "drwxr-xr-x" : "-rw-r--r--",
		(unsigned long long)(isDir ? 0ULL : size),
		mon, st.wDay, st.wHour, st.wMinute);
	return std::string(header) + nameUtf8 + "\\r\\n";
}

static std::string FormatVirtualDirRow(const std::string& cmd, const std::string& name)
{
	if (cmd == "NLST") return name + "\\r\\n";
	if (cmd == "MLSD") return "type=dir;size=0;modify=20270101000000; " + name + "\\r\\n";
	return "drwxr-xr-x 1 xbox xbox 0 Jan 01 00:00 " + name + "\\r\\n";
}

static std::string StripListFlags(const std::string& arg)
{
	std::string cur = TrimSpaces(arg);
	while (!cur.empty() && cur[0] == \'-\') {
		size_t sp = cur.find(\' \');
		if (sp == std::string::npos) return "";
		cur = TrimSpaces(cur.substr(sp + 1));
	}
	return cur;
}

static std::string GetSocketLocalIpv4(SOCKET s)
{
	sockaddr_in addr = {};
	int len = sizeof(addr);
	if (getsockname(s, (sockaddr*)&addr, &len) == 0 && addr.sin_family == AF_INET) {
		char buf[64] = {};
		if (inet_ntop(AF_INET, &addr.sin_addr, buf, sizeof(buf)) != nullptr) {
			std::string ip(buf);
			if (!ip.empty() && ip != "0.0.0.0" && ip.rfind("127.", 0) != 0) return ip;
		}
	}
	return DetectLocalLanIpv4();
}

struct SessionState {
	SOCKET ctrl = INVALID_SOCKET;
	SOCKET pasvListen = INVALID_SOCKET;
	bool hasActiveAddr = false;
	sockaddr_in activeAddr = {};
	bool loggedIn = false;
	std::string cwd = "/";
	std::string rnfrVirt;
	std::wstring rnfrWin32;
	int64_t restOffset = 0;

	// 4 KB buffered line reader (eliminates per-byte recv/select overhead!)
	char lineBuf[4096];
	int lineBufPos = 0;
	int lineBufLen = 0;
};

static bool RecvLineBuffered(SessionState& st, std::string& outLine)
{
	outLine.clear();
	while (g_running.load()) {
		while (st.lineBufPos < st.lineBufLen) {
			char ch = st.lineBuf[st.lineBufPos++];
			if (ch == \'\\n\') {
				outLine = TrimCrLf(outLine);
				return true;
			}
			if (outLine.size() < 4096) {
				outLine.push_back(ch);
			}
		}
		st.lineBufPos = 0;
		st.lineBufLen = 0;
		if (!WaitReadable(st.ctrl, 200)) continue;
		int r = recv(st.ctrl, st.lineBuf, (int)sizeof(st.lineBuf), 0);
		if (r <= 0) return false;
		st.lineBufLen = r;
	}
	return false;
}

static SOCKET OpenDataConnection(SessionState& st)
{
	SOCKET data = INVALID_SOCKET;
	if (st.pasvListen != INVALID_SOCKET) {
		if (WaitReadable(st.pasvListen, 10000)) {
			data = accept(st.pasvListen, nullptr, nullptr);
		}
		CloseSockSafe(st.pasvListen, true);
	} else if (st.hasActiveAddr) {
		st.hasActiveAddr = false;
		data = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
		if (data != INVALID_SOCKET) {
			if (connect(data, (sockaddr*)&st.activeAddr, sizeof(st.activeAddr)) != 0) {
				CloseSockSafe(data, false);
			}
		}
	}
	if (data != INVALID_SOCKET) {
		TuneDataSocket(data);
	}
	return data;
}

static bool CreatePasvListener(SessionState& st, unsigned short& outPort)
{
	CloseSockSafe(st.pasvListen, true);
	st.hasActiveAddr = false;
	SOCKET ls = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
	if (ls == INVALID_SOCKET) return false;
	int opt = 1;
	setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, (const char*)&opt, sizeof(opt));
	sockaddr_in addr = {};
	addr.sin_family = AF_INET;
	addr.sin_addr.s_addr = htonl(INADDR_ANY);
	addr.sin_port = 0;
	if (bind(ls, (sockaddr*)&addr, sizeof(addr)) != 0 || listen(ls, 1) != 0) {
		CloseSockSafe(ls, true);
		return false;
	}
	int len = sizeof(addr);
	if (getsockname(ls, (sockaddr*)&addr, &len) != 0) {
		CloseSockSafe(ls, true);
		return false;
	}
	outPort = ntohs(addr.sin_port);
	st.pasvListen = ls;
	return true;
}

static void HandleClient(SOCKET clientSock)
{
	HRESULT hrCom = RoInitialize(RO_INIT_MULTITHREADED);
	SessionState st;
	st.ctrl = clientSock;
	try {
		TuneControlSocket(st.ctrl);
		SendReply(st.ctrl, "220 PsychEngine Xbox FTP Ready");

		std::string line;
		std::vector<char> ioBuf(IO_BUF_SIZE);

		while (g_running.load() && RecvLineBuffered(st, line)) {
			if (line.empty()) continue;
			size_t sp = line.find(\' \');
			std::string cmd = ToUpperAscii(sp == std::string::npos ? line : line.substr(0, sp));
			std::string arg = (sp == std::string::npos) ? "" : TrimSpaces(line.substr(sp + 1));

			if (cmd == "USER") {
				SendReply(st.ctrl, "331 Login OK, send any password.");
			} else if (cmd == "PASS") {
				st.loggedIn = true;
				SendReply(st.ctrl, "230 Logged in.");
			} else if (cmd == "ACCT" || cmd == "NOOP" || cmd == "ALLO") {
				SendReply(st.ctrl, "200 OK.");
			} else if (cmd == "QUIT") {
				SendReply(st.ctrl, "221 Goodbye.");
				break;
			} else if (cmd == "SYST") {
				SendReply(st.ctrl, "215 UNIX Type: L8");
			} else if (cmd == "FEAT") {
				std::string feat = "211-Features:\\r\\n UTF8\\r\\n SIZE\\r\\n MDTM\\r\\n MLST type*;size*;modify*;\\r\\n MLSD\\r\\n PASV\\r\\n EPSV\\r\\n REST STREAM\\r\\n211 End";
				SendReply(st.ctrl, feat);
			} else if (cmd == "OPTS" || cmd == "TYPE" || cmd == "MODE" || cmd == "STRU") {
				SendReply(st.ctrl, "200 OK.");
			} else if (cmd == "ABOR") {
				CloseSockSafe(st.pasvListen, true);
				st.hasActiveAddr = false;
				SendReply(st.ctrl, "226 Abort successful.");
			} else if (!st.loggedIn) {
				SendReply(st.ctrl, "530 Please login with USER and PASS.");
			} else if (cmd == "PWD" || cmd == "XPWD") {
				SendReply(st.ctrl, "257 \\"" + st.cwd + "\\" is current directory.");
			} else if (cmd == "CWD" || cmd == "XCWD") {
				std::string virt;
				std::wstring winP;
				bool isVRoot = false;
				if (NormalizeVirtualPath(st.cwd, arg, virt, winP, isVRoot) && (isVRoot || DirExistsAnyW(winP))) {
					st.cwd = virt;
					SendReply(st.ctrl, "250 Directory changed to " + st.cwd);
				} else {
					SendReply(st.ctrl, "550 Directory not found.");
				}
			} else if (cmd == "CDUP" || cmd == "XCUP") {
				std::string virt;
				std::wstring winP;
				bool isVRoot = false;
				if (NormalizeVirtualPath(st.cwd, "..", virt, winP, isVRoot)) {
					st.cwd = virt;
					SendReply(st.ctrl, "250 Directory changed to " + st.cwd);
				} else {
					SendReply(st.ctrl, "550 Failed to change directory.");
				}
			} else if (cmd == "PASV") {
				unsigned short port = 0;
				if (!CreatePasvListener(st, port)) {
					SendReply(st.ctrl, "425 Cannot open passive socket.");
					continue;
				}
				std::string ip = GetSocketLocalIpv4(st.ctrl);
				int h[4] = { 127, 0, 0, 1 };
				ParseDotInts4(ip, h);
				char resp[128] = {};
				snprintf(resp, sizeof(resp), "227 Entering Passive Mode (%d,%d,%d,%d,%d,%d).",
					h[0], h[1], h[2], h[3], (port >> 8) & 0xFF, port & 0xFF);
				SendReply(st.ctrl, resp);
			} else if (cmd == "EPSV") {
				unsigned short port = 0;
				if (!CreatePasvListener(st, port)) {
					SendReply(st.ctrl, "425 Cannot open extended passive socket.");
					continue;
				}
				char resp[128] = {};
				snprintf(resp, sizeof(resp), "229 Entering Extended Passive Mode (|||%u|).", (unsigned int)port);
				SendReply(st.ctrl, resp);
			} else if (cmd == "PORT") {
				CloseSockSafe(st.pasvListen, true);
				int p[6] = {};
				if (ParseCommaInts6(arg, p)) {
					char ipBuf[32] = {};
					snprintf(ipBuf, sizeof(ipBuf), "%d.%d.%d.%d", p[0], p[1], p[2], p[3]);
					memset(&st.activeAddr, 0, sizeof(st.activeAddr));
					st.activeAddr.sin_family = AF_INET;
					inet_pton(AF_INET, ipBuf, &st.activeAddr.sin_addr);
					st.activeAddr.sin_port = htons((unsigned short)((p[4] << 8) | p[5]));
					st.hasActiveAddr = true;
					SendReply(st.ctrl, "200 PORT command successful.");
				} else {
					SendReply(st.ctrl, "501 Invalid PORT syntax.");
				}
			} else if (cmd == "REST") {
				int64_t off = 0;
				ParseRestOffset(arg, off);
				if (off < 0) off = 0;
				st.restOffset = off;
				char resp[96] = {};
				snprintf(resp, sizeof(resp), "350 Restarting at %lld.", (long long)off);
				SendReply(st.ctrl, resp);
			} else if (cmd == "SIZE") {
				std::string virt;
				std::wstring winP;
				bool isVRoot = false;
				WIN32_FILE_ATTRIBUTE_DATA fad = {};
				if (NormalizeVirtualPath(st.cwd, arg, virt, winP, isVRoot) && !isVRoot
					&& GetAttrsAnyW(winP.c_str(), &fad)
					&& (fad.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0) {
					uint64_t sz = ((uint64_t)fad.nFileSizeHigh << 32) | (uint64_t)fad.nFileSizeLow;
					char resp[96] = {};
					snprintf(resp, sizeof(resp), "213 %llu", (unsigned long long)sz);
					SendReply(st.ctrl, resp);
				} else {
					SendReply(st.ctrl, "550 File not found.");
				}
			} else if (cmd == "MDTM") {
				std::string virt;
				std::wstring winP;
				bool isVRoot = false;
				WIN32_FILE_ATTRIBUTE_DATA fad = {};
				if (NormalizeVirtualPath(st.cwd, arg, virt, winP, isVRoot) && !isVRoot && GetAttrsAnyW(winP.c_str(), &fad)) {
					SendReply(st.ctrl, "213 " + FormatMlsdTime(fad.ftLastWriteTime));
				} else {
					SendReply(st.ctrl, "550 Path not found.");
				}
			} else if (cmd == "MLST") {
				std::string virt;
				std::wstring winP;
				bool isVRoot = false;
				WIN32_FILE_ATTRIBUTE_DATA fad = {};
				if (NormalizeVirtualPath(st.cwd, arg, virt, winP, isVRoot)) {
					if (isVRoot) {
						std::string msg = "250-Listing /\\r\\n type=dir;size=0;modify=20270101000000; /\\r\\n250 End.";
						SendReply(st.ctrl, msg);
					} else if (GetAttrsAnyW(winP.c_str(), &fad)) {
						bool isDir = (fad.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
						uint64_t sz = ((uint64_t)fad.nFileSizeHigh << 32) | (uint64_t)fad.nFileSizeLow;
						std::string msg = "250-Listing " + virt + "\\r\\n type=" + (isDir ? "dir" : "file")
							+ ";size=" + std::to_string((unsigned long long)sz)
							+ ";modify=" + FormatMlsdTime(fad.ftLastWriteTime)
							+ "; " + virt + "\\r\\n250 End.";
						SendReply(st.ctrl, msg);
					} else {
						SendReply(st.ctrl, "550 Path not found.");
					}
				} else {
					SendReply(st.ctrl, "550 Path not found.");
				}
			} else if (cmd == "LIST" || cmd == "NLST" || cmd == "MLSD") {
				std::string targetArg = (cmd == "MLSD") ? arg : StripListFlags(arg);
				std::string virt;
				std::wstring winP;
				bool isVRoot = false;
				if (!NormalizeVirtualPath(st.cwd, targetArg, virt, winP, isVRoot)) {
					SendReply(st.ctrl, "550 Path not found.");
					continue;
				}
				if (isVRoot) {
					SendReply(st.ctrl, "150 Opening data connection.");
					SOCKET data = OpenDataConnection(st);
					if (data == INVALID_SOCKET) {
						SendReply(st.ctrl, "425 Can\'t open data connection.");
						continue;
					}
					std::vector<std::string> names;
					{
						std::lock_guard<std::mutex> lk(g_stateMutex);
						for (const auto& r : g_roots) names.push_back(r.virtName);
					}
					bool ok = true;
					for (const auto& nm : names) {
						std::string row = FormatVirtualDirRow(cmd, nm);
						if (!SendAll(data, row.c_str(), (int)row.size())) { ok = false; break; }
					}
					CloseSockSafe(data, false);
					SendReply(st.ctrl, ok ? "226 Transfer complete." : "426 Connection closed.");
					continue;
				}

				WIN32_FILE_ATTRIBUTE_DATA fad = {};
				if (!GetAttrsAnyW(winP.c_str(), &fad)) {
					SendReply(st.ctrl, "550 Path not found.");
					continue;
				}
				SendReply(st.ctrl, "150 Opening data connection.");
				SOCKET data = OpenDataConnection(st);
				if (data == INVALID_SOCKET) {
					SendReply(st.ctrl, "425 Can\'t open data connection.");
					continue;
				}
				bool ok = true;
				if ((fad.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
					std::wstring pattern = winP + L"\\\\*";
					WIN32_FIND_DATAW fd = {};
					HANDLE hFind = OpenFindFirstAnyW(pattern.c_str(), &fd);
					if (hFind != INVALID_HANDLE_VALUE) {
						do {
							if (wcscmp(fd.cFileName, L".") == 0 || wcscmp(fd.cFileName, L"..") == 0) continue;
							std::string nameUtf8 = WideToUtf8(fd.cFileName);
							std::string row;
							if (cmd == "NLST") {
								row = nameUtf8 + "\\r\\n";
							} else if (cmd == "MLSD") {
								bool isDir = (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
								uint64_t sz = ((uint64_t)fd.nFileSizeHigh << 32) | (uint64_t)fd.nFileSizeLow;
								row = std::string("type=") + (isDir ? "dir" : "file")
									+ ";size=" + std::to_string((unsigned long long)sz)
									+ ";modify=" + FormatMlsdTime(fd.ftLastWriteTime)
									+ "; " + nameUtf8 + "\\r\\n";
							} else {
								row = FormatListLine(fd, nameUtf8);
							}
							if (!SendAll(data, row.c_str(), (int)row.size())) { ok = false; break; }
						} while (g_running.load() && FindNextFileW(hFind, &fd));
						FindClose(hFind);
					}
				} else {
					size_t slash = winP.find_last_of(L\'\\\\\');
					std::string leaf = WideToUtf8(slash == std::wstring::npos ? winP : winP.substr(slash + 1));
					WIN32_FIND_DATAW fd = {};
					fd.dwFileAttributes = fad.dwFileAttributes;
					fd.ftLastWriteTime = fad.ftLastWriteTime;
					fd.nFileSizeHigh = fad.nFileSizeHigh;
					fd.nFileSizeLow = fad.nFileSizeLow;
					std::string row = (cmd == "NLST") ? (leaf + "\\r\\n") : FormatListLine(fd, leaf);
					ok = SendAll(data, row.c_str(), (int)row.size());
				}
				CloseSockSafe(data, false);
				SendReply(st.ctrl, ok ? "226 Transfer complete." : "426 Connection closed.");
			} else if (cmd == "RETR") {
				std::string virt;
				std::wstring winP;
				bool isVRoot = false;
				if (!NormalizeVirtualPath(st.cwd, arg, virt, winP, isVRoot) || isVRoot) {
					st.restOffset = 0;
					SendReply(st.ctrl, "550 Invalid path.");
					continue;
				}
				HANDLE hFile = OpenFileReadW(winP.c_str());
				if (hFile == INVALID_HANDLE_VALUE) {
					st.restOffset = 0;
					SendReply(st.ctrl, "550 Failed to open file.");
					continue;
				}
				if (st.restOffset > 0) {
					LARGE_INTEGER li = {};
					li.QuadPart = st.restOffset;
					SetFilePointerEx(hFile, li, nullptr, FILE_BEGIN);
					st.restOffset = 0;
				}
				SendReply(st.ctrl, "150 Opening data connection for download.");
				SOCKET data = OpenDataConnection(st);
				if (data == INVALID_SOCKET) {
					CloseHandle(hFile);
					SendReply(st.ctrl, "425 Can\'t open data connection.");
					continue;
				}
				bool ok = true;
				DWORD bytesRead = 0;
				while (g_running.load() && ReadFile(hFile, ioBuf.data(), (DWORD)ioBuf.size(), &bytesRead, nullptr) && bytesRead > 0) {
					if (!SendAll(data, ioBuf.data(), (int)bytesRead)) { ok = false; break; }
				}
				CloseHandle(hFile);
				CloseSockSafe(data, false);
				SendReply(st.ctrl, ok ? "226 Transfer complete." : "426 Transfer aborted.");
			} else if (cmd == "STOR" || cmd == "APPE") {
				std::string virt;
				std::wstring winP;
				bool isVRoot = false;
				if (!NormalizeVirtualPath(st.cwd, arg, virt, winP, isVRoot) || isVRoot || virt == "/") {
					st.restOffset = 0;
					SendReply(st.ctrl, "550 Entra primero en una carpeta USB.");
					continue;
				}
				bool isAppend = (cmd == "APPE");
				DWORD disp = (isAppend || st.restOffset > 0) ? OPEN_ALWAYS : CREATE_ALWAYS;
				HANDLE hFile = OpenFileWriteW(winP.c_str(), disp);
				if (hFile == INVALID_HANDLE_VALUE) {
					st.restOffset = 0;
					SendReply(st.ctrl, "550 Cannot create file (revisa permisos/ruta).");
					continue;
				}
				if (isAppend) {
					LARGE_INTEGER zero = {};
					SetFilePointerEx(hFile, zero, nullptr, FILE_END);
					st.restOffset = 0;
				} else if (st.restOffset > 0) {
					LARGE_INTEGER li = {};
					li.QuadPart = st.restOffset;
					SetFilePointerEx(hFile, li, nullptr, FILE_BEGIN);
					st.restOffset = 0;
				}
				SendReply(st.ctrl, "150 Opening data connection for upload.");
				SOCKET data = OpenDataConnection(st);
				if (data == INVALID_SOCKET) {
					CloseHandle(hFile);
					SendReply(st.ctrl, "425 Can\'t open data connection.");
					continue;
				}
				bool ok = true;
				while (g_running.load()) {
					int r = recv(data, ioBuf.data(), (int)ioBuf.size(), 0);
					if (r == 0) break;
					if (r < 0) { ok = false; break; }
					DWORD written = 0;
					if (!WriteFile(hFile, ioBuf.data(), (DWORD)r, &written, nullptr) || written != (DWORD)r) {
						ok = false;
						break;
					}
				}
				CloseHandle(hFile);
				CloseSockSafe(data, false);
				if (ok) {
					g_changeCount.fetch_add(1);
					SendReply(st.ctrl, "226 Transfer complete.");
				} else {
					SendReply(st.ctrl, "451 Write error during transfer.");
				}
			} else if (cmd == "DELE") {
				std::string virt;
				std::wstring winP;
				bool isVRoot = false;
				if (NormalizeVirtualPath(st.cwd, arg, virt, winP, isVRoot) && !isVRoot && virt != "/" && DeleteFileAnyW(winP.c_str())) {
					g_changeCount.fetch_add(1);
					SendReply(st.ctrl, "250 File deleted.");
				} else {
					SendReply(st.ctrl, "550 Could not delete file.");
				}
			} else if (cmd == "MKD" || cmd == "XMKD") {
				std::string virt;
				std::wstring winP;
				bool isVRoot = false;
				if (NormalizeVirtualPath(st.cwd, arg, virt, winP, isVRoot) && !isVRoot && virt != "/" && CreateDirAnyW(winP.c_str())) {
					g_changeCount.fetch_add(1);
					SendReply(st.ctrl, "257 \\"" + virt + "\\" created.");
				} else {
					SendReply(st.ctrl, "550 Could not create directory.");
				}
			} else if (cmd == "RMD" || cmd == "XRMD") {
				std::string virt;
				std::wstring winP;
				bool isVRoot = false;
				if (NormalizeVirtualPath(st.cwd, arg, virt, winP, isVRoot) && !isVRoot && virt != "/" && RemoveDirAnyW(winP.c_str())) {
					g_changeCount.fetch_add(1);
					SendReply(st.ctrl, "250 Directory removed.");
				} else {
					SendReply(st.ctrl, "550 Could not remove directory.");
				}
			} else if (cmd == "RNFR") {
				std::string virt;
				std::wstring winP;
				bool isVRoot = false;
				WIN32_FILE_ATTRIBUTE_DATA fad = {};
				if (NormalizeVirtualPath(st.cwd, arg, virt, winP, isVRoot) && !isVRoot && virt != "/" && GetAttrsAnyW(winP.c_str(), &fad)) {
					st.rnfrVirt = virt;
					st.rnfrWin32 = winP;
					SendReply(st.ctrl, "350 Ready for RNTO.");
				} else {
					st.rnfrVirt.clear();
					st.rnfrWin32.clear();
					SendReply(st.ctrl, "550 Source path not found.");
				}
			} else if (cmd == "RNTO") {
				if (st.rnfrWin32.empty()) {
					SendReply(st.ctrl, "503 Send RNFR first.");
					continue;
				}
				std::string virt;
				std::wstring winP;
				bool isVRoot = false;
				if (NormalizeVirtualPath(st.cwd, arg, virt, winP, isVRoot) && !isVRoot && virt != "/" && MovePathAnyW(st.rnfrWin32.c_str(), winP.c_str())) {
					g_changeCount.fetch_add(1);
					SendReply(st.ctrl, "250 Rename successful.");
				} else {
					SendReply(st.ctrl, "550 Rename failed.");
				}
				st.rnfrVirt.clear();
				st.rnfrWin32.clear();
			} else if (cmd == "STAT") {
				SendReply(st.ctrl, "211 PsychEngine Xbox FTP running.");
			} else {
				SendReply(st.ctrl, "502 Command not implemented.");
			}
		}
	} catch (...) {}

	CloseSockSafe(st.pasvListen, true);
	CloseSockSafe(st.ctrl, false);
	g_activeClients.fetch_sub(1);
	if (SUCCEEDED(hrCom)) RoUninitialize();
}

// AcceptLoop owns listenSock and closes it itself on exit (zero concurrent select/closesocket crash!)
static void AcceptLoop(SOCKET listenSock)
{
	HRESULT hrCom = RoInitialize(RO_INIT_MULTITHREADED);
	try {
		while (g_running.load()) {
			if (!WaitReadable(listenSock, 100)) continue;
			if (!g_running.load()) break;
			SOCKET client = accept(listenSock, nullptr, nullptr);
			if (client == INVALID_SOCKET) {
				if (!g_running.load()) break;
				continue;
			}
			if (g_activeClients.load() >= MAX_CLIENTS) {
				SendReply(client, "421 Too many connections.");
				CloseSockSafe(client, false);
				continue;
			}
			g_activeClients.fetch_add(1);
			try {
				std::thread(HandleClient, client).detach();
			} catch (...) {
				g_activeClients.fetch_sub(1);
				CloseSockSafe(client, false);
			}
		}
	} catch (...) {}
	CloseSockSafe(listenSock, true);
	if (SUCCEEDED(hrCom)) RoUninitialize();
}

static bool StartServer(int port, const char* preferredModsUtf8, const char* localFallbackModsUtf8)
{
	std::lock_guard<std::mutex> life(g_lifecycleMutex);
	if (g_running.load()) return true;

	// Ensure previous accept thread is always joined before reassigning g_acceptThread
	if (g_acceptThread.joinable() && std::this_thread::get_id() != g_acceptThread.get_id()) {
		try { g_acceptThread.join(); } catch (...) {}
	}

	if (port <= 0 || port > 65535) port = 2121;

	SetLastErrorStr("");
	if (!ResolveModsRoots(preferredModsUtf8 ? preferredModsUtf8 : "", localFallbackModsUtf8 ? localFallbackModsUtf8 : "")) {
		return false;
	}
	if (!EnsureWsa()) {
		SetLastErrorStr("WSAStartup fallo");
		return false;
	}

	SOCKET ls = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
	if (ls == INVALID_SOCKET) {
		SetLastErrorStr("No se pudo crear socket TCP");
		return false;
	}

	int opt = 1;
	setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, (const char*)&opt, sizeof(opt));

	sockaddr_in addr = {};
	addr.sin_family = AF_INET;
	addr.sin_addr.s_addr = htonl(INADDR_ANY);
	addr.sin_port = htons((unsigned short)port);

	if (bind(ls, (sockaddr*)&addr, sizeof(addr)) != 0) {
		int err = WSAGetLastError();
		CloseSockSafe(ls, true);
		SetLastErrorStr("bind() fallo en puerto " + std::to_string(port) + " (err " + std::to_string(err) + ")");
		return false;
	}
	if (listen(ls, SOMAXCONN) != 0) {
		int err = WSAGetLastError();
		CloseSockSafe(ls, true);
		SetLastErrorStr("listen() fallo (err " + std::to_string(err) + ")");
		return false;
	}

	std::string ip = DetectLocalLanIpv4();
	{
		std::lock_guard<std::mutex> lk(g_stateMutex);
		g_localIp = ip;
		g_lastError.clear();
	}
	g_port.store(port);
	g_activeClients.store(0);
	g_running.store(true);

	try {
		g_acceptThread = std::thread(AcceptLoop, ls);
	} catch (...) {
		g_running.store(false);
		CloseSockSafe(ls, true);
		SetLastErrorStr("No se pudo iniciar hilo FTP");
		return false;
	}
	return true;
}

static void StopServer()
{
	std::lock_guard<std::mutex> life(g_lifecycleMutex);
	g_running.store(false);
	if (g_acceptThread.joinable() && std::this_thread::get_id() != g_acceptThread.get_id()) {
		try { g_acceptThread.join(); } catch (...) {}
	}
}

static std::string GetLocalIpCached()
{
	std::lock_guard<std::mutex> lk(g_stateMutex);
	return g_localIp;
}

static std::string GetRootUtf8()
{
	std::lock_guard<std::mutex> lk(g_stateMutex);
	return g_rootUtf8;
}

static std::string GetRootLabel()
{
	std::lock_guard<std::mutex> lk(g_stateMutex);
	return g_rootLabel;
}

static std::string GetLastErrorMsg()
{
	std::lock_guard<std::mutex> lk(g_stateMutex);
	return g_lastError;
}

} // namespace psych_uwp_ftp
')
class XboxFtpServer
{
	public static inline final DEFAULT_PORT:Int = 2121;

	public static function start(port:Int = DEFAULT_PORT):Bool
	{
		final prefMods:String = StorageUtil.getExternalStorageDirectory() + 'mods';
		final localFallback:String = StorageUtil.getStorageDirectory() + 'mods';
		return untyped __cpp__('psych_uwp_ftp::StartServer({0}, {1}.utf8_str(), {2}.utf8_str())', port, prefMods, localFallback);
	}

	public static function stop():Void
	{
		untyped __cpp__('psych_uwp_ftp::StopServer()');
	}

	public static function toggle(port:Int = DEFAULT_PORT):Bool
	{
		if (isRunning())
		{
			stop();
			return false;
		}
		return start(port);
	}

	public static function isRunning():Bool
	{
		return untyped __cpp__('psych_uwp_ftp::g_running.load()');
	}

	public static function getPort():Int
	{
		return untyped __cpp__('psych_uwp_ftp::g_port.load()');
	}

	public static function getIp():String
	{
		return untyped __cpp__('::String(psych_uwp_ftp::GetLocalIpCached().c_str())');
	}

	public static function getUrl():String
	{
		return 'ftp://' + getIp() + ':' + getPort();
	}

	public static function getRootLabel():String
	{
		return untyped __cpp__('::String(psych_uwp_ftp::GetRootLabel().c_str())');
	}

	public static function getRootPath():String
	{
		return untyped __cpp__('::String(psych_uwp_ftp::GetRootUtf8().c_str())');
	}

	public static function getLastError():String
	{
		return untyped __cpp__('::String(psych_uwp_ftp::GetLastErrorMsg().c_str())');
	}

	public static function getActiveClients():Int
	{
		return untyped __cpp__('psych_uwp_ftp::g_activeClients.load()');
	}

	public static function getChangeCount():Int
	{
		return untyped __cpp__('psych_uwp_ftp::g_changeCount.load()');
	}

	public static function clearChangeCount():Void
	{
		untyped __cpp__('psych_uwp_ftp::g_changeCount.store(0)');
	}

	public static function getStorageBadge(modFolder:String):String
	{
		final activeRoot:String = StorageUtil.getExternalStorageDirectory();
		final modStr:String = (modFolder != null) ? modFolder : '';
		return untyped __cpp__('::String(psych_uwp_ftp::GetStorageBadgeForMod({0}.utf8_str(), {1}.utf8_str()).c_str())', activeRoot, modStr);
	}
}
#end
