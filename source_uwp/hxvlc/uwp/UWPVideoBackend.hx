package hxvlc.uwp;

#if winrt
import haxe.io.BytesData;

@:cppFileCode('
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <Windows.h>
#include <fileapifromapp.h>
#include <objbase.h>
#include <d3d11.h>
#include <d3d11_1.h>
#include <dxgi1_2.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <mftransform.h>
#include <mferror.h>
#include <xaudio2.h>
#include <wrl/client.h>
#include <roapi.h>
#include <atomic>
#include <memory>
#include <new>
#include <map>
#include <string>
#include <vector>
#include <deque>
#include <thread>
#include <cmath>
#include <stdio.h>
#include <stdint.h>
#include <string.h>

#pragma comment(lib, "d3d11.lib")
#pragma comment(lib, "dxgi.lib")
#pragma comment(lib, "mfplat.lib")
#pragma comment(lib, "mfreadwrite.lib")
#pragma comment(lib, "mfuuid.lib")
#pragma comment(lib, "xaudio2.lib")

extern "C" {
typedef void* (*PsychUwpVideoBrokerOpenHandleFn)(const wchar_t*, unsigned long, unsigned long, unsigned long);
extern PsychUwpVideoBrokerOpenHandleFn g_psych_uwp_broker_open_fn;
void* PsychUwpResolveStorageFileForPath(const wchar_t*);
}

namespace hxvlc_uwp_native {

static INIT_ONCE g_lockOnce = INIT_ONCE_STATIC_INIT;
static INIT_ONCE g_d3dOnce = INIT_ONCE_STATIC_INIT;
static INIT_ONCE g_mfOnce = INIT_ONCE_STATIC_INIT;
static INIT_ONCE g_audioOnce = INIT_ONCE_STATIC_INIT;
static INIT_ONCE g_logOnce = INIT_ONCE_STATIC_INIT;

static CRITICAL_SECTION g_d3dLock;
static CRITICAL_SECTION g_mapLock;
static CRITICAL_SECTION g_audioLock;
static CRITICAL_SECTION g_logLock;
static CRITICAL_SECTION g_logFlushLock;

static Microsoft::WRL::ComPtr<ID3D11Device> g_d3dDevice;
static Microsoft::WRL::ComPtr<ID3D11DeviceContext> g_d3dContext;
static Microsoft::WRL::ComPtr<IMFDXGIDeviceManager> g_dxgiManager;
static UINT g_dxgiResetToken = 0;

static IXAudio2* g_xaudio = nullptr;
static IXAudio2MasteringVoice* g_masterVoice = nullptr;

static int g_nextId = 1;
static std::atomic<int> g_activeVideoCount{0};
static const GUID kGuidNull = { 0, 0, 0, { 0, 0, 0, 0, 0, 0, 0, 0 } };

static bool g_isXboxConsole = false;
static double g_qpcFreqInvMs = 0.0;
static uint8_t g_clipLut[1024]; // indexed by (val + 384), clamped [0..255]

// Async VideoSprite diagnostic logger toggled from Graphics Settings (<USB>:/xbox/videosprite_perf.log)
static std::atomic<bool> g_enableVideoPerfLog{false};
static std::atomic<bool> g_logInitDone{false};
static HANDLE g_logEvent = nullptr;
static std::deque<std::string> g_logQueue;
static std::atomic<bool> g_logWorkerStarted{false};
static std::wstring g_logPathCache;
static ULONGLONG g_logPathCheckTick = 0;
static ULONGLONG g_logStartTick = 0;

static BOOL CALLBACK InitLocksCallback(PINIT_ONCE, PVOID, PVOID*)
{
	InitializeCriticalSection(&g_d3dLock);
	InitializeCriticalSection(&g_mapLock);
	InitializeCriticalSection(&g_audioLock);
	LARGE_INTEGER qpcFreq = {};
	if (QueryPerformanceFrequency(&qpcFreq) && qpcFreq.QuadPart > 0) {
		g_qpcFreqInvMs = 1000.0 / (double)qpcFreq.QuadPart;
	}
	for (int i = 0; i < 1024; ++i) {
		int v = i - 384;
		if (v < 0) v = 0;
		if (v > 255) v = 255;
		g_clipLut[i] = (uint8_t)v;
	}
	try {
		auto vi = Windows::System::Profile::AnalyticsInfo::VersionInfo;
		if (vi != nullptr && vi->DeviceFamily != nullptr) {
			std::wstring fam = vi->DeviceFamily->Data();
			if (fam == L"Windows.Xbox") {
				g_isXboxConsole = true;
			}
		}
	} catch (...) {}
	return TRUE;
}

static void EnsureLocks()
{
	InitOnceExecuteOnce(&g_lockOnce, InitLocksCallback, nullptr, nullptr);
}

static inline double QpcNowMs()
{
	if (g_qpcFreqInvMs == 0.0) {
		EnsureLocks();
	}
	if (g_qpcFreqInvMs > 0.0) {
		LARGE_INTEGER ctr = {};
		QueryPerformanceCounter(&ctr);
		return (double)ctr.QuadPart * g_qpcFreqInvMs;
	}
	return (double)GetTickCount64();
}

static BOOL CALLBACK InitMfCallback(PINIT_ONCE, PVOID, PVOID*)
{
	EnsureLocks();
	MFStartup(MF_VERSION, MFSTARTUP_FULL);
	return TRUE;
}

static void EnsureMF()
{
	InitOnceExecuteOnce(&g_mfOnce, InitMfCallback, nullptr, nullptr);
}

static BOOL CALLBACK InitD3DCallback(PINIT_ONCE, PVOID, PVOID*)
{
	EnsureLocks();
	EnsureMF();
	UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
	D3D_FEATURE_LEVEL levels[] = {
		D3D_FEATURE_LEVEL_11_1,
		D3D_FEATURE_LEVEL_11_0,
		D3D_FEATURE_LEVEL_10_1,
		D3D_FEATURE_LEVEL_10_0
	};
	D3D_FEATURE_LEVEL flOut = D3D_FEATURE_LEVEL_11_0;
	HRESULT hr = D3D11CreateDevice(
		nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, flags | D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
		levels, ARRAYSIZE(levels), D3D11_SDK_VERSION,
		&g_d3dDevice, &flOut, &g_d3dContext
	);
	if (FAILED(hr)) {
		hr = D3D11CreateDevice(
			nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, flags,
			levels, ARRAYSIZE(levels), D3D11_SDK_VERSION,
			&g_d3dDevice, &flOut, &g_d3dContext
		);
	}
	if (FAILED(hr)) {
		hr = D3D11CreateDevice(
			nullptr, D3D_DRIVER_TYPE_WARP, nullptr, flags,
			levels, ARRAYSIZE(levels), D3D11_SDK_VERSION,
			&g_d3dDevice, &flOut, &g_d3dContext
		);
	}
	if (SUCCEEDED(hr) && g_d3dDevice) {
		Microsoft::WRL::ComPtr<ID3D10Multithread> mt;
		if (SUCCEEDED(g_d3dDevice.As(&mt)) && mt) {
			mt->SetMultithreadProtected(TRUE);
		}
		if (SUCCEEDED(MFCreateDXGIDeviceManager(&g_dxgiResetToken, &g_dxgiManager)) && g_dxgiManager) {
			if (FAILED(g_dxgiManager->ResetDevice(g_d3dDevice.Get(), g_dxgiResetToken))) {
				g_dxgiManager.Reset();
			}
		}
	}
	return TRUE;
}

static void EnsureD3D()
{
	InitOnceExecuteOnce(&g_d3dOnce, InitD3DCallback, nullptr, nullptr);
}

static BOOL CALLBACK InitAudioCallback(PINIT_ONCE, PVOID, PVOID*)
{
	EnsureLocks();
	HRESULT hr = XAudio2Create(&g_xaudio, 0, XAUDIO2_DEFAULT_PROCESSOR);
	if (SUCCEEDED(hr) && g_xaudio) {
		hr = g_xaudio->CreateMasteringVoice(&g_masterVoice);
		if (FAILED(hr)) {
			g_xaudio->Release();
			g_xaudio = nullptr;
			g_masterVoice = nullptr;
		}
	}
	return TRUE;
}

static void EnsureXAudio2()
{
	InitOnceExecuteOnce(&g_audioOnce, InitAudioCallback, nullptr, nullptr);
}

static std::wstring ResolveVideoLogPath()
{
	const ULONGLONG now = GetTickCount64();
	if (!g_logPathCache.empty() && (now - g_logPathCheckTick) < 10000ULL) {
		return g_logPathCache;
	}
	g_logPathCheckTick = now;

	const wchar_t driveOrder[] = L"DEFGHIJKMNOPQRSUVWYZ";
	for (size_t i = 0; driveOrder[i] != 0; ++i) {
		std::wstring xboxDir = std::wstring(1, driveOrder[i]) + L":\\\\xbox";
		WIN32_FILE_ATTRIBUTE_DATA fad = {};
		if (GetFileAttributesExFromAppW(xboxDir.c_str(), GetFileExInfoStandard, &fad)
			&& (fad.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
			g_logPathCache = xboxDir + L"\\\\videosprite_perf.log";
			return g_logPathCache;
		}
		if (GetFileAttributesExW(xboxDir.c_str(), GetFileExInfoStandard, &fad)
			&& (fad.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
			g_logPathCache = xboxDir + L"\\\\videosprite_perf.log";
			return g_logPathCache;
		}
	}

	try {
		auto localFolder = Windows::Storage::ApplicationData::Current->LocalFolder;
		if (localFolder != nullptr && localFolder->Path != nullptr) {
			std::wstring lp = localFolder->Path->Data();
			while (lp.size() > 3 && lp.back() == L\'\\\\\') lp.pop_back();
			g_logPathCache = lp + L"\\\\videosprite_perf.log";
			return g_logPathCache;
		}
	} catch (...) {}
	return L"";
}

static void FlushVideoLogQueue()
{
	EnterCriticalSection(&g_logFlushLock);
	std::deque<std::string> batch;
	EnterCriticalSection(&g_logLock);
	if (!g_logQueue.empty()) {
		batch.swap(g_logQueue);
	}
	LeaveCriticalSection(&g_logLock);
	if (batch.empty()) {
		LeaveCriticalSection(&g_logFlushLock);
		return;
	}

	std::wstring path = ResolveVideoLogPath();
	if (path.empty()) {
		LeaveCriticalSection(&g_logFlushLock);
		return;
	}

	CREATEFILE2_EXTENDED_PARAMETERS ext = {};
	ext.dwSize = sizeof(ext);
	ext.dwFileAttributes = FILE_ATTRIBUTE_NORMAL;
	ext.dwFileFlags = FILE_FLAG_SEQUENTIAL_SCAN;
	HANDLE h = CreateFile2FromAppW(path.c_str(), GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, OPEN_ALWAYS, &ext);
	if (h == INVALID_HANDLE_VALUE) {
		LeaveCriticalSection(&g_logFlushLock);
		return;
	}

	LARGE_INTEGER zero = {};
	SetFilePointerEx(h, zero, nullptr, FILE_END);
	std::string combined;
	combined.reserve(batch.size() * 96);
	for (const auto& ln : batch) {
		combined += ln;
		combined += "\\r\\n";
	}
	DWORD written = 0;
	WriteFile(h, combined.data(), (DWORD)combined.size(), &written, nullptr);
	CloseHandle(h);
	LeaveCriticalSection(&g_logFlushLock);
}

static BOOL CALLBACK InitLogCallback(PINIT_ONCE, PVOID, PVOID*)
{
	InitializeCriticalSection(&g_logLock);
	InitializeCriticalSection(&g_logFlushLock);
	g_logEvent = CreateEventExW(nullptr, nullptr, 0, EVENT_ALL_ACCESS);
	g_logStartTick = GetTickCount64();
	g_logInitDone.store(true, std::memory_order_release);
	return TRUE;
}

static void EnsureLogWorker()
{
	InitOnceExecuteOnce(&g_logOnce, InitLogCallback, nullptr, nullptr);
	bool expected = false;
	if (g_logWorkerStarted.compare_exchange_strong(expected, true)) {
		std::thread([]() {
			RoInitialize(RO_INIT_MULTITHREADED);
			for (;;) {
				if (g_logEvent != nullptr) {
					WaitForSingleObjectEx(g_logEvent, INFINITE, FALSE);
				} else {
					Sleep(2000);
				}
				FlushVideoLogQueue();
			}
		}).detach();
	}
}

static void FlushVideoLogs(bool sync)
{
	if (!g_enableVideoPerfLog.load(std::memory_order_relaxed)) return;
	InitOnceExecuteOnce(&g_logOnce, InitLogCallback, nullptr, nullptr);
	if (sync) {
		FlushVideoLogQueue();
	} else if (g_logEvent != nullptr) {
		SetEvent(g_logEvent);
	}
}

static void SetVideoPerfLogEnabled(bool enabled)
{
	if (enabled) {
		g_enableVideoPerfLog.store(true, std::memory_order_release);
		return;
	}
	g_enableVideoPerfLog.store(false, std::memory_order_release);
	if (g_logInitDone.load(std::memory_order_acquire)) {
		FlushVideoLogQueue();
		EnterCriticalSection(&g_logLock);
		std::deque<std::string>().swap(g_logQueue);
		LeaveCriticalSection(&g_logLock);
	}
}

static void VideoLogLine(int slotId, const char* msg, bool flushSoon = false)
{
	if (!g_enableVideoPerfLog.load(std::memory_order_relaxed) || !msg) return;
	EnsureLogWorker();
	const ULONGLONG relMs = GetTickCount64() - g_logStartTick;
	char prefix[48] = {};
	snprintf(prefix, sizeof(prefix), "[+%llums] [id=%d] ", (unsigned long long)relMs, slotId);
	std::string line = std::string(prefix) + msg;

	size_t qSize = 0;
	EnterCriticalSection(&g_logLock);
	if (g_logQueue.size() >= 8192) {
		g_logQueue.pop_front();
	}
	g_logQueue.push_back(std::move(line));
	qSize = g_logQueue.size();
	LeaveCriticalSection(&g_logLock);

	if ((flushSoon || qSize >= 7680) && g_logEvent != nullptr) {
		SetEvent(g_logEvent);
	}
}

static std::wstring Utf8ToWide(const char* utf8)
{
	if (!utf8 || !*utf8) return L"";
	int needed = MultiByteToWideChar(CP_UTF8, 0, utf8, -1, nullptr, 0);
	if (needed <= 1) return L"";
	std::wstring out((size_t)(needed - 1), (wchar_t)0);
	MultiByteToWideChar(CP_UTF8, 0, utf8, -1, &out[0], needed);
	return out;
}

static void ClampVideoDims(uint32_t& w, uint32_t& h, uint32_t maxW, uint32_t maxH)
{
	if (w == 0 || h == 0) {
		w = 1280u;
		h = 720u;
		return;
	}
	double sx = (w > maxW) ? ((double)maxW / (double)w) : 1.0;
	double sy = (h > maxH) ? ((double)maxH / (double)h) : 1.0;
	double s = (sx < sy) ? sx : sy;
	if (s < 1.0) {
		w = (uint32_t)(w * s);
		h = (uint32_t)(h * s);
	}
	if (w < 2u) w = 2u;
	if (h < 2u) h = 2u;
	w &= ~1u;
	h &= ~1u;
}

template <typename T>
struct AsyncWaitBox {
	HANDLE evt = nullptr;
	T res = T();
	AsyncWaitBox() { evt = CreateEventExW(nullptr, nullptr, CREATE_EVENT_MANUAL_RESET, EVENT_ALL_ACCESS); }
	~AsyncWaitBox() { if (evt) CloseHandle(evt); }
};

template <typename T>
static T WaitAsyncWorker(Windows::Foundation::IAsyncOperation<T>^ op, DWORD timeoutMs = 8000)
{
	if (op == nullptr) return T();
	auto box = std::make_shared<AsyncWaitBox<T>>();
	if (!box->evt) return T();
	op->Completed = ref new Windows::Foundation::AsyncOperationCompletedHandler<T>(
		[box](Windows::Foundation::IAsyncOperation<T>^ info, Windows::Foundation::AsyncStatus status) {
			if (status == Windows::Foundation::AsyncStatus::Completed) {
				try { box->res = info->GetResults(); } catch (...) {}
			}
			SetEvent(box->evt);
		});
	DWORD wr = WaitForSingleObjectEx(box->evt, timeoutMs, FALSE);
	if (wr != WAIT_OBJECT_0) {
		try { op->Cancel(); } catch (...) {}
		return T();
	}
	return box->res;
}

static const wchar_t* InferVideoMimeType(const std::wstring& winPath)
{
	size_t slash = winPath.find_last_of(L"\\\\/");
	size_t dot = winPath.find_last_of(L\'.\');
	if (dot == std::wstring::npos || (slash != std::wstring::npos && dot < slash)) {
		return nullptr;
	}
	std::wstring ext = winPath.substr(dot);
	for (auto& c : ext) {
		if (c >= L\'A\' && c <= L\'Z\') c = (wchar_t)(c - L\'A\' + L\'a\');
	}
	if (ext == L".mp4" || ext == L".m4v") return L"video/mp4";
	if (ext == L".mov") return L"video/quicktime";
	if (ext == L".mkv") return L"video/x-matroska";
	if (ext == L".webm") return L"video/webm";
	if (ext == L".avi") return L"video/x-msvideo";
	if (ext == L".wmv") return L"video/x-ms-wmv";
	if (ext == L".asf") return L"video/x-ms-asf";
	if (ext == L".mpg" || ext == L".mpeg") return L"video/mpeg";
	return nullptr;
}

static HANDLE OpenLocalFileHandleForRead(const std::wstring& winPath, std::string& outTag)
{
	CREATEFILE2_EXTENDED_PARAMETERS ext = {};
	ext.dwSize = sizeof(ext);
	ext.dwFileAttributes = FILE_ATTRIBUTE_NORMAL;
	ext.dwFileFlags = FILE_FLAG_SEQUENTIAL_SCAN;
	static const DWORD shareAttempts[3] = {
		FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
		FILE_SHARE_READ | FILE_SHARE_WRITE,
		FILE_SHARE_READ
	};
	HANDLE hFile = CreateFile2FromAppW(winPath.c_str(), GENERIC_READ, shareAttempts[0], OPEN_EXISTING, &ext);
	DWORD lastErr = (hFile == INVALID_HANDLE_VALUE) ? GetLastError() : ERROR_SUCCESS;
	if (hFile != INVALID_HANDLE_VALUE) {
		outTag = "fromapp_stream";
		return hFile;
	}
	for (int si = 1; si < 3 && hFile == INVALID_HANDLE_VALUE && (lastErr == ERROR_SHARING_VIOLATION || lastErr == ERROR_ACCESS_DENIED); ++si) {
		hFile = CreateFile2FromAppW(winPath.c_str(), GENERIC_READ, shareAttempts[si], OPEN_EXISTING, &ext);
		lastErr = (hFile == INVALID_HANDLE_VALUE) ? GetLastError() : ERROR_SUCCESS;
		if (hFile != INVALID_HANDLE_VALUE) {
			outTag = "fromapp_stream";
			return hFile;
		}
	}
	if (hFile == INVALID_HANDLE_VALUE && lastErr == ERROR_ACCESS_DENIED && g_psych_uwp_broker_open_fn != nullptr) {
		hFile = (HANDLE)g_psych_uwp_broker_open_fn(winPath.c_str(), (unsigned long)GENERIC_READ, (unsigned long)FILE_SHARE_READ, (unsigned long)OPEN_EXISTING);
		if (hFile != INVALID_HANDLE_VALUE) {
			outTag = "broker_stream";
			return hFile;
		}
	}
	return INVALID_HANDLE_VALUE;
}

static const GUID kIidStreamingReadOp = { 0x7c8e9b21, 0x4f3a, 0x4d1e, { 0x9b, 0x22, 0x6a, 0x11, 0x8f, 0x0c, 0x5d, 0x47 } };

// Buffered streaming IMFByteStream over CreateFile2FromAppW (keeps IMFSourceReader,
// eliminates full-file RAM copy / InMemoryRandomAccessStream stalls on large USB videos).
class StreamingFileByteStream final : public IMFByteStream, public IMFAttributes {
public:
	static constexpr size_t kMinBufSize = 128u * 1024u;
	static constexpr size_t kBufSize = 512u * 1024u;
	static constexpr size_t kLruSlots = 4u;
	static constexpr uint64_t kAlignMask = ~((uint64_t)65535ULL);

	static HRESULT Create(
		HANDLE hFile,
		uint64_t fileSize,
		const std::wstring& originPath,
		const wchar_t* mimeType,
		Microsoft::WRL::ComPtr<IMFByteStream>& outStream,
		StreamingFileByteStream** outRawObj = nullptr)
	{
		outStream.Reset();
		if (outRawObj) *outRawObj = nullptr;
		if (hFile == INVALID_HANDLE_VALUE || fileSize == 0) return E_INVALIDARG;

		Microsoft::WRL::ComPtr<IMFAttributes> attrs;
		HRESULT hr = MFCreateAttributes(&attrs, 4);
		if (FAILED(hr) || !attrs) return FAILED(hr) ? hr : E_FAIL;

		if (!originPath.empty()) {
			attrs->SetString(MF_BYTESTREAM_ORIGIN_NAME, originPath.c_str());
		}
		if (mimeType != nullptr && mimeType[0] != 0) {
			attrs->SetString(MF_BYTESTREAM_CONTENT_TYPE, mimeType);
		}

		StreamingFileByteStream* obj = new (std::nothrow) StreamingFileByteStream(hFile, fileSize, attrs);
		if (!obj) return E_OUTOFMEMORY;

		if (outRawObj) *outRawObj = obj;
		outStream.Attach(static_cast<IMFByteStream*>(obj));
		return S_OK;
	}

	void GetStats(
		uint64_t& outReads,
		uint64_t& outHits,
		uint64_t& outMisses,
		uint64_t& outDirect,
		uint64_t& outSeeks,
		uint64_t& outBytes) const
	{
		outReads = m_readCount.load(std::memory_order_relaxed);
		outHits = m_bufHits.load(std::memory_order_relaxed);
		outMisses = m_bufMisses.load(std::memory_order_relaxed);
		outDirect = m_directReads.load(std::memory_order_relaxed);
		outSeeks = m_seekCount.load(std::memory_order_relaxed);
		outBytes = m_totalBytes.load(std::memory_order_relaxed);
	}

	// IUnknown
	HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** ppv) override
	{
		if (!ppv) return E_POINTER;
		*ppv = nullptr;
		if (riid == __uuidof(IUnknown) || riid == __uuidof(IMFByteStream)) {
			*ppv = static_cast<IMFByteStream*>(this);
			AddRef();
			return S_OK;
		}
		if (riid == __uuidof(IMFAttributes)) {
			*ppv = static_cast<IMFAttributes*>(this);
			AddRef();
			return S_OK;
		}
		return E_NOINTERFACE;
	}

	ULONG STDMETHODCALLTYPE AddRef() override
	{
		return (ULONG)m_refCount.fetch_add(1, std::memory_order_relaxed) + 1u;
	}

	ULONG STDMETHODCALLTYPE Release() override
	{
		LONG r = m_refCount.fetch_sub(1, std::memory_order_acq_rel) - 1;
		if (r == 0) delete this;
		return (ULONG)r;
	}

	// IMFByteStream
	HRESULT STDMETHODCALLTYPE GetCapabilities(DWORD* pdwCapabilities) override
	{
		if (!pdwCapabilities) return E_POINTER;
		*pdwCapabilities = MFBYTESTREAM_IS_READABLE | MFBYTESTREAM_IS_SEEKABLE;
		return S_OK;
	}

	HRESULT STDMETHODCALLTYPE GetLength(QWORD* pqwLength) override
	{
		if (!pqwLength) return E_POINTER;
		EnterCriticalSection(&m_cs);
		*pqwLength = (QWORD)m_size;
		LeaveCriticalSection(&m_cs);
		return S_OK;
	}

	HRESULT STDMETHODCALLTYPE SetLength(QWORD) override
	{
		return E_NOTIMPL;
	}

	HRESULT STDMETHODCALLTYPE GetCurrentPosition(QWORD* pqwPosition) override
	{
		if (!pqwPosition) return E_POINTER;
		EnterCriticalSection(&m_cs);
		*pqwPosition = (QWORD)m_pos;
		LeaveCriticalSection(&m_cs);
		return S_OK;
	}

	HRESULT STDMETHODCALLTYPE SetCurrentPosition(QWORD qwPosition) override
	{
		EnterCriticalSection(&m_cs);
		if (m_closed || m_file == INVALID_HANDLE_VALUE) {
			LeaveCriticalSection(&m_cs);
			return E_HANDLE;
		}
		uint64_t target = ((uint64_t)qwPosition > m_size) ? m_size : (uint64_t)qwPosition;
		if (target != m_pos) {
			ResetAdaptiveIfOutsideBufLocked(target);
			m_seekCount.fetch_add(1, std::memory_order_relaxed);
		}
		m_pos = target;
		LeaveCriticalSection(&m_cs);
		return S_OK;
	}

	HRESULT STDMETHODCALLTYPE IsEndOfStream(BOOL* pfEndOfStream) override
	{
		if (!pfEndOfStream) return E_POINTER;
		EnterCriticalSection(&m_cs);
		*pfEndOfStream = (m_pos >= m_size) ? TRUE : FALSE;
		LeaveCriticalSection(&m_cs);
		return S_OK;
	}

	HRESULT STDMETHODCALLTYPE Read(BYTE* pb, ULONG cb, ULONG* pcbRead) override
	{
		return ReadInternal(pb, cb, pcbRead);
	}

	HRESULT STDMETHODCALLTYPE BeginRead(BYTE* pb, ULONG cb, IMFAsyncCallback* pCallback, IUnknown* punkState) override
	{
		if (!pb || !pCallback) return E_POINTER;

		EnterCriticalSection(&m_cs);
		bool closed = (m_closed || m_file == INVALID_HANDLE_VALUE);
		LeaveCriticalSection(&m_cs);
		if (closed) return E_HANDLE;

		ReadOp* rawOp = new (std::nothrow) ReadOp(this, pb, cb);
		if (!rawOp) return E_OUTOFMEMORY;

		Microsoft::WRL::ComPtr<ReadOp> op;
		op.Attach(rawOp);

		Microsoft::WRL::ComPtr<IMFAsyncResult> userRes;
		HRESULT hr = MFCreateAsyncResult(op.Get(), pCallback, punkState, &userRes);
		if (FAILED(hr) || !userRes) return FAILED(hr) ? hr : E_FAIL;

		return MFPutWorkItem2(MFASYNC_CALLBACK_QUEUE_MULTITHREADED, 0, &s_readCallback, userRes.Get());
	}

	HRESULT STDMETHODCALLTYPE EndRead(IMFAsyncResult* pResult, ULONG* pcbRead) override
	{
		if (!pResult || !pcbRead) return E_POINTER;
		*pcbRead = 0;

		Microsoft::WRL::ComPtr<IUnknown> opUnk;
		HRESULT hr = pResult->GetObject(&opUnk);
		if (FAILED(hr) || !opUnk) return FAILED(hr) ? hr : E_UNEXPECTED;

		ReadOp* op = nullptr;
		hr = opUnk->QueryInterface(kIidStreamingReadOp, reinterpret_cast<void**>(&op));
		if (FAILED(hr) || !op) return E_INVALIDARG;

		*pcbRead = op->bytesRead;
		HRESULT opHr = op->hr;
		op->Release();
		return opHr;
	}

	HRESULT STDMETHODCALLTYPE Write(const BYTE*, ULONG, ULONG*) override
	{
		return E_NOTIMPL;
	}

	HRESULT STDMETHODCALLTYPE BeginWrite(const BYTE*, ULONG, IMFAsyncCallback*, IUnknown*) override
	{
		return E_NOTIMPL;
	}

	HRESULT STDMETHODCALLTYPE EndWrite(IMFAsyncResult*, ULONG*) override
	{
		return E_NOTIMPL;
	}

	HRESULT STDMETHODCALLTYPE Seek(MFBYTESTREAM_SEEK_ORIGIN SeekOrigin, LONGLONG llSeekOffset, DWORD, QWORD* pqwCurrentPosition) override
	{
		EnterCriticalSection(&m_cs);
		if (m_closed || m_file == INVALID_HANDLE_VALUE) {
			LeaveCriticalSection(&m_cs);
			return E_HANDLE;
		}
		uint64_t target = m_pos;
		if (SeekOrigin == msoBegin) {
			if (llSeekOffset < 0) {
				LeaveCriticalSection(&m_cs);
				return E_INVALIDARG;
			}
			target = (uint64_t)llSeekOffset;
		} else if (SeekOrigin == msoCurrent) {
			if (llSeekOffset < 0) {
				uint64_t back = (uint64_t)(-(llSeekOffset + 1LL)) + 1ULL;
				if (back > m_pos) {
					LeaveCriticalSection(&m_cs);
					return E_INVALIDARG;
				}
				target = m_pos - back;
			} else {
				uint64_t fwd = (uint64_t)llSeekOffset;
				target = (fwd > UINT64_MAX - m_pos) ? m_size : (m_pos + fwd);
			}
		} else {
			LeaveCriticalSection(&m_cs);
			return E_INVALIDARG;
		}
		if (target > m_size) target = m_size;
		if (target != m_pos) {
			ResetAdaptiveIfOutsideBufLocked(target);
			m_seekCount.fetch_add(1, std::memory_order_relaxed);
		}
		m_pos = target;
		if (pqwCurrentPosition) *pqwCurrentPosition = (QWORD)m_pos;
		LeaveCriticalSection(&m_cs);
		return S_OK;
	}

	HRESULT STDMETHODCALLTYPE Flush() override
	{
		return S_OK;
	}

	HRESULT STDMETHODCALLTYPE Close() override
	{
		EnterCriticalSection(&m_cs);
		m_closed = true;
		if (m_file != INVALID_HANDLE_VALUE) {
			CloseHandle(m_file);
			m_file = INVALID_HANDLE_VALUE;
		}
		m_bufLen = 0;
		for (size_t i = 0; i < kLruSlots; ++i) {
			m_lru[i].len = 0;
			m_lru[i].tick = 0;
		}
		LeaveCriticalSection(&m_cs);
		return S_OK;
	}

	// IMFAttributes (forwarded to m_attrs)
	HRESULT STDMETHODCALLTYPE GetItem(REFGUID guidKey, PROPVARIANT* pValue) override { return m_attrs->GetItem(guidKey, pValue); }
	HRESULT STDMETHODCALLTYPE GetItemType(REFGUID guidKey, MF_ATTRIBUTE_TYPE* pType) override { return m_attrs->GetItemType(guidKey, pType); }
	HRESULT STDMETHODCALLTYPE CompareItem(REFGUID guidKey, REFPROPVARIANT Value, BOOL* pbResult) override { return m_attrs->CompareItem(guidKey, Value, pbResult); }
	HRESULT STDMETHODCALLTYPE Compare(IMFAttributes* pTheirs, MF_ATTRIBUTES_MATCH_TYPE MatchType, BOOL* pbResult) override { return m_attrs->Compare(pTheirs, MatchType, pbResult); }
	HRESULT STDMETHODCALLTYPE GetUINT32(REFGUID guidKey, UINT32* punValue) override { return m_attrs->GetUINT32(guidKey, punValue); }
	HRESULT STDMETHODCALLTYPE GetUINT64(REFGUID guidKey, UINT64* punValue) override { return m_attrs->GetUINT64(guidKey, punValue); }
	HRESULT STDMETHODCALLTYPE GetDouble(REFGUID guidKey, double* pfValue) override { return m_attrs->GetDouble(guidKey, pfValue); }
	HRESULT STDMETHODCALLTYPE GetGUID(REFGUID guidKey, GUID* pguidValue) override { return m_attrs->GetGUID(guidKey, pguidValue); }
	HRESULT STDMETHODCALLTYPE GetStringLength(REFGUID guidKey, UINT32* pcchLength) override { return m_attrs->GetStringLength(guidKey, pcchLength); }
	HRESULT STDMETHODCALLTYPE GetString(REFGUID guidKey, LPWSTR pwszValue, UINT32 cchBufSize, UINT32* pcchLength) override { return m_attrs->GetString(guidKey, pwszValue, cchBufSize, pcchLength); }
	HRESULT STDMETHODCALLTYPE GetAllocatedString(REFGUID guidKey, LPWSTR* ppwszValue, UINT32* pcchLength) override { return m_attrs->GetAllocatedString(guidKey, ppwszValue, pcchLength); }
	HRESULT STDMETHODCALLTYPE GetBlobSize(REFGUID guidKey, UINT32* pcbBlobSize) override { return m_attrs->GetBlobSize(guidKey, pcbBlobSize); }
	HRESULT STDMETHODCALLTYPE GetBlob(REFGUID guidKey, UINT8* pBuf, UINT32 cbBufSize, UINT32* pcbBlobSize) override { return m_attrs->GetBlob(guidKey, pBuf, cbBufSize, pcbBlobSize); }
	HRESULT STDMETHODCALLTYPE GetAllocatedBlob(REFGUID guidKey, UINT8** ppBuf, UINT32* pcbSize) override { return m_attrs->GetAllocatedBlob(guidKey, ppBuf, pcbSize); }
	HRESULT STDMETHODCALLTYPE GetUnknown(REFGUID guidKey, REFIID riid, LPVOID* ppv) override { return m_attrs->GetUnknown(guidKey, riid, ppv); }
	HRESULT STDMETHODCALLTYPE SetItem(REFGUID guidKey, REFPROPVARIANT Value) override { return m_attrs->SetItem(guidKey, Value); }
	HRESULT STDMETHODCALLTYPE DeleteItem(REFGUID guidKey) override { return m_attrs->DeleteItem(guidKey); }
	HRESULT STDMETHODCALLTYPE DeleteAllItems() override { return m_attrs->DeleteAllItems(); }
	HRESULT STDMETHODCALLTYPE SetUINT32(REFGUID guidKey, UINT32 unValue) override { return m_attrs->SetUINT32(guidKey, unValue); }
	HRESULT STDMETHODCALLTYPE SetUINT64(REFGUID guidKey, UINT64 unValue) override { return m_attrs->SetUINT64(guidKey, unValue); }
	HRESULT STDMETHODCALLTYPE SetDouble(REFGUID guidKey, double fValue) override { return m_attrs->SetDouble(guidKey, fValue); }
	HRESULT STDMETHODCALLTYPE SetGUID(REFGUID guidKey, REFGUID guidValue) override { return m_attrs->SetGUID(guidKey, guidValue); }
	HRESULT STDMETHODCALLTYPE SetString(REFGUID guidKey, LPCWSTR wszValue) override { return m_attrs->SetString(guidKey, wszValue); }
	HRESULT STDMETHODCALLTYPE SetBlob(REFGUID guidKey, const UINT8* pBuf, UINT32 cbBufSize) override { return m_attrs->SetBlob(guidKey, pBuf, cbBufSize); }
	HRESULT STDMETHODCALLTYPE SetUnknown(REFGUID guidKey, IUnknown* pUnknown) override { return m_attrs->SetUnknown(guidKey, pUnknown); }
	HRESULT STDMETHODCALLTYPE LockStore() override { return m_attrs->LockStore(); }
	HRESULT STDMETHODCALLTYPE UnlockStore() override { return m_attrs->UnlockStore(); }
	HRESULT STDMETHODCALLTYPE GetCount(UINT32* pcItems) override { return m_attrs->GetCount(pcItems); }
	HRESULT STDMETHODCALLTYPE GetItemByIndex(UINT32 unIndex, GUID* pguidKey, PROPVARIANT* pValue) override { return m_attrs->GetItemByIndex(unIndex, pguidKey, pValue); }
	HRESULT STDMETHODCALLTYPE CopyAllItems(IMFAttributes* pDest) override { return m_attrs->CopyAllItems(pDest); }

private:
	struct ReadOp final : public IUnknown {
		std::atomic<LONG> refCount{1};
		Microsoft::WRL::ComPtr<StreamingFileByteStream> owner;
		BYTE* pb = nullptr;
		ULONG cb = 0;
		ULONG bytesRead = 0;
		HRESULT hr = S_OK;

		ReadOp(StreamingFileByteStream* o, BYTE* buf, ULONG len) : owner(o), pb(buf), cb(len) {}

		HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** ppv) override
		{
			if (!ppv) return E_POINTER;
			*ppv = nullptr;
			if (riid == __uuidof(IUnknown) || riid == kIidStreamingReadOp) {
				*ppv = static_cast<IUnknown*>(this);
				AddRef();
				return S_OK;
			}
			return E_NOINTERFACE;
		}
		ULONG STDMETHODCALLTYPE AddRef() override { return (ULONG)refCount.fetch_add(1, std::memory_order_relaxed) + 1u; }
		ULONG STDMETHODCALLTYPE Release() override
		{
			LONG r = refCount.fetch_sub(1, std::memory_order_acq_rel) - 1;
			if (r == 0) delete this;
			return (ULONG)r;
		}
	};

	struct ReadWorkCallback final : public IMFAsyncCallback {
		HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** ppv) override
		{
			if (!ppv) return E_POINTER;
			*ppv = nullptr;
			if (riid == __uuidof(IUnknown) || riid == __uuidof(IMFAsyncCallback)) {
				*ppv = static_cast<IMFAsyncCallback*>(this);
				return S_OK;
			}
			return E_NOINTERFACE;
		}
		ULONG STDMETHODCALLTYPE AddRef() override { return 1u; }
		ULONG STDMETHODCALLTYPE Release() override { return 1u; }
		HRESULT STDMETHODCALLTYPE GetParameters(DWORD*, DWORD*) override { return E_NOTIMPL; }
		HRESULT STDMETHODCALLTYPE Invoke(IMFAsyncResult* pWorkResult) override
		{
			if (!pWorkResult) return E_POINTER;
			Microsoft::WRL::ComPtr<IUnknown> stateUnk;
			if (FAILED(pWorkResult->GetState(&stateUnk)) || !stateUnk) return E_UNEXPECTED;
			Microsoft::WRL::ComPtr<IMFAsyncResult> userRes;
			if (FAILED(stateUnk.As(&userRes)) || !userRes) return E_UNEXPECTED;
			Microsoft::WRL::ComPtr<IUnknown> opUnk;
			if (FAILED(userRes->GetObject(&opUnk)) || !opUnk) return E_UNEXPECTED;
			ReadOp* op = nullptr;
			if (FAILED(opUnk->QueryInterface(kIidStreamingReadOp, reinterpret_cast<void**>(&op))) || !op) return E_UNEXPECTED;
			op->hr = op->owner->ReadInternal(op->pb, op->cb, &op->bytesRead);
			userRes->SetStatus(op->hr);
			op->Release();
			return MFInvokeCallback(userRes.Get());
		}
	};

	static ReadWorkCallback s_readCallback;

	StreamingFileByteStream(HANDLE hFile, uint64_t fileSize, const Microsoft::WRL::ComPtr<IMFAttributes>& attrs)
		: m_file(hFile), m_size(fileSize), m_attrs(attrs)
	{
		InitializeCriticalSection(&m_cs);
		m_buf.resize(kBufSize);
	}

	~StreamingFileByteStream()
	{
		Close();
		DeleteCriticalSection(&m_cs);
	}

	bool IsPosInCacheLocked(uint64_t target) const
	{
		if (m_bufLen > 0 && target >= m_bufStart && target < m_bufStart + (uint64_t)m_bufLen) {
			return true;
		}
		for (size_t i = 0; i < kLruSlots; ++i) {
			if (m_lru[i].len > 0 && target >= m_lru[i].start && target < m_lru[i].start + (uint64_t)m_lru[i].len) {
				return true;
			}
		}
		return false;
	}

	void SaveActiveBufToLruLocked()
	{
		if (m_bufLen == 0 || (size_t)m_bufLen > kMinBufSize) return;
		size_t dstIdx = kLruSlots;
		size_t emptyIdx = kLruSlots;
		uint64_t oldestTick = UINT64_MAX;
		size_t oldestIdx = 0;
		for (size_t i = 0; i < kLruSlots; ++i) {
			if (m_lru[i].len > 0 && m_lru[i].start == m_bufStart) {
				dstIdx = i;
				break;
			}
			if (m_lru[i].len == 0) {
				if (emptyIdx == kLruSlots) emptyIdx = i;
			} else if (m_lru[i].tick < oldestTick) {
				oldestTick = m_lru[i].tick;
				oldestIdx = i;
			}
		}
		if (dstIdx == kLruSlots) {
			dstIdx = (emptyIdx != kLruSlots) ? emptyIdx : oldestIdx;
		}
		LruSlot& slot = m_lru[dstIdx];
		if (slot.len > 0 && slot.start == m_bufStart && slot.len >= m_bufLen) {
			slot.tick = ++m_lruTick;
			return;
		}
		if (slot.data.size() < kMinBufSize) {
			slot.data.resize(kMinBufSize);
		}
		memcpy(slot.data.data(), m_buf.data(), (size_t)m_bufLen);
		slot.start = m_bufStart;
		slot.len = m_bufLen;
		slot.tick = ++m_lruTick;
	}

	void ResetAdaptiveIfOutsideBufLocked(uint64_t target)
	{
		if (!IsPosInCacheLocked(target)) {
			m_seqRefills = 0;
			m_activeReadSize = kMinBufSize;
		}
	}

	bool EnsureFilePosLocked(uint64_t target)
	{
		if (m_filePos == target) return true;
		LARGE_INTEGER li = {};
		li.QuadPart = (LONGLONG)target;
		LARGE_INTEGER actual = {};
		if (!SetFilePointerEx(m_file, li, &actual, FILE_BEGIN)) return false;
		m_filePos = (uint64_t)actual.QuadPart;
		return true;
	}

	HRESULT ReadInternal(BYTE* pb, ULONG cb, ULONG* pcbRead)
	{
		if (!pcbRead) return E_POINTER;
		*pcbRead = 0;
		if (cb == 0) return S_OK;
		if (!pb) return E_POINTER;

		EnterCriticalSection(&m_cs);
		if (m_closed || m_file == INVALID_HANDLE_VALUE) {
			LeaveCriticalSection(&m_cs);
			return E_HANDLE;
		}

		ULONG total = 0;
		HRESULT hr = S_OK;
		m_readCount.fetch_add(1, std::memory_order_relaxed);
		while (total < cb && m_pos < m_size) {
			// 1) Serve from active read-ahead buffer if hit
			if (m_bufLen > 0 && m_pos >= m_bufStart && m_pos < m_bufStart + (uint64_t)m_bufLen) {
				m_bufHits.fetch_add(1, std::memory_order_relaxed);
				size_t off = (size_t)(m_pos - m_bufStart);
				size_t avail = (size_t)m_bufLen - off;
				size_t want = (size_t)(cb - total);
				size_t take = (want < avail) ? want : avail;
				memcpy(pb + total, m_buf.data() + off, take);
				total += (ULONG)take;
				m_pos += (uint64_t)take;
				continue;
			}

			// 1b) Serve from 4x128 KB LRU probe cache (keeps ftyp/moov/index blocks across seeks)
			size_t bestLru = kLruSlots;
			size_t bestAvail = 0;
			for (size_t i = 0; i < kLruSlots; ++i) {
				if (m_lru[i].len > 0 && m_pos >= m_lru[i].start && m_pos < m_lru[i].start + (uint64_t)m_lru[i].len) {
					size_t avail = (size_t)m_lru[i].len - (size_t)(m_pos - m_lru[i].start);
					if (avail > bestAvail) {
						bestAvail = avail;
						bestLru = i;
					}
				}
			}
			if (bestLru < kLruSlots) {
				m_bufHits.fetch_add(1, std::memory_order_relaxed);
				m_lru[bestLru].tick = ++m_lruTick;
				size_t off = (size_t)(m_pos - m_lru[bestLru].start);
				size_t want = (size_t)(cb - total);
				size_t take = (want < bestAvail) ? want : bestAvail;
				memcpy(pb + total, m_lru[bestLru].data.data() + off, take);
				total += (ULONG)take;
				m_pos += (uint64_t)take;
				continue;
			}

			// 2) Large read bypasses buffer directly into caller memory
			ULONG rem = cb - total;
			if ((size_t)rem >= m_buf.size()) {
				m_directReads.fetch_add(1, std::memory_order_relaxed);
				uint64_t fileRem = m_size - m_pos;
				DWORD want = (fileRem < (uint64_t)rem) ? (DWORD)fileRem : (DWORD)rem;
				if (!EnsureFilePosLocked(m_pos)) {
					if (total == 0) hr = HRESULT_FROM_WIN32(GetLastError());
					break;
				}
				DWORD got = 0;
				if (!ReadFile(m_file, pb + total, want, &got, nullptr)) {
					if (total == 0) hr = HRESULT_FROM_WIN32(GetLastError());
					break;
				}
				if (got == 0) break;
				m_filePos += (uint64_t)got;
				m_pos += (uint64_t)got;
				total += (ULONG)got;
				continue;
			}

			// 3) Adaptive refill: 128 KB during initial probe/seeks, ramps 128 -> 256 -> 512 KB on sequential reads
			m_bufMisses.fetch_add(1, std::memory_order_relaxed);
			const bool isSeqRefill = m_hasLastBuf && (m_pos == m_lastBufEnd || (m_pos > m_lastBufEnd && (m_pos - m_lastBufEnd) <= 16384ULL));
			if (isSeqRefill) {
				m_seqRefills++;
				m_activeReadSize = (m_seqRefills >= 2) ? kBufSize : (256u * 1024u);
			} else {
				m_seqRefills = 0;
				m_activeReadSize = kMinBufSize;
			}
			uint64_t readStart = m_pos & kAlignMask;
			uint64_t fileRem = m_size - readStart;
			uint64_t maxChunk = (uint64_t)m_activeReadSize;
			DWORD toRead = (fileRem < maxChunk) ? (DWORD)fileRem : (DWORD)maxChunk;
			if (!EnsureFilePosLocked(readStart)) {
				if (total == 0) hr = HRESULT_FROM_WIN32(GetLastError());
				break;
			}
			// Preserve 128 KB probe blocks before refilling the active buffer
			SaveActiveBufToLruLocked();
			DWORD got = 0;
			if (!ReadFile(m_file, m_buf.data(), toRead, &got, nullptr)) {
				if (total == 0) hr = HRESULT_FROM_WIN32(GetLastError());
				break;
			}
			if (got == 0) {
				m_bufLen = 0;
				break;
			}
			m_filePos += (uint64_t)got;
			m_bufStart = readStart;
			m_bufLen = got;
			m_lastBufEnd = readStart + (uint64_t)got;
			m_hasLastBuf = true;
			if (m_pos >= m_bufStart + (uint64_t)m_bufLen) {
				m_bufLen = 0;
				break;
			}
		}

		if (total > 0) {
			m_totalBytes.fetch_add((uint64_t)total, std::memory_order_relaxed);
		}
		*pcbRead = total;
		LeaveCriticalSection(&m_cs);
		return hr;
	}

	std::atomic<LONG> m_refCount{1};
	std::atomic<uint64_t> m_readCount{0};
	std::atomic<uint64_t> m_bufHits{0};
	std::atomic<uint64_t> m_bufMisses{0};
	std::atomic<uint64_t> m_directReads{0};
	std::atomic<uint64_t> m_seekCount{0};
	std::atomic<uint64_t> m_totalBytes{0};
	CRITICAL_SECTION m_cs;
	HANDLE m_file = INVALID_HANDLE_VALUE;
	uint64_t m_size = 0;
	uint64_t m_pos = 0;
	uint64_t m_filePos = 0;
	uint64_t m_bufStart = 0;
	DWORD m_bufLen = 0;
	size_t m_activeReadSize = kMinBufSize;
	uint32_t m_seqRefills = 0;
	uint64_t m_lastBufEnd = 0;
	bool m_hasLastBuf = false;
	struct LruSlot {
		uint64_t start = 0;
		DWORD len = 0;
		uint64_t tick = 0;
		std::vector<uint8_t> data;
	};
	LruSlot m_lru[kLruSlots];
	uint64_t m_lruTick = 0;
	std::vector<uint8_t> m_buf;
	bool m_closed = false;
	Microsoft::WRL::ComPtr<IMFAttributes> m_attrs;
};

StreamingFileByteStream::ReadWorkCallback StreamingFileByteStream::s_readCallback;

static bool OpenStreamingFileByteStream(
	const std::wstring& wpath,
	Microsoft::WRL::ComPtr<IMFByteStream>& outStream,
	std::string& outSrcTag,
	StreamingFileByteStream** outStatsPtr = nullptr,
	uint64_t* outFileSize = nullptr)
{
	outStream.Reset();
	if (outStatsPtr) *outStatsPtr = nullptr;
	if (outFileSize) *outFileSize = 0;
	if (!(wpath.size() >= 2 && wpath[1] == L\':\' && wpath.find(L"://") == std::wstring::npos)) {
		return false;
	}
	std::wstring winPath = wpath;
	for (auto& c : winPath) { if (c == L\'/\') c = L\'\\\\\'; }

	std::string tag = "fromapp_stream";
	HANDLE hFile = OpenLocalFileHandleForRead(winPath, tag);
	if (hFile == INVALID_HANDLE_VALUE) return false;

	LARGE_INTEGER li = {};
	if (!GetFileSizeEx(hFile, &li) || li.QuadPart <= 0) {
		CloseHandle(hFile);
		return false;
	}

	const wchar_t* mime = InferVideoMimeType(winPath);
	HRESULT hr = StreamingFileByteStream::Create(hFile, (uint64_t)li.QuadPart, winPath, mime, outStream, outStatsPtr);
	if (FAILED(hr) || !outStream) {
		CloseHandle(hFile);
		return false;
	}
	if (outFileSize) *outFileSize = (uint64_t)li.QuadPart;
	outSrcTag = tag;
	return true;
}

static bool OpenVideoRandomAccessStream(const std::wstring& wpath, Windows::Storage::Streams::IRandomAccessStream^& outStream, std::string& outSrcTag)
{
	outStream = nullptr;
	outSrcTag = "none";

	// 1) URI (http/https/ms-appx/etc.)
	if (wpath.find(L"://") != std::wstring::npos) {
		try {
			auto uri = ref new Windows::Foundation::Uri(ref new Platform::String(wpath.c_str()));
			auto sf = WaitAsyncWorker(Windows::Storage::StorageFile::GetFileFromApplicationUriAsync(uri));
			if (sf != nullptr) {
				outStream = WaitAsyncWorker(sf->OpenReadAsync());
				if (outStream != nullptr) { outSrcTag = "appx_uri"; return true; }
			}
		} catch (...) {}
		return false;
	}

	// 2) Packaged .appx relative asset
	if (!(wpath.size() >= 2 && wpath[1] == L\':\')) {
		std::wstring rel = wpath;
		for (auto& c : rel) { if (c == L\'\\\\\') c = L\'/\'; }
		while (rel.rfind(L"./", 0) == 0) rel.erase(0, 2);
		while (!rel.empty() && rel[0] == L\'/\') rel.erase(0, 1);
		std::wstring uriStr = L"ms-appx:///" + rel;
		try {
			auto uri = ref new Windows::Foundation::Uri(ref new Platform::String(uriStr.c_str()));
			auto sf = WaitAsyncWorker(Windows::Storage::StorageFile::GetFileFromApplicationUriAsync(uri));
			if (sf != nullptr) {
				outStream = WaitAsyncWorker(sf->OpenReadAsync());
				if (outStream != nullptr) { outSrcTag = "ms_appx"; return true; }
			}
		} catch (...) {}
		return false;
	}

	// 3) External / USB / local path (zero-RAM-copy StorageFile stream first!)
	std::wstring winPath = wpath;
	for (auto& c : winPath) { if (c == L\'/\') c = L\'\\\\\'; }

	void* rawSf = PsychUwpResolveStorageFileForPath(winPath.c_str());
	if (rawSf != nullptr) {
		Microsoft::WRL::ComPtr<IUnknown> sfKeepAlive;
		sfKeepAlive.Attach(reinterpret_cast<IUnknown*>(rawSf));
		try {
			Platform::Object^ obj = reinterpret_cast<Platform::Object^>(rawSf);
			auto sf = dynamic_cast<Windows::Storage::StorageFile^>(obj);
			if (sf != nullptr) {
				outStream = WaitAsyncWorker(sf->OpenReadAsync());
				if (outStream != nullptr) { outSrcTag = "storagefile"; return true; }
			}
		} catch (...) {}
	}

	try {
		auto sf = WaitAsyncWorker(Windows::Storage::StorageFile::GetFileFromPathAsync(ref new Platform::String(winPath.c_str())));
		if (sf != nullptr) {
			outStream = WaitAsyncWorker(sf->OpenReadAsync());
			if (outStream != nullptr) { outSrcTag = "getfile"; return true; }
		}
	} catch (...) {}

	// 4) Fallback: read bytes via _wfopen / CreateFile2FromAppW / broker into InMemoryRandomAccessStream
	std::vector<uint8_t> buf;
	FILE* fp = _wfopen(winPath.c_str(), L"rb");
	if (fp) {
		_fseeki64(fp, 0, SEEK_END);
		int64_t sz = _ftelli64(fp);
		_fseeki64(fp, 0, SEEK_SET);
		if (sz > 0 && sz <= 512LL * 1024LL * 1024LL) {
			buf.resize((size_t)sz);
			size_t rd = fread(buf.data(), 1, (size_t)sz, fp);
			buf.resize(rd);
			outSrcTag = "fopen_mem";
		}
		fclose(fp);
	} else {
		CREATEFILE2_EXTENDED_PARAMETERS ext = {};
		ext.dwSize = sizeof(ext);
		ext.dwFileAttributes = FILE_ATTRIBUTE_NORMAL;
		ext.dwFileFlags = FILE_FLAG_SEQUENTIAL_SCAN;
		static const DWORD shareAttempts[3] = {
			FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
			FILE_SHARE_READ | FILE_SHARE_WRITE,
			FILE_SHARE_READ
		};
		HANDLE hFile = CreateFile2FromAppW(winPath.c_str(), GENERIC_READ, shareAttempts[0], OPEN_EXISTING, &ext);
		DWORD lastErr = (hFile == INVALID_HANDLE_VALUE) ? GetLastError() : ERROR_SUCCESS;
		if (hFile != INVALID_HANDLE_VALUE) outSrcTag = "fromapp_mem";
		for (int si = 1; si < 3 && hFile == INVALID_HANDLE_VALUE && (lastErr == ERROR_SHARING_VIOLATION || lastErr == ERROR_ACCESS_DENIED); ++si) {
			hFile = CreateFile2FromAppW(winPath.c_str(), GENERIC_READ, shareAttempts[si], OPEN_EXISTING, &ext);
			lastErr = (hFile == INVALID_HANDLE_VALUE) ? GetLastError() : ERROR_SUCCESS;
			if (hFile != INVALID_HANDLE_VALUE) outSrcTag = "fromapp_mem";
		}
		if (hFile == INVALID_HANDLE_VALUE && lastErr == ERROR_ACCESS_DENIED && g_psych_uwp_broker_open_fn != nullptr) {
			hFile = (HANDLE)g_psych_uwp_broker_open_fn(winPath.c_str(), (unsigned long)GENERIC_READ, (unsigned long)FILE_SHARE_READ, (unsigned long)OPEN_EXISTING);
			if (hFile != INVALID_HANDLE_VALUE) outSrcTag = "broker_mem";
		}
		if (hFile != INVALID_HANDLE_VALUE) {
			LARGE_INTEGER li = {};
			if (GetFileSizeEx(hFile, &li) && li.QuadPart > 0 && li.QuadPart <= 512LL * 1024LL * 1024LL) {
				buf.resize((size_t)li.QuadPart);
				size_t totalRead = 0;
				while (totalRead < buf.size()) {
					DWORD chunk = (buf.size() - totalRead > 1048576U) ? 1048576U : (DWORD)(buf.size() - totalRead);
					DWORD got = 0;
					if (!ReadFile(hFile, buf.data() + totalRead, chunk, &got, nullptr) || got == 0) break;
					totalRead += (size_t)got;
				}
				buf.resize(totalRead);
			}
			CloseHandle(hFile);
		}
	}

	if (!buf.empty()) {
		try {
			auto memStream = ref new Windows::Storage::Streams::InMemoryRandomAccessStream();
			auto writer = ref new Windows::Storage::Streams::DataWriter(memStream);
			writer->WriteBytes(Platform::ArrayReference<uint8_t>(buf.data(), (unsigned int)buf.size()));
			WaitAsyncWorker(writer->StoreAsync());
			writer->DetachStream();
			memStream->Seek(0);
			outStream = memStream;
			return true;
		} catch (...) {}
	}
	return false;
}

static void QueryVideoTypeInfo(
	IMFMediaType* mt,
	uint32_t& outFrameW, uint32_t& outFrameH,
	uint32_t& outCropX, uint32_t& outCropY, uint32_t& outCropW, uint32_t& outCropH,
	int32_t& outStride, bool& outIsBt709)
{
	outFrameW = 0; outFrameH = 0;
	MFGetAttributeSize(mt, MF_MT_FRAME_SIZE, &outFrameW, &outFrameH);
	outCropX = 0; outCropY = 0; outCropW = outFrameW; outCropH = outFrameH;

	MFVideoArea area = {};
	UINT32 blobSz = 0;
	if (SUCCEEDED(mt->GetBlob(MF_MT_MINIMUM_DISPLAY_APERTURE, (UINT8*)&area, sizeof(area), &blobSz)) && blobSz == sizeof(area)) {
		if (area.Area.cx > 0 && area.Area.cy > 0) {
			uint32_t cx = (area.OffsetX.value >= 0) ? (uint32_t)area.OffsetX.value : 0u;
			uint32_t cy = (area.OffsetY.value >= 0) ? (uint32_t)area.OffsetY.value : 0u;
			uint32_t cw = (uint32_t)area.Area.cx;
			uint32_t ch = (uint32_t)area.Area.cy;
			if (cx + cw <= outFrameW && cy + ch <= outFrameH) {
				outCropX = cx; outCropY = cy; outCropW = cw; outCropH = ch;
			}
		}
	}

	UINT32 rawStride = 0;
	if (SUCCEEDED(mt->GetUINT32(MF_MT_DEFAULT_STRIDE, &rawStride))) {
		outStride = (int32_t)rawStride;
	} else {
		outStride = 0;
	}

	UINT32 matrix = 0;
	if (SUCCEEDED(mt->GetUINT32(MF_MT_YUV_MATRIX, &matrix))) {
		outIsBt709 = (matrix == MFVideoTransferMatrix_BT709);
	} else {
		outIsBt709 = (outCropW >= 1280u || outCropH >= 720u);
	}
}

enum PlayerCmdType {
	CMD_PLAY = 1,
	CMD_PAUSE = 2,
	CMD_STOP = 3,
	CMD_SEEK = 4,
	CMD_RATE = 5,
	CMD_VOLUME = 6
};

struct PlayerCmd {
	int type = 0;
	int64_t i64Val = 0;
	double dVal = 0.0;
};

struct PlayerSlot {
	CRITICAL_SECTION cs;
	CRITICAL_SECTION bufLock;
	HANDLE wakeEvent = nullptr;

	// State controlled by main thread / read by worker
	std::deque<PlayerCmd> cmdQueue;
	std::atomic<bool> hasNewFrameAtomic{false};
	std::atomic<bool> openedPendingAtomic{false};
	std::atomic<bool> endedPendingAtomic{false};
	std::atomic<bool> failedPendingAtomic{false};
	std::atomic<bool> isPlayingAtomic{false};
	std::atomic<uint32_t> videoWAtomic{0};
	std::atomic<uint32_t> videoHAtomic{0};
	std::atomic<int64_t> durationMsAtomic{0};
	std::atomic<int64_t> cachedPosMsAtomic{0};
	std::atomic<bool> wantSwapRB{false};

	struct RawFrameBuf {
		std::unique_ptr<uint8_t[]> ptr;
		size_t len = 0;

		uint8_t* data() noexcept { return ptr.get(); }
		const uint8_t* data() const noexcept { return ptr.get(); }
		size_t size() const noexcept { return len; }
		bool empty() const noexcept { return len == 0 || !ptr; }

		bool resizeNoInit(size_t byteCount) noexcept {
			if (len == byteCount && (byteCount == 0 || ptr)) return true;
			if (byteCount == 0) {
				ptr.reset();
				len = 0;
				return true;
			}
			std::unique_ptr<uint8_t[]> next(new (std::nothrow) uint8_t[byteCount]);
			if (!next) {
				ptr.reset();
				len = 0;
				return false;
			}
			ptr.swap(next);
			len = byteCount;
			return true;
		}

		void clear() noexcept {
			ptr.reset();
			len = 0;
		}

		void swap(RawFrameBuf& other) noexcept {
			ptr.swap(other.ptr);
			const size_t tmp = len;
			len = other.len;
			other.len = tmp;
		}
	};

	RawFrameBuf pixelBuf[2];
	RawFrameBuf pumpBuf;
	bool bufSwapRB[2] = { false, false };
	int frontBuf = 0;

	uint32_t videoW = 0;
	uint32_t videoH = 0;
	uint32_t maxClampW = 1280u;
	uint32_t maxClampH = 720u;
	int64_t durationMs = 0;
	int64_t cachedPosMs = 0;
	uint32_t loadGeneration = 0;

	bool closing = false;
	bool activeCounted = false;
	bool isOpened = false;
	bool wantPlay = false;
	bool paused = false;
	bool hasPendingSeek = false;
	bool loopEnabled = false;
	bool hasNewFrame = false;
	ULONGLONG playRequestTick = 0;
	double rate = 1.0;
	double volume = 1.0;

	// Diagnostic telemetry & main-thread stall watchdog
	int logId = 0;
	ULONGLONG loadStartTick = 0;
	ULONGLONG openTick = 0;
	std::atomic<bool> gotFirstFrame{false};
	std::atomic<ULONGLONG> lastPullTick{0};
	std::atomic<ULONGLONG> lastPullGapLogTick{0};
	std::atomic<uint32_t> hbPullCount{0};
	std::atomic<ULONGLONG> lastMainTick{0};
	std::atomic<bool> mainTickArmed{false};
	std::atomic<bool> stallPausedAtomic{false};

	// Conversion LUT coordinate maps (worker-thread only)
	std::vector<uint32_t> mapSrcX;
	std::vector<uint32_t> mapSrcUVX;
	std::vector<uint32_t> mapSrcY;
	uint32_t mapCacheCropX = 0, mapCacheCropY = 0, mapCacheCropW = 0, mapCacheCropH = 0;
	uint32_t mapCacheOutW = 0, mapCacheOutH = 0;

	PlayerSlot() {
		InitializeCriticalSection(&cs);
		InitializeCriticalSection(&bufLock);
		wakeEvent = CreateEventExW(nullptr, nullptr, 0, EVENT_ALL_ACCESS);
	}
	~PlayerSlot() {
		if (wakeEvent != nullptr) {
			CloseHandle(wakeEvent);
			wakeEvent = nullptr;
		}
		DeleteCriticalSection(&bufLock);
		DeleteCriticalSection(&cs);
	}

	void UpdateActiveCountLocked() {
		const bool playingNow = (!closing && wantPlay && !paused);
		isPlayingAtomic.store(playingNow, std::memory_order_relaxed);
		const bool shouldCount = (playingNow && isOpened);
		if (shouldCount && !activeCounted) {
			activeCounted = true;
			g_activeVideoCount.fetch_add(1, std::memory_order_relaxed);
		} else if (!shouldCount && activeCounted) {
			activeCounted = false;
			int prev = g_activeVideoCount.fetch_sub(1, std::memory_order_relaxed);
			if (prev <= 0) g_activeVideoCount.store(0, std::memory_order_relaxed);
		}
	}

	void EnqueueCmdLocked(int type, int64_t i64Val, double dVal) {
		if (closing) return;
		if (!cmdQueue.empty()) {
			if (type == CMD_VOLUME || type == CMD_RATE || type == CMD_SEEK) {
				for (auto it = cmdQueue.begin(); it != cmdQueue.end(); ) {
					if (it->type == type) it = cmdQueue.erase(it);
					else ++it;
				}
			} else if (type == CMD_PLAY || type == CMD_PAUSE || type == CMD_STOP) {
				for (auto it = cmdQueue.begin(); it != cmdQueue.end(); ) {
					if (it->type == CMD_PLAY || it->type == CMD_PAUSE || it->type == CMD_STOP) it = cmdQueue.erase(it);
					else ++it;
				}
				if (type == CMD_STOP) {
					for (auto it = cmdQueue.begin(); it != cmdQueue.end(); ) {
						if (it->type == CMD_SEEK) it = cmdQueue.erase(it);
						else ++it;
					}
				}
			}
		}
		cmdQueue.push_back({ type, i64Val, dVal });
		if (wakeEvent != nullptr) {
			SetEvent(wakeEvent);
		}
	}

	void EnsureResizeMaps(uint32_t cropX, uint32_t cropY, uint32_t cropW, uint32_t cropH, uint32_t outW, uint32_t outH) {
		if (mapCacheCropX == cropX && mapCacheCropY == cropY && mapCacheCropW == cropW && mapCacheCropH == cropH
			&& mapCacheOutW == outW && mapCacheOutH == outH && mapSrcX.size() == outW && mapSrcY.size() == outH) {
			return;
		}
		mapCacheCropX = cropX; mapCacheCropY = cropY; mapCacheCropW = cropW; mapCacheCropH = cropH;
		mapCacheOutW = outW; mapCacheOutH = outH;
		mapSrcX.resize(outW);
		mapSrcUVX.resize(outW);
		mapSrcY.resize(outH);
		for (uint32_t x = 0; x < outW; ++x) {
			uint32_t sx = cropX + (uint32_t)(((uint64_t)x * cropW) / outW);
			mapSrcX[x] = sx;
			mapSrcUVX[x] = (sx & ~1u);
		}
		for (uint32_t y = 0; y < outH; ++y) {
			mapSrcY[y] = cropY + (uint32_t)(((uint64_t)y * cropH) / outH);
		}
	}

	void ConvertNv12ToOut(
		const uint8_t* yPlane, const uint8_t* uvPlane, uint32_t pitch,
		uint32_t cropX, uint32_t cropY, uint32_t cropW, uint32_t cropH,
		uint32_t outW, uint32_t outH, bool isBt709, bool swapRB)
	{
		EnsureResizeMaps(cropX, cropY, cropW, cropH, outW, outH);
		const size_t needed = (size_t)outW * (size_t)outH * 4u;
		if (!pumpBuf.resizeNoInit(needed)) return;

		const int cR = isBt709 ? 459 : 409;
		const int cGU = isBt709 ? 55 : 100;
		const int cGV = isBt709 ? 136 : 208;
		const int cB = isBt709 ? 541 : 516;
		const uint8_t* clip = g_clipLut;
		const uint32_t* xMap = mapSrcX.data();
		const uint32_t* uvXMap = mapSrcUVX.data();
		const uint32_t* yMap = mapSrcY.data();

		for (uint32_t y = 0; y < outH; ++y) {
			const uint32_t sy = yMap[y];
			const uint8_t* yRow = yPlane + (size_t)sy * pitch;
			const uint8_t* uvRow = uvPlane + (size_t)(sy >> 1) * pitch;
			uint32_t* dst = (uint32_t*)(pumpBuf.data() + (size_t)y * outW * 4u);

			if (swapRB) {
				// RGBA in little-endian memory: 0xAABBGGRR
				for (uint32_t x = 0; x < outW; ++x) {
					int c = ((int)yRow[xMap[x]] - 16) * 298;
					uint32_t uvx = uvXMap[x];
					int d = (int)uvRow[uvx] - 128;
					int e = (int)uvRow[uvx + 1] - 128;
					uint32_t r = clip[((c + cR * e + 128) >> 8) + 384];
					uint32_t g = clip[((c - cGU * d - cGV * e + 128) >> 8) + 384];
					uint32_t b = clip[((c + cB * d + 128) >> 8) + 384];
					dst[x] = 0xFF000000u | (b << 16) | (g << 8) | r;
				}
			} else {
				// BGRA in little-endian memory: 0xAARRGGBB
				for (uint32_t x = 0; x < outW; ++x) {
					int c = ((int)yRow[xMap[x]] - 16) * 298;
					uint32_t uvx = uvXMap[x];
					int d = (int)uvRow[uvx] - 128;
					int e = (int)uvRow[uvx + 1] - 128;
					uint32_t r = clip[((c + cR * e + 128) >> 8) + 384];
					uint32_t g = clip[((c - cGU * d - cGV * e + 128) >> 8) + 384];
					uint32_t b = clip[((c + cB * d + 128) >> 8) + 384];
					dst[x] = 0xFF000000u | (r << 16) | (g << 8) | b;
				}
			}
		}
	}

	void ConvertRgb32ToOut(
		const uint8_t* srcBase, int32_t stride, uint32_t frameH,
		uint32_t cropX, uint32_t cropY, uint32_t cropW, uint32_t cropH,
		uint32_t outW, uint32_t outH, bool swapRB)
	{
		EnsureResizeMaps(cropX, cropY, cropW, cropH, outW, outH);
		const size_t needed = (size_t)outW * (size_t)outH * 4u;
		if (!pumpBuf.resizeNoInit(needed)) return;

		const bool bottomUp = (stride < 0);
		const size_t absStride = bottomUp ? (size_t)(-stride) : (size_t)stride;
		const uint32_t* xMap = mapSrcX.data();
		const uint32_t* yMap = mapSrcY.data();

		for (uint32_t y = 0; y < outH; ++y) {
			uint32_t sy = yMap[y];
			if (bottomUp) sy = (frameH - 1u) - sy;
			const uint32_t* sRow = (const uint32_t*)(srcBase + (size_t)sy * absStride);
			uint32_t* dst = (uint32_t*)(pumpBuf.data() + (size_t)y * outW * 4u);
			if (swapRB) {
				for (uint32_t x = 0; x < outW; ++x) {
					uint32_t px = sRow[xMap[x]];
					dst[x] = 0xFF000000u
						| (px & 0x0000FF00u)
						| ((px & 0x00FF0000u) >> 16)
						| ((px & 0x000000FFu) << 16);
				}
			} else {
				for (uint32_t x = 0; x < outW; ++x) {
					dst[x] = sRow[xMap[x]] | 0xFF000000u;
				}
			}
		}
	}

	void PublishPumpBuf(uint32_t outW, uint32_t outH, bool swapRB) {
		const size_t needed = (size_t)outW * (size_t)outH * 4u;
		EnterCriticalSection(&bufLock);
		int back = 1 - frontBuf;
		if (!closing && pixelBuf[back].size() == needed && pumpBuf.size() == needed) {
			pixelBuf[back].swap(pumpBuf);
			bufSwapRB[back] = swapRB;
			frontBuf = back;
			hasNewFrame = true;
			hasNewFrameAtomic.store(true, std::memory_order_release);
		}
		LeaveCriticalSection(&bufLock);
	}

	void InitOutputBuffersLocked(uint32_t outW, uint32_t outH) {
		videoW = outW;
		videoH = outH;
		videoWAtomic.store(outW, std::memory_order_release);
		videoHAtomic.store(outH, std::memory_order_release);
		size_t byteCount = (size_t)outW * (size_t)outH * 4u;
		hasNewFrameAtomic.store(false, std::memory_order_release);
		EnterCriticalSection(&bufLock);
		pixelBuf[0].resizeNoInit(byteCount);
		pixelBuf[1].resizeNoInit(byteCount);
		pumpBuf.resizeNoInit(byteCount);
		frontBuf = 0;
		bufSwapRB[0] = false;
		bufSwapRB[1] = false;
		hasNewFrame = false;
		LeaveCriticalSection(&bufLock);
	}
};

static std::map<int, std::shared_ptr<PlayerSlot>> g_players;

static std::shared_ptr<PlayerSlot> FindSlot(int id)
{
	EnsureLocks();
	std::shared_ptr<PlayerSlot> res;
	EnterCriticalSection(&g_mapLock);
	auto it = g_players.find(id);
	if (it != g_players.end()) res = it->second;
	LeaveCriticalSection(&g_mapLock);
	return res;
}

static bool TryCreateSourceReader(
	IMFByteStream* byteStream,
	bool useHwD3D,
	Microsoft::WRL::ComPtr<IMFSourceReader>& outReader,
	bool& outUsingNv12,
	std::string& outModeName)
{
	outReader.Reset();
	outUsingNv12 = false;
	outModeName = "none";

	Microsoft::WRL::ComPtr<IMFAttributes> attrs;
	if (FAILED(MFCreateAttributes(&attrs, 3)) || !attrs) return false;

	if (useHwD3D && g_dxgiManager) {
		attrs->SetUnknown(MF_SOURCE_READER_D3D_MANAGER, g_dxgiManager.Get());
		attrs->SetUINT32(MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, TRUE);
		// IMPORTANT: Do NOT set MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING alongside D3D_MANAGER!
	} else {
		attrs->SetUINT32(MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING, TRUE);
		attrs->SetUINT32(MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, TRUE);
	}

	HRESULT hr = MFCreateSourceReaderFromByteStream(byteStream, attrs.Get(), &outReader);
	if (FAILED(hr) || !outReader) return false;

	// Disable all streams first, then selectively enable first video (+ optional audio)
	outReader->SetStreamSelection((DWORD)MF_SOURCE_READER_ALL_STREAMS, FALSE);
	if (FAILED(outReader->SetStreamSelection((DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM, TRUE))) {
		outReader.Reset();
		return false;
	}

	Microsoft::WRL::ComPtr<IMFMediaType> targetType;
	if (FAILED(MFCreateMediaType(&targetType)) || !targetType) {
		outReader.Reset();
		return false;
	}
	targetType->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);

	if (useHwD3D && g_dxgiManager) {
		targetType->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_NV12);
		hr = outReader->SetCurrentMediaType((DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM, nullptr, targetType.Get());
		if (SUCCEEDED(hr)) {
			outUsingNv12 = true;
			outModeName = "HW_NV12";
			return true;
		}
		outReader.Reset();
		return false;
	}

	targetType->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_RGB32);
	hr = outReader->SetCurrentMediaType((DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM, nullptr, targetType.Get());
	if (SUCCEEDED(hr)) {
		outUsingNv12 = false;
		outModeName = "SW_RGB32";
		return true;
	}

	targetType->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_NV12);
	hr = outReader->SetCurrentMediaType((DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM, nullptr, targetType.Get());
	if (SUCCEEDED(hr)) {
		outUsingNv12 = true;
		outModeName = "SW_NV12";
		return true;
	}

	outReader.Reset();
	return false;
}

static bool EnsureStagingNv12(
	Microsoft::WRL::ComPtr<ID3D11Texture2D>& stageTex,
	uint32_t& stageW, uint32_t& stageH,
	uint32_t reqW, uint32_t reqH)
{
	if (stageTex && stageW == reqW && stageH == reqH) return true;
	stageTex.Reset();
	stageW = 0; stageH = 0;
	if (!g_d3dDevice) return false;

	D3D11_TEXTURE2D_DESC stDesc = {};
	stDesc.Width = reqW;
	stDesc.Height = reqH;
	stDesc.MipLevels = 1;
	stDesc.ArraySize = 1;
	stDesc.Format = DXGI_FORMAT_NV12;
	stDesc.SampleDesc.Count = 1;
	stDesc.Usage = D3D11_USAGE_STAGING;
	stDesc.BindFlags = 0;
	stDesc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;

	EnterCriticalSection(&g_d3dLock);
	HRESULT hr = g_d3dDevice->CreateTexture2D(&stDesc, nullptr, &stageTex);
	LeaveCriticalSection(&g_d3dLock);
	if (FAILED(hr) || !stageTex) return false;
	stageW = reqW; stageH = reqH;
	return true;
}

static bool DecodeAndConvertSample(
	const std::shared_ptr<PlayerSlot>& self,
	IMFSample* sample,
	bool usingNv12,
	uint32_t& frameW, uint32_t& frameH,
	uint32_t& cropX, uint32_t& cropY, uint32_t& cropW, uint32_t& cropH,
	int32_t& defaultStride, bool& isBt709,
	uint32_t outW, uint32_t outH,
	Microsoft::WRL::ComPtr<ID3D11Texture2D>& stageNv12,
	uint32_t& stageNv12W, uint32_t& stageNv12H,
	bool swapRB)
{
	if (!sample) return false;

	// Path 1: Hardware DXGI D3D11 NV12 surface (zero black-box MediaPlayer QoS!)
	Microsoft::WRL::ComPtr<IMFMediaBuffer> buf0;
	if (SUCCEEDED(sample->GetBufferByIndex(0, &buf0)) && buf0) {
		Microsoft::WRL::ComPtr<IMFDXGIBuffer> dxgiBuf;
		if (SUCCEEDED(buf0.As(&dxgiBuf)) && dxgiBuf) {
			Microsoft::WRL::ComPtr<ID3D11Texture2D> srcTex;
			UINT subIdx = 0;
			if (SUCCEEDED(dxgiBuf->GetResource(IID_PPV_ARGS(&srcTex))) && srcTex) {
				dxgiBuf->GetSubresourceIndex(&subIdx);
				D3D11_TEXTURE2D_DESC srcDesc = {};
				srcTex->GetDesc(&srcDesc);
				if (srcDesc.Format == DXGI_FORMAT_NV12 && EnsureStagingNv12(stageNv12, stageNv12W, stageNv12H, srcDesc.Width, srcDesc.Height)) {
					D3D11_MAPPED_SUBRESOURCE mapped = {};
					bool mappedOk = false;
					EnterCriticalSection(&g_d3dLock);
					if (g_d3dContext) {
						g_d3dContext->CopySubresourceRegion(stageNv12.Get(), 0, 0, 0, 0, srcTex.Get(), subIdx, nullptr);
						if (SUCCEEDED(g_d3dContext->Map(stageNv12.Get(), 0, D3D11_MAP_READ, 0, &mapped)) && mapped.pData != nullptr) {
							mappedOk = true;
						}
					}
					LeaveCriticalSection(&g_d3dLock);
					if (mappedOk) {
						const uint8_t* yPlane = (const uint8_t*)mapped.pData;
						const uint8_t* uvPlane = yPlane + (size_t)srcDesc.Height * (size_t)mapped.RowPitch;
						const uint32_t effCX = (cropX < srcDesc.Width) ? cropX : 0u;
						const uint32_t effCY = (cropY < srcDesc.Height) ? cropY : 0u;
						const uint32_t effCW = (cropW > 0 && effCX + cropW <= srcDesc.Width) ? cropW : (srcDesc.Width - effCX);
						const uint32_t effCH = (cropH > 0 && effCY + cropH <= srcDesc.Height) ? cropH : (srcDesc.Height - effCY);
						self->ConvertNv12ToOut(yPlane, uvPlane, mapped.RowPitch, effCX, effCY, effCW, effCH, outW, outH, isBt709, swapRB);
						EnterCriticalSection(&g_d3dLock);
						if (g_d3dContext) g_d3dContext->Unmap(stageNv12.Get(), 0);
						LeaveCriticalSection(&g_d3dLock);
						return true;
					}
				}
			}
		}
	}

	// Path 2: Contiguous CPU buffer (software NV12 or RGB32 fallback)
	Microsoft::WRL::ComPtr<IMFMediaBuffer> contig;
	if (FAILED(sample->ConvertToContiguousBuffer(&contig)) || !contig) return false;

	BYTE* pData = nullptr;
	LONG pitch2D = 0;
	bool used2D = false;
	Microsoft::WRL::ComPtr<IMF2DBuffer> buf2D;
	if (SUCCEEDED(contig.As(&buf2D)) && buf2D) {
		if (SUCCEEDED(buf2D->Lock2D(&pData, &pitch2D)) && pData != nullptr) {
			used2D = true;
		}
	}
	DWORD maxLen = 0, curLen = 0;
	if (!used2D) {
		if (FAILED(contig->Lock(&pData, &maxLen, &curLen)) || pData == nullptr) return false;
	}

	bool ok = false;
	if (usingNv12) {
		uint32_t pitch = used2D ? (uint32_t)(pitch2D < 0 ? -pitch2D : pitch2D)
			: (uint32_t)(defaultStride != 0 ? (defaultStride < 0 ? -defaultStride : defaultStride) : (int32_t)frameW);
		if (pitch > 0 && frameH > 0) {
			const uint8_t* yPlane = pData;
			const uint8_t* uvPlane = yPlane + (size_t)frameH * (size_t)pitch;
			self->ConvertNv12ToOut(yPlane, uvPlane, pitch, cropX, cropY, cropW, cropH, outW, outH, isBt709, swapRB);
			ok = true;
		}
	} else {
		int32_t stride = used2D ? (int32_t)pitch2D : (defaultStride != 0 ? defaultStride : (int32_t)(frameW * 4u));
		if (stride != 0 && frameH > 0) {
			self->ConvertRgb32ToOut(pData, stride, frameH, cropX, cropY, cropW, cropH, outW, outH, swapRB);
			ok = true;
		}
	}

	if (used2D) buf2D->Unlock2D();
	else contig->Unlock();
	return ok;
}

static void RunSourceReaderWorker(
	std::shared_ptr<PlayerSlot> self,
	std::wstring wpath,
	std::vector<uint8_t> memBytes,
	bool hasMemBytes,
	bool loop,
	uint32_t gen)
{
	HRESULT hrCom = RoInitialize(RO_INIT_MULTITHREADED);
	EnsureD3D();
	EnsureMF();

	Windows::Storage::Streams::IRandomAccessStream^ winrtStream = nullptr;
	Microsoft::WRL::ComPtr<IMFByteStream> byteStream;
	StreamingFileByteStream* streamStatsPtr = nullptr;
	uint64_t streamFileSize = 0;
	Microsoft::WRL::ComPtr<IMFSourceReader> reader;
	std::string srcTag = "bytes";
	std::string modeName = "none";
	bool usingNv12 = false;
	bool usedFallbackFromStream = false;

	const ULONGLONG tOpenStream0 = GetTickCount64();
	bool usedStreamingFile = false;
	if (hasMemBytes) {
		try {
			auto memStream = ref new Windows::Storage::Streams::InMemoryRandomAccessStream();
			auto writer = ref new Windows::Storage::Streams::DataWriter(memStream);
			writer->WriteBytes(Platform::ArrayReference<uint8_t>(memBytes.data(), (unsigned int)memBytes.size()));
			WaitAsyncWorker(writer->StoreAsync());
			writer->DetachStream();
			memStream->Seek(0);
			winrtStream = memStream;
		} catch (...) {}
		std::vector<uint8_t>().swap(memBytes);
	} else {
		if (wpath.size() >= 2 && wpath[1] == L\':\' && wpath.find(L"://") == std::wstring::npos) {
			usedStreamingFile = OpenStreamingFileByteStream(wpath, byteStream, srcTag, &streamStatsPtr, &streamFileSize);
		}
		if (!usedStreamingFile) {
			OpenVideoRandomAccessStream(wpath, winrtStream, srcTag);
		}
	}

	if (!byteStream && winrtStream != nullptr) {
		IUnknown* pUnkStream = reinterpret_cast<IUnknown*>(winrtStream);
		if (FAILED(MFCreateMFByteStreamOnStreamEx(pUnkStream, &byteStream))) {
			byteStream.Reset();
		}
	}
	const ULONGLONG openStreamMs = GetTickCount64() - tOpenStream0;
	if (g_enableVideoPerfLog.load(std::memory_order_relaxed)) {
		char lbuf[192] = {};
		snprintf(lbuf, sizeof(lbuf), "OPEN_STREAM src=%s stream=%d ok=%d openStreamMs=%llu size=%llu",
			srcTag.c_str(), usedStreamingFile ? 1 : 0, byteStream ? 1 : 0,
			(unsigned long long)openStreamMs, (unsigned long long)streamFileSize);
		VideoLogLine(self->logId, lbuf);
	}

	bool staleOrClosed = false;
	EnterCriticalSection(&self->cs);
	staleOrClosed = (self->closing || self->loadGeneration != gen);
	LeaveCriticalSection(&self->cs);

	if (staleOrClosed || !byteStream) {
		if (!staleOrClosed) {
			EnterCriticalSection(&self->cs);
			if (!self->closing && self->loadGeneration == gen) {
				self->failedPendingAtomic.store(true, std::memory_order_release);
			}
			LeaveCriticalSection(&self->cs);
			VideoLogLine(self->logId, "FAILED open_stream", true);
		}
		streamStatsPtr = nullptr;
		byteStream.Reset();
		winrtStream = nullptr;
		if (SUCCEEDED(hrCom)) RoUninitialize();
		return;
	}

	// Prefer Hardware D3D11 NV12, automatically fall back to software RGB32/NV12 if needed
	const ULONGLONG tSr0 = GetTickCount64();
	ULONGLONG hwMs = 0, swMs = 0;
	if (!TryCreateSourceReader(byteStream.Get(), true, reader, usingNv12, modeName)) {
		hwMs = GetTickCount64() - tSr0;
		const ULONGLONG tSw0 = GetTickCount64();
		byteStream->SetCurrentPosition(0);
		TryCreateSourceReader(byteStream.Get(), false, reader, usingNv12, modeName);
		swMs = GetTickCount64() - tSw0;
	} else {
		hwMs = GetTickCount64() - tSr0;
	}

	// Safety fallback: if a container rejects the custom streaming IMFByteStream, retry via WinRT stream
	if (!reader && usedStreamingFile) {
		EnterCriticalSection(&self->cs);
		staleOrClosed = (self->closing || self->loadGeneration != gen);
		LeaveCriticalSection(&self->cs);
		if (!staleOrClosed) {
			usedFallbackFromStream = true;
			streamStatsPtr = nullptr;
			byteStream.Reset();
			winrtStream = nullptr;
			if (OpenVideoRandomAccessStream(wpath, winrtStream, srcTag) && winrtStream != nullptr) {
				IUnknown* pUnkStream = reinterpret_cast<IUnknown*>(winrtStream);
				if (SUCCEEDED(MFCreateMFByteStreamOnStreamEx(pUnkStream, &byteStream)) && byteStream) {
					if (!TryCreateSourceReader(byteStream.Get(), true, reader, usingNv12, modeName)) {
						byteStream->SetCurrentPosition(0);
						TryCreateSourceReader(byteStream.Get(), false, reader, usingNv12, modeName);
					}
				} else {
					byteStream.Reset();
				}
			}
		}
	}

	if (g_enableVideoPerfLog.load(std::memory_order_relaxed)) {
		char lbuf[192] = {};
		snprintf(lbuf, sizeof(lbuf), "SR_CREATE mode=%s src=%s hwMs=%llu swMs=%llu fallback=%d",
			modeName.c_str(), srcTag.c_str(), (unsigned long long)hwMs, (unsigned long long)swMs,
			usedFallbackFromStream ? 1 : 0);
		VideoLogLine(self->logId, lbuf);
	}

	if (!reader) {
		EnterCriticalSection(&self->cs);
		if (!self->closing && self->loadGeneration == gen) {
			self->failedPendingAtomic.store(true, std::memory_order_release);
		}
		LeaveCriticalSection(&self->cs);
		VideoLogLine(self->logId, "FAILED create_source_reader", true);
		streamStatsPtr = nullptr;
		byteStream.Reset();
		winrtStream = nullptr;
		if (SUCCEEDED(hrCom)) RoUninitialize();
		return;
	}

	// Query video stream format & crop aperture
	uint32_t frameW = 0, frameH = 0, cropX = 0, cropY = 0, cropW = 0, cropH = 0;
	int32_t defaultStride = 0;
	bool isBt709 = true;
	Microsoft::WRL::ComPtr<IMFMediaType> curVidType;
	if (SUCCEEDED(reader->GetCurrentMediaType((DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM, &curVidType)) && curVidType) {
		QueryVideoTypeInfo(curVidType.Get(), frameW, frameH, cropX, cropY, cropW, cropH, defaultStride, isBt709);
	}
	if (cropW == 0 || cropH == 0) {
		cropW = frameW > 0 ? frameW : 1280u;
		cropH = frameH > 0 ? frameH : 720u;
	}

	const int concurrentOthers = g_activeVideoCount.load(std::memory_order_relaxed);
	uint32_t maxCW = (concurrentOthers >= 2) ? 960u : 1280u;
	uint32_t maxCH = (concurrentOthers >= 2) ? 540u : 720u;
	uint32_t outW = cropW, outH = cropH;
	ClampVideoDims(outW, outH, maxCW, maxCH);

	// Query total duration
	int64_t durationMs = 0;
	{
		PROPVARIANT var = {};
		PropVariantInit(&var);
		if (SUCCEEDED(reader->GetPresentationAttribute((DWORD)MF_SOURCE_READER_MEDIASOURCE, MF_PD_DURATION, &var))) {
			if (var.vt == VT_UI8) durationMs = (int64_t)(var.uhVal.QuadPart / 10000ULL);
			else if (var.vt == VT_I8) durationMs = (int64_t)(var.hVal.QuadPart / 10000LL);
		}
		PropVariantClear(&var);
	}

	// Optional audio stream via XAudio2 2.9 (PCM 16-bit)
	bool hasAudio = false;
	IXAudio2SourceVoice* audioVoice = nullptr;
	std::vector<uint8_t> audioRing[8];
	int audioRingIdx = 0;
	const ULONGLONG tAud0 = GetTickCount64();
	{
		Microsoft::WRL::ComPtr<IMFMediaType> reqAud;
		if (SUCCEEDED(MFCreateMediaType(&reqAud)) && reqAud) {
			reqAud->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Audio);
			reqAud->SetGUID(MF_MT_SUBTYPE, MFAudioFormat_PCM);
			reqAud->SetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, 16);
			if (SUCCEEDED(reader->SetStreamSelection((DWORD)MF_SOURCE_READER_FIRST_AUDIO_STREAM, TRUE))
				&& SUCCEEDED(reader->SetCurrentMediaType((DWORD)MF_SOURCE_READER_FIRST_AUDIO_STREAM, nullptr, reqAud.Get()))) {
				Microsoft::WRL::ComPtr<IMFMediaType> actualAud;
				if (SUCCEEDED(reader->GetCurrentMediaType((DWORD)MF_SOURCE_READER_FIRST_AUDIO_STREAM, &actualAud)) && actualAud) {
					WAVEFORMATEX* wfx = nullptr;
					UINT32 wfxSz = 0;
					if (SUCCEEDED(MFCreateWaveFormatExFromMFMediaType(actualAud.Get(), &wfx, &wfxSz)) && wfx != nullptr) {
						EnsureXAudio2();
						EnterCriticalSection(&g_audioLock);
						if (g_xaudio != nullptr && g_masterVoice != nullptr) {
							if (SUCCEEDED(g_xaudio->CreateSourceVoice(&audioVoice, wfx, 0, 4.0f))) {
								hasAudio = true;
							}
						}
						LeaveCriticalSection(&g_audioLock);
						CoTaskMemFree(wfx);
					}
				}
			}
			if (!hasAudio) {
				reader->SetStreamSelection((DWORD)MF_SOURCE_READER_FIRST_AUDIO_STREAM, FALSE);
			}
		}
	}
	if (g_enableVideoPerfLog.load(std::memory_order_relaxed)) {
		char lbuf[96] = {};
		snprintf(lbuf, sizeof(lbuf), "AUDIO_INIT hasAudio=%d audMs=%llu",
			hasAudio ? 1 : 0, (unsigned long long)(GetTickCount64() - tAud0));
		VideoLogLine(self->logId, lbuf);
	}

	// Publish opened metadata to Haxe side
	bool wantPlayNow = false, pausedNow = false;
	double curRate = 1.0, curVol = 1.0;
	int64_t initialSeekMs = 0;
	bool hasInitialSeek = false;
	EnterCriticalSection(&self->cs);
	if (self->closing || self->loadGeneration != gen) {
		LeaveCriticalSection(&self->cs);
		if (audioVoice) audioVoice->DestroyVoice();
		reader.Reset(); byteStream.Reset(); winrtStream = nullptr;
		if (SUCCEEDED(hrCom)) RoUninitialize();
		return;
	}
	self->maxClampW = maxCW;
	self->maxClampH = maxCH;
	self->durationMs = durationMs;
	self->durationMsAtomic.store(durationMs, std::memory_order_relaxed);
	self->InitOutputBuffersLocked(outW, outH);
	self->isOpened = true;
	self->openedPendingAtomic.store(true, std::memory_order_release);
	self->openTick = GetTickCount64();
	self->UpdateActiveCountLocked();
	wantPlayNow = self->wantPlay;
	pausedNow = self->paused;
	curRate = self->rate;
	curVol = self->volume;
	if (self->hasPendingSeek && self->cachedPosMs > 0) {
		initialSeekMs = self->cachedPosMs;
		hasInitialSeek = true;
	} else if (wantPlayNow && !pausedNow && self->cachedPosMs == 0 && self->playRequestTick > 0) {
		ULONGLONG nowTick = GetTickCount64();
		int64_t catchupMs = (nowTick > self->playRequestTick) ? (int64_t)(nowTick - self->playRequestTick) : 0;
		if (catchupMs >= 45 && catchupMs <= 4000 && (durationMs <= 0 || catchupMs < durationMs - 200)) {
			initialSeekMs = catchupMs;
			hasInitialSeek = true;
		}
	}
	self->playRequestTick = 0;
	self->hasPendingSeek = false;
	LeaveCriticalSection(&self->cs);

	if (g_enableVideoPerfLog.load(std::memory_order_relaxed)) {
		char lbuf[256] = {};
		snprintf(lbuf, sizeof(lbuf), "OPENED mode=%s src=%s frame=%ux%u crop=%ux%u out=%ux%u dur=%lldms openMs=%llu audio=%d",
			modeName.c_str(), srcTag.c_str(), frameW, frameH, cropW, cropH, outW, outH,
			(long long)durationMs,
			(unsigned long long)(self->loadStartTick > 0 ? self->openTick - self->loadStartTick : 0),
			hasAudio ? 1 : 0);
		VideoLogLine(self->logId, lbuf);
	}

	if (audioVoice) {
		audioVoice->SetVolume((float)curVol);
		float freqRatio = (float)curRate;
		if (freqRatio < XAUDIO2_MIN_FREQ_RATIO) freqRatio = XAUDIO2_MIN_FREQ_RATIO;
		if (freqRatio > 4.0f) freqRatio = 4.0f;
		audioVoice->SetFrequencyRatio(freqRatio);
	}

	if (hasInitialSeek && initialSeekMs > 0) {
		const ULONGLONG tSeek0 = GetTickCount64();
		PROPVARIANT sv = {};
		sv.vt = VT_I8;
		sv.hVal.QuadPart = initialSeekMs * 10000LL;
		reader->SetCurrentPosition(kGuidNull, sv);
		self->cachedPosMsAtomic.store(initialSeekMs, std::memory_order_relaxed);
		if (g_enableVideoPerfLog.load(std::memory_order_relaxed)) {
			char lbuf[128] = {};
			snprintf(lbuf, sizeof(lbuf), "INITIAL_SEEK ms=%lld dur=%lldms seekMs=%llu",
				(long long)initialSeekMs, (long long)durationMs,
				(unsigned long long)(GetTickCount64() - tSeek0));
			VideoLogLine(self->logId, lbuf);
		}
	}

	// Main deterministic decode loop (ZERO keyframe-skipping MediaPlayer QoS!)
	Microsoft::WRL::ComPtr<ID3D11Texture2D> stageNv12;
	uint32_t stageNv12W = 0, stageNv12H = 0;
	Microsoft::WRL::ComPtr<IMFSample> pendingVideo;
	double pendingVideoPtsMs = 0.0;
	bool hasPendingVideo = false;
	bool videoEof = false;
	bool audioEof = !hasAudio;
	bool audioStarted = false;
	bool playing = (wantPlayNow && !pausedNow);
	bool clockRunning = false;
	double baseMediaMs = hasInitialSeek ? (double)initialSeekMs : 0.0;
	double baseQpcMs = QpcNowMs();
	int consecutiveDrops = 0;
	bool prewarmedFirst = false;
	bool stallPaused = false;

	// Heartbeat counters
	ULONGLONG hbStart = GetTickCount64();
	uint32_t hbDecoded = 0, hbShown = 0, hbDropped = 0;
	double hbMaxGap = 0.0, lastShowQpc = 0.0;

	if (playing && audioVoice) {
		audioVoice->Start(0);
		audioStarted = true;
	}

	auto ResetClock = [&](double mediaMs) {
		baseMediaMs = mediaMs;
		baseQpcMs = QpcNowMs();
		clockRunning = playing;
	};
	auto CurrentClockMs = [&]() -> double {
		if (!clockRunning) return baseMediaMs;
		return baseMediaMs + (QpcNowMs() - baseQpcMs) * curRate;
	};
	auto DoSeek = [&](int64_t ms) {
		if (ms < 0) ms = 0;
		PROPVARIANT sv = {};
		sv.vt = VT_I8;
		sv.hVal.QuadPart = ms * 10000LL;
		reader->Flush((DWORD)MF_SOURCE_READER_ALL_STREAMS);
		reader->SetCurrentPosition(kGuidNull, sv);
		pendingVideo.Reset();
		hasPendingVideo = false;
		videoEof = false;
		audioEof = !hasAudio;
		consecutiveDrops = 0;
		if (audioVoice) {
			audioVoice->Stop(0);
			audioVoice->FlushSourceBuffers();
			audioStarted = false;
			if (playing && !stallPaused) {
				audioVoice->Start(0);
				audioStarted = true;
			}
		}
		ResetClock((double)ms);
		self->cachedPosMsAtomic.store(ms, std::memory_order_relaxed);
	};

	if (playing) {
		ResetClock(baseMediaMs);
	}

	for (;;) {
		// 1) Drain commands
		std::deque<PlayerCmd> cmds;
		bool exitLoop = false;
		EnterCriticalSection(&self->cs);
		if (self->closing || self->loadGeneration != gen) {
			exitLoop = true;
		} else {
			if (!self->cmdQueue.empty()) {
				cmds.swap(self->cmdQueue);
			}
		}
		LeaveCriticalSection(&self->cs);
		if (exitLoop) break;

		for (const auto& cmd : cmds) {
			switch (cmd.type) {
				case CMD_PLAY:
					if (!playing) {
						double cur = CurrentClockMs();
						playing = true;
						stallPaused = false;
						self->stallPausedAtomic.store(false, std::memory_order_relaxed);
						self->lastMainTick.store(GetTickCount64(), std::memory_order_relaxed);
						ResetClock(cur);
						if (audioVoice && !audioStarted) {
							audioVoice->Start(0);
							audioStarted = true;
						}
					}
					break;
				case CMD_PAUSE:
					if (playing) {
						double cur = CurrentClockMs();
						playing = false;
						stallPaused = false;
						self->stallPausedAtomic.store(false, std::memory_order_relaxed);
						ResetClock(cur);
						if (audioVoice && audioStarted) {
							audioVoice->Stop(0);
							audioStarted = false;
						}
					}
					break;
				case CMD_STOP:
					playing = false;
					stallPaused = false;
					self->stallPausedAtomic.store(false, std::memory_order_relaxed);
					DoSeek(0);
					break;
				case CMD_SEEK:
					DoSeek(cmd.i64Val);
					break;
				case CMD_RATE: {
					double cur = CurrentClockMs();
					curRate = cmd.dVal;
					ResetClock(cur);
					if (audioVoice) {
						float fr = (float)curRate;
						if (fr < XAUDIO2_MIN_FREQ_RATIO) fr = XAUDIO2_MIN_FREQ_RATIO;
						if (fr > 4.0f) fr = 4.0f;
						audioVoice->SetFrequencyRatio(fr);
					}
					break;
				}
				case CMD_VOLUME:
					curVol = cmd.dVal;
					if (audioVoice) audioVoice->SetVolume((float)curVol);
					break;
			}
		}

		// 2) Prewarm one frame when paused at load, then sleep cleanly
		if (!playing && prewarmedFirst) {
			if (self->wakeEvent != nullptr) WaitForSingleObjectEx(self->wakeEvent, 16, FALSE);
			else Sleep(16);
			continue;
		}

		// 2b) Auto-freeze video & audio if the game main thread stalls (>150ms without heartbeat)
		if (playing && prewarmedFirst && self->mainTickArmed.load(std::memory_order_relaxed)) {
			const ULONGLONG nowW = GetTickCount64();
			const ULONGLONG lastM = self->lastMainTick.load(std::memory_order_relaxed);
			const ULONGLONG staleMs = (lastM > 0 && nowW >= lastM) ? (nowW - lastM) : 0ULL;
			if (staleMs > 150ULL) {
				if (!stallPaused) {
					double cur = CurrentClockMs();
					ResetClock(cur);
					clockRunning = false;
					if (audioVoice && audioStarted) {
						audioVoice->Stop(0);
						audioStarted = false;
					}
					stallPaused = true;
					self->stallPausedAtomic.store(true, std::memory_order_release);
					if (g_enableVideoPerfLog.load(std::memory_order_relaxed)) {
						char lbuf[128] = {};
						snprintf(lbuf, sizeof(lbuf), "STALL_PAUSE stale=%llums pos=%lldms", (unsigned long long)staleMs, (long long)cur);
						VideoLogLine(self->logId, lbuf);
					}
				}
				if (self->wakeEvent != nullptr) WaitForSingleObjectEx(self->wakeEvent, 16, FALSE);
				else Sleep(16);
				continue;
			} else if (stallPaused) {
				double cur = CurrentClockMs();
				ResetClock(cur);
				if (audioVoice && !audioStarted) {
					audioVoice->Start(0);
					audioStarted = true;
				}
				stallPaused = false;
				self->stallPausedAtomic.store(false, std::memory_order_release);
				if (g_enableVideoPerfLog.load(std::memory_order_relaxed)) {
					char lbuf[128] = {};
					snprintf(lbuf, sizeof(lbuf), "STALL_RESUME stale=%llums pos=%lldms", (unsigned long long)staleMs, (long long)cur);
					VideoLogLine(self->logId, lbuf);
				}
			}
		}

		// 3) Feed XAudio2 voice if active so audio never underruns
		if (playing && hasAudio && audioVoice && !audioEof) {
			XAUDIO2_VOICE_STATE vs = {};
			audioVoice->GetState(&vs, XAUDIO2_VOICE_NOSAMPLESPLAYED);
			int audReads = 0;
			while (vs.BuffersQueued < 6 && !audioEof && audReads < 8) {
				audReads++;
				DWORD actualIdx = 0, flags = 0;
				LONGLONG ts = 0;
				Microsoft::WRL::ComPtr<IMFSample> aSample;
				HRESULT hr = reader->ReadSample((DWORD)MF_SOURCE_READER_FIRST_AUDIO_STREAM, 0, &actualIdx, &flags, &ts, &aSample);
				if (FAILED(hr) || (flags & MF_SOURCE_READERF_ENDOFSTREAM)) {
					audioEof = true;
					break;
				}
				if (aSample) {
					Microsoft::WRL::ComPtr<IMFMediaBuffer> aBuf;
					if (SUCCEEDED(aSample->ConvertToContiguousBuffer(&aBuf)) && aBuf) {
						BYTE* ap = nullptr;
						DWORD amax = 0, acur = 0;
						if (SUCCEEDED(aBuf->Lock(&ap, &amax, &acur))) {
							if (ap && acur > 0) {
								auto& slotBuf = audioRing[audioRingIdx];
								audioRingIdx = (audioRingIdx + 1) & 7;
								slotBuf.assign(ap, ap + acur);
								aBuf->Unlock();
								XAUDIO2_BUFFER xb = {};
								xb.AudioBytes = (UINT32)slotBuf.size();
								xb.pAudioData = slotBuf.data();
								if (SUCCEEDED(audioVoice->SubmitSourceBuffer(&xb))) {
									vs.BuffersQueued++;
								}
							} else {
								aBuf->Unlock();
							}
						}
					}
				}
			}
		}

		// 4) Pull next video sample if needed
		if (!hasPendingVideo && !videoEof) {
			DWORD actualIdx = 0, flags = 0;
			LONGLONG ts = 0;
			Microsoft::WRL::ComPtr<IMFSample> vSample;
			HRESULT hr = reader->ReadSample((DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM, 0, &actualIdx, &flags, &ts, &vSample);
			if (FAILED(hr)) {
				EnterCriticalSection(&self->cs);
				if (!self->closing && self->loadGeneration == gen) {
					self->failedPendingAtomic.store(true, std::memory_order_release);
				}
				LeaveCriticalSection(&self->cs);
				if (g_enableVideoPerfLog.load(std::memory_order_relaxed)) {
					char lbuf[128] = {};
					snprintf(lbuf, sizeof(lbuf), "FAILED read_video hr=0x%08lX", (unsigned long)hr);
					VideoLogLine(self->logId, lbuf, true);
				}
				break;
			}
			if (flags & MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED) {
				Microsoft::WRL::ComPtr<IMFMediaType> newMt;
				if (SUCCEEDED(reader->GetCurrentMediaType((DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM, &newMt)) && newMt) {
					QueryVideoTypeInfo(newMt.Get(), frameW, frameH, cropX, cropY, cropW, cropH, defaultStride, isBt709);
					if (cropW == 0 || cropH == 0) { cropW = frameW; cropH = frameH; }
				}
			}
			if (flags & MF_SOURCE_READERF_ENDOFSTREAM) {
				videoEof = true;
			} else if (vSample) {
				pendingVideo = vSample;
				pendingVideoPtsMs = (ts >= 0) ? ((double)ts / 10000.0) : CurrentClockMs();
				hasPendingVideo = true;
				hbDecoded++;
			}
		}

		// 5) Handle end of video (loop or signal ENDED)
		if (videoEof && !hasPendingVideo) {
			if (loop) {
				DoSeek(0);
				VideoLogLine(self->logId, "LOOP");
				continue;
			} else {
				EnterCriticalSection(&self->cs);
				if (!self->closing && self->loadGeneration == gen) {
					self->wantPlay = false;
					self->endedPendingAtomic.store(true, std::memory_order_release);
					self->UpdateActiveCountLocked();
				}
				LeaveCriticalSection(&self->cs);
				playing = false;
				stallPaused = false;
				self->stallPausedAtomic.store(false, std::memory_order_relaxed);
				clockRunning = false;
				if (audioVoice && audioStarted) {
					audioVoice->Stop(0);
					audioStarted = false;
				}
				VideoLogLine(self->logId, "ENDED", true);
				if (self->wakeEvent != nullptr) WaitForSingleObjectEx(self->wakeEvent, 32, FALSE);
				else Sleep(32);
				continue;
			}
		}

		// 6) Pace & present pendingVideo at exact PTS
		if (hasPendingVideo) {
			const double clockNow = CurrentClockMs();
			const double deltaMs = pendingVideoPtsMs - clockNow;

			if (!playing && !prewarmedFirst) {
				// Show first frame immediately while paused
				bool swapRB = self->wantSwapRB.load(std::memory_order_relaxed);
				if (DecodeAndConvertSample(self, pendingVideo.Get(), usingNv12, frameW, frameH, cropX, cropY, cropW, cropH, defaultStride, isBt709, outW, outH, stageNv12, stageNv12W, stageNv12H, swapRB)) {
					self->PublishPumpBuf(outW, outH, swapRB);
					self->cachedPosMsAtomic.store((int64_t)pendingVideoPtsMs, std::memory_order_relaxed);
					if (g_enableVideoPerfLog.load(std::memory_order_relaxed) && !self->gotFirstFrame.exchange(true, std::memory_order_relaxed)) {
						const ULONGLONG nowFf = GetTickCount64();
						uint64_t sR = 0, sH = 0, sM = 0, sD = 0, sS = 0, sB = 0;
						if (streamStatsPtr != nullptr) {
							streamStatsPtr->GetStats(sR, sH, sM, sD, sS, sB);
						}
						char lbuf[288] = {};
						snprintf(lbuf, sizeof(lbuf), "FIRST_FRAME mode=%s src=%s sinceOpen=%llums sinceLoad=%llums pos=%lldms reads=%llu hits=%llu miss=%llu direct=%llu seeks=%llu bytes=%llu",
							modeName.c_str(), srcTag.c_str(),
							(unsigned long long)(self->openTick > 0 ? nowFf - self->openTick : 0),
							(unsigned long long)(self->loadStartTick > 0 ? nowFf - self->loadStartTick : 0),
							(long long)pendingVideoPtsMs,
							(unsigned long long)sR, (unsigned long long)sH, (unsigned long long)sM,
							(unsigned long long)sD, (unsigned long long)sS, (unsigned long long)sB);
						VideoLogLine(self->logId, lbuf);
					}
				}
				pendingVideo.Reset();
				hasPendingVideo = false;
				prewarmedFirst = true;
				continue;
			}

			if (deltaMs > 2.0) {
				DWORD waitMs = (deltaMs > 8.0) ? 8u : (DWORD)deltaMs;
				if (waitMs < 1u) waitMs = 1u;
				if (self->wakeEvent != nullptr) WaitForSingleObjectEx(self->wakeEvent, waitMs, FALSE);
				else Sleep(waitMs);
				continue;
			}

			// If heavily behind (> 100 ms), skip CPU conversion up to 3 frames in a row to catch up cleanly
			if (deltaMs < -100.0 && consecutiveDrops < 3) {
				pendingVideo.Reset();
				hasPendingVideo = false;
				consecutiveDrops++;
				hbDropped++;
				continue;
			}

			// Convert & publish frame
			double tConv0 = QpcNowMs();
			bool swapRB = self->wantSwapRB.load(std::memory_order_relaxed);
			bool ok = DecodeAndConvertSample(self, pendingVideo.Get(), usingNv12, frameW, frameH, cropX, cropY, cropW, cropH, defaultStride, isBt709, outW, outH, stageNv12, stageNv12W, stageNv12H, swapRB);
			double tConv1 = QpcNowMs();
			if (ok) {
				self->PublishPumpBuf(outW, outH, swapRB);
				self->cachedPosMsAtomic.store((int64_t)pendingVideoPtsMs, std::memory_order_relaxed);
				hbShown++;
				if (lastShowQpc > 0.0) {
					double g = tConv1 - lastShowQpc;
					if (g > hbMaxGap) hbMaxGap = g;
				}
				lastShowQpc = tConv1;
				if (g_enableVideoPerfLog.load(std::memory_order_relaxed) && !self->gotFirstFrame.exchange(true, std::memory_order_relaxed)) {
					const ULONGLONG nowFf = GetTickCount64();
					uint64_t sR = 0, sH = 0, sM = 0, sD = 0, sS = 0, sB = 0;
					if (streamStatsPtr != nullptr) {
						streamStatsPtr->GetStats(sR, sH, sM, sD, sS, sB);
					}
					char lbuf[288] = {};
					snprintf(lbuf, sizeof(lbuf), "FIRST_FRAME mode=%s src=%s sinceOpen=%llums sinceLoad=%llums conv=%.2fms pos=%lldms reads=%llu hits=%llu miss=%llu direct=%llu seeks=%llu bytes=%llu",
						modeName.c_str(), srcTag.c_str(),
						(unsigned long long)(self->openTick > 0 ? nowFf - self->openTick : 0),
						(unsigned long long)(self->loadStartTick > 0 ? nowFf - self->loadStartTick : 0),
						tConv1 - tConv0, (long long)pendingVideoPtsMs,
						(unsigned long long)sR, (unsigned long long)sH, (unsigned long long)sM,
						(unsigned long long)sD, (unsigned long long)sS, (unsigned long long)sB);
					VideoLogLine(self->logId, lbuf);
				}
			}
			pendingVideo.Reset();
			hasPendingVideo = false;
			prewarmedFirst = true;
			consecutiveDrops = 0;
		}

		// 7) Heartbeat every 2 seconds
		if (playing) {
			ULONGLONG nowHb = GetTickCount64();
			if (nowHb - hbStart >= 2000ULL) {
				hbStart = nowHb;
				if (g_enableVideoPerfLog.load(std::memory_order_relaxed)) {
					uint32_t pulls = self->hbPullCount.exchange(0, std::memory_order_relaxed);
					UINT32 audQ = 0;
					if (audioVoice) {
						XAUDIO2_VOICE_STATE vs = {};
						audioVoice->GetState(&vs, XAUDIO2_VOICE_NOSAMPLESPLAYED);
						audQ = vs.BuffersQueued;
					}
					char lbuf[224] = {};
					snprintf(lbuf, sizeof(lbuf), "HEARTBEAT mode=%s dec=%u shown=%u drop=%u pulls=%u audQ=%u maxGap=%.1fms pos=%lldms",
						modeName.c_str(), hbDecoded, hbShown, hbDropped, pulls, (unsigned int)audQ, hbMaxGap,
						(long long)self->cachedPosMsAtomic.load(std::memory_order_relaxed));
					VideoLogLine(self->logId, lbuf);
				} else {
					self->hbPullCount.store(0, std::memory_order_relaxed);
				}
				hbDecoded = 0; hbShown = 0; hbDropped = 0; hbMaxGap = 0.0;
			}
		}
	}

	if (audioVoice) {
		try {
			audioVoice->Stop(0);
			audioVoice->FlushSourceBuffers();
			audioVoice->DestroyVoice();
		} catch (...) {}
		audioVoice = nullptr;
	}
	pendingVideo.Reset();
	stageNv12.Reset();
	reader.Reset();
	streamStatsPtr = nullptr;
	byteStream.Reset();
	winrtStream = nullptr;
	if (SUCCEEDED(hrCom)) RoUninitialize();
}

static std::atomic<bool> g_h264WarmStarted{false};

static void WarmupH264DecoderOnce()
{
	bool expected = false;
	if (!g_h264WarmStarted.compare_exchange_strong(expected, true)) return;

	const ULONGLONG t0 = GetTickCount64();
	int srOk = 0;
	UINT32 hwCount = 0;
	int activated = 0;

	try {
		Microsoft::WRL::ComPtr<IMFSourceResolver> resolver;
		if (SUCCEEDED(MFCreateSourceResolver(&resolver)) && resolver) {
			srOk = 1;
		}

		MFT_REGISTER_TYPE_INFO inType = { MFMediaType_Video, MFVideoFormat_H264 };
		MFT_REGISTER_TYPE_INFO outType = { MFMediaType_Video, MFVideoFormat_NV12 };
		IMFActivate** activates = nullptr;
		HRESULT hr = MFTEnumEx(
			MFT_CATEGORY_VIDEO_DECODER,
			MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER,
			&inType,
			&outType,
			&activates,
			&hwCount
		);
		if (SUCCEEDED(hr) && activates != nullptr) {
			if (hwCount > 0 && activates[0] != nullptr) {
				Microsoft::WRL::ComPtr<IMFTransform> mft;
				if (SUCCEEDED(activates[0]->ActivateObject(__uuidof(IMFTransform), reinterpret_cast<void**>(mft.GetAddressOf()))) && mft) {
					activated = 1;
					DWORD inStreams = 0, outStreams = 0;
					mft->GetStreamCount(&inStreams, &outStreams);
					Microsoft::WRL::ComPtr<IMFAttributes> mftAttrs;
					mft->GetAttributes(&mftAttrs);
					mft.Reset();
					activates[0]->ShutdownObject();
				}
			}
			for (UINT32 i = 0; i < hwCount; ++i) {
				if (activates[i] != nullptr) activates[i]->Release();
			}
			CoTaskMemFree(activates);
		}
	} catch (...) {}

	if (g_enableVideoPerfLog.load(std::memory_order_relaxed)) {
		char lbuf[128] = {};
		snprintf(lbuf, sizeof(lbuf), "WARMUP_H264 ms=%llu sr=%d hwCount=%u activated=%d",
			(unsigned long long)(GetTickCount64() - t0), srOk, (unsigned int)hwCount, activated);
		VideoLogLine(0, lbuf);
	}
}

static void ReplenishWarmPoolAsync()
{
	// Initialize D3D + MF + H.264 HW MFT + XAudio2 asynchronously once so first video opens fast
	std::thread([]() {
		HRESULT hrCom = RoInitialize(RO_INIT_MULTITHREADED);
		EnsureD3D();
		EnsureMF();
		WarmupH264DecoderOnce();
		EnsureXAudio2();
		if (SUCCEEDED(hrCom)) RoUninitialize();
	}).detach();
}

static int CreateSlot()
{
	EnsureLocks();
	auto slot = std::make_shared<PlayerSlot>();
	EnterCriticalSection(&g_mapLock);
	int id = g_nextId++;
	slot->logId = id;
	g_players[id] = slot;
	LeaveCriticalSection(&g_mapLock);
	return id;
}

static void DestroySlot(int id)
{
	EnsureLocks();
	std::shared_ptr<PlayerSlot> slot;
	EnterCriticalSection(&g_mapLock);
	auto it = g_players.find(id);
	if (it != g_players.end()) {
		slot = it->second;
		g_players.erase(it);
	}
	LeaveCriticalSection(&g_mapLock);
	if (!slot) return;
	VideoLogLine(slot->logId, "DESTROY", true);

	EnterCriticalSection(&slot->cs);
	slot->closing = true;
	slot->loadGeneration++;
	slot->isOpened = false;
	slot->wantPlay = false;
	slot->playRequestTick = 0;
	slot->UpdateActiveCountLocked();
	slot->cmdQueue.clear();
	LeaveCriticalSection(&slot->cs);

	slot->hasNewFrameAtomic.store(false, std::memory_order_release);
	slot->openedPendingAtomic.store(false, std::memory_order_release);
	slot->endedPendingAtomic.store(false, std::memory_order_release);
	slot->failedPendingAtomic.store(false, std::memory_order_release);
	EnterCriticalSection(&slot->bufLock);
	slot->hasNewFrame = false;
	slot->pixelBuf[0].clear();
	slot->pixelBuf[1].clear();
	LeaveCriticalSection(&slot->bufLock);

	if (slot->wakeEvent != nullptr) {
		SetEvent(slot->wakeEvent);
	}
}

static void ResetSlotForLoadLocked(const std::shared_ptr<PlayerSlot>& slot, bool loop, uint32_t& outGen)
{
	outGen = ++slot->loadGeneration;
	slot->isOpened = false;
	slot->loopEnabled = loop;
	slot->hasPendingSeek = false;
	slot->playRequestTick = 0;
	slot->durationMs = 0;
	slot->cachedPosMs = 0;
	slot->openedPendingAtomic.store(false, std::memory_order_release);
	slot->endedPendingAtomic.store(false, std::memory_order_release);
	slot->failedPendingAtomic.store(false, std::memory_order_release);
	slot->durationMsAtomic.store(0, std::memory_order_relaxed);
	slot->cachedPosMsAtomic.store(0, std::memory_order_relaxed);
	slot->loadStartTick = GetTickCount64();
	slot->openTick = 0;
	slot->gotFirstFrame.store(false, std::memory_order_relaxed);
	slot->lastPullTick.store(0, std::memory_order_relaxed);
	slot->lastPullGapLogTick.store(0, std::memory_order_relaxed);
	slot->hbPullCount.store(0, std::memory_order_relaxed);
	slot->cmdQueue.clear();
	slot->UpdateActiveCountLocked();
}

static bool LoadPath(int id, const char* utf8Path, bool loop)
{
	auto slot = FindSlot(id);
	if (!slot || !utf8Path || !*utf8Path) return false;

	std::wstring wpath = Utf8ToWide(utf8Path);
	if (wpath.empty()) return false;

	uint32_t gen = 0;
	EnterCriticalSection(&slot->cs);
	if (slot->closing) { LeaveCriticalSection(&slot->cs); return false; }
	ResetSlotForLoadLocked(slot, loop, gen);
	LeaveCriticalSection(&slot->cs);

	if (g_enableVideoPerfLog.load(std::memory_order_relaxed)) {
		std::string lmsg = std::string("LOAD loop=") + (loop ? "1" : "0") + " path=" + utf8Path;
		VideoLogLine(slot->logId, lmsg.c_str());
	}

	slot->hasNewFrameAtomic.store(false, std::memory_order_release);
	EnterCriticalSection(&slot->bufLock);
	slot->hasNewFrame = false;
	LeaveCriticalSection(&slot->bufLock);
	if (slot->wakeEvent != nullptr) SetEvent(slot->wakeEvent);

	std::thread(RunSourceReaderWorker, slot, wpath, std::vector<uint8_t>(), false, loop, gen).detach();
	return true;
}

static bool LoadBytes(int id, const uint8_t* ptr, int len, bool loop)
{
	auto slot = FindSlot(id);
	if (!slot || !ptr || len <= 0) return false;

	std::vector<uint8_t> copyBuf(ptr, ptr + len);
	uint32_t gen = 0;
	EnterCriticalSection(&slot->cs);
	if (slot->closing) { LeaveCriticalSection(&slot->cs); return false; }
	ResetSlotForLoadLocked(slot, loop, gen);
	LeaveCriticalSection(&slot->cs);

	if (g_enableVideoPerfLog.load(std::memory_order_relaxed)) {
		char lbuf[96] = {};
		snprintf(lbuf, sizeof(lbuf), "LOAD_BYTES loop=%d len=%d", loop ? 1 : 0, len);
		VideoLogLine(slot->logId, lbuf);
	}

	slot->hasNewFrameAtomic.store(false, std::memory_order_release);
	EnterCriticalSection(&slot->bufLock);
	slot->hasNewFrame = false;
	LeaveCriticalSection(&slot->bufLock);
	if (slot->wakeEvent != nullptr) SetEvent(slot->wakeEvent);

	std::thread(RunSourceReaderWorker, slot, std::wstring(), std::move(copyBuf), true, loop, gen).detach();
	return true;
}

static void NudgeAllPlayingVideos(int deltaMs)
{
	if (deltaMs == 0) return;
	EnsureLocks();
	std::vector<std::shared_ptr<PlayerSlot>> active;
	EnterCriticalSection(&g_mapLock);
	for (auto& kv : g_players) {
		if (kv.second) active.push_back(kv.second);
	}
	LeaveCriticalSection(&g_mapLock);

	for (auto& slot : active) {
		EnterCriticalSection(&slot->cs);
		if (!slot->closing && slot->isOpened && slot->wantPlay && !slot->paused) {
			int64_t newPos = slot->cachedPosMsAtomic.load(std::memory_order_relaxed) + (int64_t)deltaMs;
			if (newPos < 0) newPos = 0;
			if (slot->durationMs > 100 && newPos > slot->durationMs - 50) newPos = slot->durationMs - 50;
			slot->cachedPosMs = newPos;
			slot->cachedPosMsAtomic.store(newPos, std::memory_order_relaxed);
			slot->hasPendingSeek = true;
			slot->EnqueueCmdLocked(CMD_SEEK, newPos, 0.0);
		}
		LeaveCriticalSection(&slot->cs);
	}
}

} // namespace hxvlc_uwp_native
')
class UWPVideoBackend
{
	public static function warmupAsync():Void
	{
		untyped __cpp__('hxvlc_uwp_native::ReplenishWarmPoolAsync()');
	}

	public static function nudgeAllPlayingVideos(deltaMs:Int):Void
	{
		untyped __cpp__('hxvlc_uwp_native::NudgeAllPlayingVideos({0})', deltaMs);
	}

	public static function create():Int
	{
		return untyped __cpp__('hxvlc_uwp_native::CreateSlot()');
	}

	public static function destroy(id:Int):Void
	{
		untyped __cpp__('hxvlc_uwp_native::DestroySlot({0})', id);
	}

	public static function loadFromPath(id:Int, path:String, loop:Bool):Bool
	{
		if (path == null || path.length == 0)
			return false;
		return untyped __cpp__('hxvlc_uwp_native::LoadPath({0}, {1}.utf8_str(), {2})', id, path, loop);
	}

	public static function loadFromBytes(id:Int, data:BytesData, loop:Bool):Bool
	{
		if (data == null || data.length == 0)
			return false;
		final len:Int = data.length;
		return untyped __cpp__('hxvlc_uwp_native::LoadBytes({0}, (const uint8_t*)({1}->GetBase()), {2}, {3})', id, data, len, loop);
	}

	@:functionCode('
		auto slot = hxvlc_uwp_native::FindSlot(id);
		if (!slot) return false;
		EnterCriticalSection(&slot->cs);
		slot->wantPlay = true;
		slot->paused = false;
		if (!slot->closing && !slot->isOpened && slot->playRequestTick == 0) {
			slot->playRequestTick = GetTickCount64();
		}
		slot->UpdateActiveCountLocked();
		if (!slot->closing && slot->isOpened) {
			slot->EnqueueCmdLocked(hxvlc_uwp_native::CMD_VOLUME, 0, slot->volume);
			slot->EnqueueCmdLocked(hxvlc_uwp_native::CMD_PLAY, 0, 0.0);
		}
		LeaveCriticalSection(&slot->cs);
		return true;
	')
	public static function play(id:Int):Bool
	{
		return false;
	}

	@:functionCode('
		auto slot = hxvlc_uwp_native::FindSlot(id);
		if (!slot) return;
		EnterCriticalSection(&slot->cs);
		slot->paused = true;
		slot->playRequestTick = 0;
		slot->UpdateActiveCountLocked();
		if (!slot->closing && slot->isOpened) {
			slot->EnqueueCmdLocked(hxvlc_uwp_native::CMD_PAUSE, 0, 0.0);
		}
		LeaveCriticalSection(&slot->cs);
	')
	public static function pause(id:Int):Void {}

	@:functionCode('
		auto slot = hxvlc_uwp_native::FindSlot(id);
		if (!slot) return;
		EnterCriticalSection(&slot->cs);
		slot->wantPlay = true;
		slot->paused = false;
		if (!slot->closing && !slot->isOpened && slot->playRequestTick == 0) {
			slot->playRequestTick = GetTickCount64();
		}
		slot->UpdateActiveCountLocked();
		if (!slot->closing && slot->isOpened) {
			slot->EnqueueCmdLocked(hxvlc_uwp_native::CMD_VOLUME, 0, slot->volume);
			slot->EnqueueCmdLocked(hxvlc_uwp_native::CMD_PLAY, 0, 0.0);
		}
		LeaveCriticalSection(&slot->cs);
	')
	public static function resume(id:Int):Void {}

	@:functionCode('
		auto slot = hxvlc_uwp_native::FindSlot(id);
		if (!slot) return;
		EnterCriticalSection(&slot->cs);
		slot->wantPlay = false;
		slot->paused = false;
		slot->playRequestTick = 0;
		slot->cachedPosMs = 0;
		slot->cachedPosMsAtomic.store(0, std::memory_order_relaxed);
		slot->hasPendingSeek = false;
		slot->UpdateActiveCountLocked();
		if (!slot->closing && slot->isOpened) {
			slot->EnqueueCmdLocked(hxvlc_uwp_native::CMD_STOP, 0, 0.0);
		}
		LeaveCriticalSection(&slot->cs);
	')
	public static function stop(id:Int):Void {}

	@:functionCode('
		auto slot = hxvlc_uwp_native::FindSlot(id);
		if (!slot) return false;
		return slot->isPlayingAtomic.load(std::memory_order_relaxed);
	')
	public static function isPlaying(id:Int):Bool
	{
		return false;
	}

	@:functionCode('
		auto slot = hxvlc_uwp_native::FindSlot(id);
		if (!slot) return 0;
		return (int)slot->videoWAtomic.load(std::memory_order_acquire);
	')
	public static function getWidth(id:Int):Int
	{
		return 0;
	}

	@:functionCode('
		auto slot = hxvlc_uwp_native::FindSlot(id);
		if (!slot) return 0;
		return (int)slot->videoHAtomic.load(std::memory_order_acquire);
	')
	public static function getHeight(id:Int):Int
	{
		return 0;
	}

	@:functionCode('
		auto slot = hxvlc_uwp_native::FindSlot(id);
		if (!slot) return false;
		return slot->openedPendingAtomic.exchange(false, std::memory_order_acq_rel);
	')
	public static function pollOpened(id:Int):Bool
	{
		return false;
	}

	@:functionCode('
		auto slot = hxvlc_uwp_native::FindSlot(id);
		if (!slot) return false;
		slot->lastMainTick.store(GetTickCount64(), std::memory_order_relaxed);
		if (slot->stallPausedAtomic.load(std::memory_order_acquire) && slot->wakeEvent != nullptr) SetEvent(slot->wakeEvent);
		return slot->endedPendingAtomic.exchange(false, std::memory_order_acq_rel);
	')
	public static function pollEnded(id:Int):Bool
	{
		return false;
	}

	@:functionCode('
		auto slot = hxvlc_uwp_native::FindSlot(id);
		if (!slot) return false;
		slot->lastMainTick.store(GetTickCount64(), std::memory_order_relaxed);
		if (slot->stallPausedAtomic.load(std::memory_order_acquire) && slot->wakeEvent != nullptr) SetEvent(slot->wakeEvent);
		return slot->failedPendingAtomic.exchange(false, std::memory_order_acq_rel);
	')
	public static function pollFailed(id:Int):Bool
	{
		return false;
	}

	@:functionCode('
		auto slot = hxvlc_uwp_native::FindSlot(id);
		if (!slot) return;
		slot->wantSwapRB.store(swapRB, std::memory_order_relaxed);
	')
	public static function setSwapRB(id:Int, swapRB:Bool):Void {}

	@:functionCode('
		auto slot = hxvlc_uwp_native::FindSlot(id);
		if (!slot || outBytes == null()) return false;
		slot->lastMainTick.store(GetTickCount64(), std::memory_order_relaxed);
		slot->mainTickArmed.store(true, std::memory_order_relaxed);
		if (slot->stallPausedAtomic.load(std::memory_order_acquire) && slot->wakeEvent != nullptr) SetEvent(slot->wakeEvent);
		slot->wantSwapRB.store(swapRB, std::memory_order_relaxed);
		if (!slot->hasNewFrameAtomic.load(std::memory_order_acquire)) {
			if (hxvlc_uwp_native::g_enableVideoPerfLog.load(std::memory_order_relaxed) && slot->isPlayingAtomic.load(std::memory_order_relaxed)) {
				ULONGLONG nowP = GetTickCount64();
				ULONGLONG prevP = slot->lastPullTick.load(std::memory_order_relaxed);
				ULONGLONG prevLog = slot->lastPullGapLogTick.load(std::memory_order_relaxed);
				if (prevP > 0 && (nowP - prevP) >= 80ULL && (nowP - prevLog) >= 250ULL) {
					slot->lastPullGapLogTick.store(nowP, std::memory_order_relaxed);
					char lbuf[160] = {};
					snprintf(lbuf, sizeof(lbuf), "PULL_GAP noNewFrameFor=%llums pos=%lldms",
						(unsigned long long)(nowP - prevP), (long long)slot->cachedPosMsAtomic.load(std::memory_order_relaxed));
					hxvlc_uwp_native::VideoLogLine(slot->logId, lbuf);
				}
			}
			return false;
		}
		if (!TryEnterCriticalSection(&slot->bufLock)) return false;
		bool copied = false;
		const int idx = slot->frontBuf;
		if (!slot->closing && slot->hasNewFrame && !slot->pixelBuf[idx].empty()) {
			size_t needed = slot->pixelBuf[idx].size();
			if ((size_t)outBytes->length >= needed) {
				uint8_t* dst = (uint8_t*)(outBytes->GetBase());
				const uint8_t* src = slot->pixelBuf[idx].data();
				if (slot->bufSwapRB[idx] != swapRB) {
					const uint64_t* src64 = (const uint64_t*)src;
					uint64_t* dst64 = (uint64_t*)dst;
					size_t qwords = needed >> 3;
					for (size_t i = 0; i < qwords; ++i) {
						uint64_t px64 = src64[i];
						dst64[i] = 0xFF000000FF000000ULL
							| (px64 & 0x0000FF000000FF00ULL)
							| ((px64 & 0x00FF000000FF0000ULL) >> 16)
							| ((px64 & 0x000000FF000000FFULL) << 16);
					}
					if ((needed & 4u) != 0) {
						const uint32_t* src32 = (const uint32_t*)src;
						uint32_t* dst32 = (uint32_t*)dst;
						size_t lastIdx = (needed >> 2) - 1;
						uint32_t px = src32[lastIdx];
						dst32[lastIdx] = 0xFF000000u
							| (px & 0x0000FF00u)
							| ((px & 0x00FF0000u) >> 16)
							| ((px & 0x000000FFu) << 16);
					}
				} else {
					memcpy(dst, src, needed);
				}
				slot->hasNewFrame = false;
				slot->hasNewFrameAtomic.store(false, std::memory_order_release);
				slot->lastPullTick.store(GetTickCount64(), std::memory_order_relaxed);
				slot->hbPullCount.fetch_add(1, std::memory_order_relaxed);
				copied = true;
			}
		}
		LeaveCriticalSection(&slot->bufLock);
		return copied;
	')
	public static function copyFrame(id:Int, outBytes:BytesData, swapRB:Bool):Bool
	{
		return false;
	}

	@:functionCode('
		auto slot = hxvlc_uwp_native::FindSlot(id);
		if (!slot) return 0;
		return (int)slot->cachedPosMsAtomic.load(std::memory_order_relaxed);
	')
	public static function getTimeMs(id:Int):Int
	{
		return 0;
	}

	@:functionCode('
		auto slot = hxvlc_uwp_native::FindSlot(id);
		if (!slot) return;
		if (ms < 0) ms = 0;
		EnterCriticalSection(&slot->cs);
		if (ms == 0 && slot->paused && slot->cachedPosMs <= 50 && !slot->hasPendingSeek) {
			slot->cachedPosMs = 0;
			slot->cachedPosMsAtomic.store(0, std::memory_order_relaxed);
			LeaveCriticalSection(&slot->cs);
			return;
		}
		slot->cachedPosMs = ms;
		slot->cachedPosMsAtomic.store(ms, std::memory_order_relaxed);
		slot->hasPendingSeek = true;
		if (!slot->closing && slot->isOpened) {
			slot->EnqueueCmdLocked(hxvlc_uwp_native::CMD_SEEK, (int64_t)ms, 0.0);
		}
		LeaveCriticalSection(&slot->cs);
	')
	public static function setTimeMs(id:Int, ms:Int):Void {}

	@:functionCode('
		auto slot = hxvlc_uwp_native::FindSlot(id);
		if (!slot) return 0;
		return (int)slot->durationMsAtomic.load(std::memory_order_relaxed);
	')
	public static function getLengthMs(id:Int):Int
	{
		return 0;
	}

	@:functionCode('
		auto slot = hxvlc_uwp_native::FindSlot(id);
		if (!slot) return 1.0;
		EnterCriticalSection(&slot->cs);
		double r = slot->rate;
		LeaveCriticalSection(&slot->cs);
		return r;
	')
	public static function getRate(id:Int):Float
	{
		return 1.0;
	}

	@:functionCode('
		auto slot = hxvlc_uwp_native::FindSlot(id);
		if (!slot) return;
		if (rate < 0.05) rate = 0.05;
		if (rate > 8.0) rate = 8.0;
		EnterCriticalSection(&slot->cs);
		if (std::fabs(slot->rate - rate) < 0.0005) {
			LeaveCriticalSection(&slot->cs);
			return;
		}
		slot->rate = rate;
		if (!slot->closing && slot->isOpened) {
			slot->EnqueueCmdLocked(hxvlc_uwp_native::CMD_RATE, 0, rate);
		}
		LeaveCriticalSection(&slot->cs);
	')
	public static function setRate(id:Int, rate:Float):Void {}

	@:functionCode('
		auto slot = hxvlc_uwp_native::FindSlot(id);
		if (!slot) return 1.0;
		EnterCriticalSection(&slot->cs);
		double v = slot->volume;
		LeaveCriticalSection(&slot->cs);
		return v;
	')
	public static function getVolume(id:Int):Float
	{
		return 1.0;
	}

	@:functionCode('
		auto slot = hxvlc_uwp_native::FindSlot(id);
		if (!slot) return;
		if (vol < 0.0) vol = 0.0;
		if (vol > 1.0) vol = 1.0;
		EnterCriticalSection(&slot->cs);
		if (std::fabs(slot->volume - vol) < 0.001) {
			LeaveCriticalSection(&slot->cs);
			return;
		}
		slot->volume = vol;
		if (!slot->closing && slot->isOpened) {
			slot->EnqueueCmdLocked(hxvlc_uwp_native::CMD_VOLUME, 0, vol);
		}
		LeaveCriticalSection(&slot->cs);
	')
	public static function setVolume(id:Int, vol:Float):Void {}

	@:functionCode('
		hxvlc_uwp_native::FlushVideoLogs(sync);
	')
	public static function flushLogs(sync:Bool = false):Void {}

	@:functionCode('
		hxvlc_uwp_native::SetVideoPerfLogEnabled(enabled);
	')
	public static function setDebugLogsEnabled(enabled:Bool):Void {}
}
#end
