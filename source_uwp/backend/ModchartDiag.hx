package backend;

#if (winrt && funkin_modchart)
import flixel.FlxG;
import flixel.graphics.tile.FlxDrawBaseItem;
import flixel.graphics.tile.FlxDrawBaseItem.FlxDrawItemType;
import flixel.graphics.tile.FlxDrawTrianglesItem;
import lime.graphics.opengl.GL;
import modchart.Manager;
import modchart.backend.graphics.CtxRenderer;
import states.PlayState;

@:cppFileCode('
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <Windows.h>
#include <fileapifromapp.h>
#include <string>
#include <string.h>

namespace fm_uwp_diag {

static std::wstring g_diagPath;
static bool g_diagResolved = false;

static std::wstring ResolveDiagPath() {
	if (g_diagResolved && !g_diagPath.empty()) return g_diagPath;
	g_diagResolved = true;

	const wchar_t driveOrder[] = L"DEFGHIJKMNOPQRSUVWYZ";
	for (size_t i = 0; driveOrder[i] != 0; ++i) {
		std::wstring xboxDir = std::wstring(1, driveOrder[i]) + L":\\\\xbox";
		WIN32_FILE_ATTRIBUTE_DATA fad = {};
		if (GetFileAttributesExFromAppW(xboxDir.c_str(), GetFileExInfoStandard, &fad)
			&& (fad.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
			g_diagPath = xboxDir + L"\\\\modchart_debug.log";
			return g_diagPath;
		}
		if (GetFileAttributesExW(xboxDir.c_str(), GetFileExInfoStandard, &fad)
			&& (fad.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
			g_diagPath = xboxDir + L"\\\\modchart_debug.log";
			return g_diagPath;
		}
	}

	try {
		auto localFolder = Windows::Storage::ApplicationData::Current->LocalFolder;
		if (localFolder != nullptr && localFolder->Path != nullptr) {
			std::wstring lp = localFolder->Path->Data();
			while (lp.size() > 3 && lp.back() == L\'\\\\\') lp.pop_back();
			g_diagPath = lp + L"\\\\modchart_debug.log";
			return g_diagPath;
		}
	} catch (...) {}
	return L"";
}

static void WriteText(const char* text, bool append) {
	if (!text) return;
	std::wstring path = ResolveDiagPath();
	if (path.empty()) return;

	CREATEFILE2_EXTENDED_PARAMETERS ext = {};
	ext.dwSize = sizeof(ext);
	ext.dwFileAttributes = FILE_ATTRIBUTE_NORMAL;
	ext.dwFileFlags = FILE_FLAG_SEQUENTIAL_SCAN;
	HANDLE h = CreateFile2FromAppW(path.c_str(), GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, append ? OPEN_ALWAYS : CREATE_ALWAYS, &ext);
	if (h == INVALID_HANDLE_VALUE) return;

	if (append) {
		LARGE_INTEGER zero = {};
		SetFilePointerEx(h, zero, nullptr, FILE_END);
	}
	DWORD len = (DWORD)strlen(text);
	DWORD written = 0;
	if (len > 0) WriteFile(h, text, len, &written, nullptr);
	CloseHandle(h);
}

}
')
class ModchartDiag
{
	static inline final MAX_LINES:Int = 220;
	static var _attached:Bool = false;
	static var _headerWritten:Bool = false;
	static var _lines:Int = 0;
	static var _errCount:Int = 0;
	static var _postHitFrames:Int = 0;
	static var _sawCombo:Bool = false;
	static var _framesWithMgr:Int = 0;
	static var _lastErr:Int = 0;
	static var _lastSummary:String = '';
	static var _buf:StringBuf = new StringBuf();
	static var _bufLines:Int = 0;

	public static function attach():Void
	{
		if (_attached) return;
		_attached = true;
		_headerWritten = false;
		_lines = 0;
		_errCount = 0;
		_postHitFrames = 0;
		_sawCombo = false;
		_framesWithMgr = 0;
		_lastErr = 0;
		_lastSummary = '';
		_buf = new StringBuf();
		_bufLines = 0;

		FlxG.signals.preDraw.add(onPreDraw);
		FlxG.signals.postDraw.add(onPostDraw);
	}

	public static function detach():Void
	{
		if (!_attached) return;
		_attached = false;
		FlxG.signals.preDraw.remove(onPreDraw);
		FlxG.signals.postDraw.remove(onPostDraw);
		flush(true);
	}

	static function onPreDraw():Void
	{
		if (Manager.instance == null || _lines >= MAX_LINES) return;
		try {
			// Captures GL errors raised by the previous frame's OpenGLRenderer pass
			_lastErr = GL.getError();
			if (_lastErr != 0 && _errCount < 60) {
				_errCount++;
				pushLine('GL_ERR=0x' + StringTools.hex(_lastErr, 4) + ' frame=' + _framesWithMgr + ' prev=' + _lastSummary, true);
			}
		} catch (_:Dynamic) {}
	}

	static function onPostDraw():Void
	{
		var mgr = Manager.instance;
		var ps = PlayState.instance;
		if (mgr == null || ps == null || ps.camHUD == null || _lines >= MAX_LINES) return;

		if (!_headerWritten) {
			_headerWritten = true;
			var glInfo = '';
			try {
				glInfo = ' vendor=' + Std.string(GL.getString(GL.VENDOR))
					+ ' renderer=' + Std.string(GL.getString(GL.RENDERER))
					+ ' version=' + Std.string(GL.getString(GL.VERSION));
			} catch (_:Dynamic) {}
			var hdr = '=== ModchartDiag song=' + (PlayState.SONG != null ? PlayState.SONG.song : '?')
				+ ' FMO_BUILD=' + CtxRenderer.FM_BUILD_TAG
				+ ' camHUD=' + ps.camHUD.width + 'x' + ps.camHUD.height
				+ glInfo;
			pushRaw(hdr + '\r\n', false);
			_lines++;
		}

		_framesWithMgr++;
		if (ps.combo > 0 && !_sawCombo) _sawCombo = true;

		var st = mgr.stats;
		var summary = describeHUDStack(ps, st.activeArrows, st.activeHolds, st.drawCommands);
		_lastSummary = summary;

		var shouldLog = (_framesWithMgr <= 6)
			|| (_sawCombo && _postHitFrames < 18)
			|| (st.activeArrows == 0 && ps.strumLineNotes != null && ps.strumLineNotes.length > 0 && _framesWithMgr % 15 == 0)
			|| (_lastErr != 0);

		if (_sawCombo && _postHitFrames < 18) _postHitFrames++;

		if (shouldLog) {
			pushLine('f=' + _framesWithMgr
				+ ' step=' + @:privateAccess ps.curStep
				+ ' beat=' + Math.round(@:privateAccess ps.curDecBeat * 100) / 100
				+ ' combo=' + ps.combo
				+ ' err=0x' + StringTools.hex(_lastErr, 4)
				+ ' ' + summary, _lastErr != 0 || _bufLines >= 16);
		}
	}

	static function describeHUDStack(ps:PlayState, activeArrows:Int, activeHolds:Int, drawCmds:Int):String
	{
		var triBatches = 0;
		var tileBatches = 0;
		var triDesc = new StringBuf();

		@:privateAccess {
			var curr:FlxDrawBaseItem<Dynamic> = ps.camHUD._headOfDrawStack;
			while (curr != null) {
				if (curr.type == FlxDrawItemType.TRIANGLES) {
					var ti:FlxDrawTrianglesItem = cast curr;
					triBatches++;
					if (triBatches <= 10) {
						var sh:Dynamic = ti.shader != null ? ti.shader : (ti.graphics != null ? ti.graphics.shader : null);
						var shName = sh != null ? Type.getClassName(Type.getClass(sh)) : 'null';
						if (shName != null) {
							var dot = shName.lastIndexOf('.');
							if (dot >= 0) shName = shName.substr(dot + 1);
						}
						var cmLen = ti.colorMultipliers != null ? ti.colorMultipliers.length : -1;
						var coLen = ti.colorOffsets != null ? ti.colorOffsets.length : -1;
						var aLen = ti.alphas != null ? ti.alphas.length : -1;
						triDesc.add('[' + (ti.colored ? 'C' : 'u') + (ti.hasColorOffsets ? 'O' : '_')
							+ ' i=' + (ti.indices != null ? ti.indices.length : -1)
							+ ' v=' + (ti.vertices != null ? ti.vertices.length : -1)
							+ ' uvt=' + (ti.uvtData != null ? ti.uvtData.length : -1)
							+ ' a=' + aLen
							+ ' cm=' + cmLen
							+ ' co=' + coLen
							+ ' s=' + shName + ']');
					}
				} else {
					tileBatches++;
				}
				curr = curr.next;
			}
		}

		return 'cmds=' + drawCmds + ' arr=' + activeArrows + ' hld=' + activeHolds
			+ ' tiles=' + tileBatches + ' tris=' + triBatches + ' ' + triDesc.toString();
	}

	static function pushLine(msg:String, flushNow:Bool):Void
	{
		if (_lines >= MAX_LINES) return;
		_lines++;
		_buf.add(msg);
		_buf.add('\r\n');
		_bufLines++;
		if (flushNow || _bufLines >= 20 || _lines >= MAX_LINES) {
			flush(true);
		}
	}

	static function flush(append:Bool):Void
	{
		if (_bufLines <= 0) return;
		var txt = _buf.toString();
		_buf = new StringBuf();
		_bufLines = 0;
		pushRaw(txt, append);
	}

	static function pushRaw(txt:String, append:Bool):Void
	{
		try {
			untyped __cpp__('fm_uwp_diag::WriteText({0}.utf8_str(), {1})', txt, append);
		} catch (_:Dynamic) {}
	}
}
#end
