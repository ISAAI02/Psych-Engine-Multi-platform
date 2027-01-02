package backend;

#if winrt
import flixel.FlxG;
import flixel.tweens.FlxTween;
import flixel.util.FlxTimer;
import haxe.Timer;
import states.PlayState;

/**
 * Lightweight Xbox UWP per-phase profiler that writes one HXSTAT line every 2 seconds
 * to the existing async WINRT_FpsLogLine queue (<USB>:/xbox/xbox_fps_debug.log).
 * Zero per-frame allocations and zero disk I/O on the main thread.
 */
@:cppFileCode('extern "C" void WINRT_FpsLogLine(const char* msg);
extern "C" void WINRT_FpsLogFlush();
extern "C" void WINRT_FpsLogFlushSync();
extern "C" void WINRT_SetDebugLogsEnabled(int enabled);')
class XboxPerfProbe
{
	public static var enabled:Bool = false;
	static var _initialized:Bool = false;
	static var _winStart:Float = 0.0;
	static var _tUpd0:Float = 0.0;
	static var _tDrw0:Float = 0.0;
	static var _updSum:Float = 0.0;
	static var _updMax:Float = 0.0;
	static var _drwSum:Float = 0.0;
	static var _drwMax:Float = 0.0;
	static var _frames:Int = 0;

	@:functionCode('if (msg.c_str()) WINRT_FpsLogLine(msg.c_str());')
	static function logNative(msg:String):Void {}

	@:functionCode('WINRT_SetDebugLogsEnabled(on ? 1 : 0);')
	static function setNativeEnabled(on:Bool):Void {}

	@:functionCode('if (sync) WINRT_FpsLogFlushSync(); else WINRT_FpsLogFlush();')
	static function flushNative(sync:Bool):Void {}

	public static function flushLogs(sync:Bool = false):Void
	{
		if (!enabled) return;
		flushNative(sync);
	}

	public static function setEnabled(value:Bool):Void
	{
		enabled = value;
		_winStart = Timer.stamp();
		_tUpd0 = 0.0;
		_tDrw0 = 0.0;
		_updSum = 0.0;
		_updMax = 0.0;
		_drwSum = 0.0;
		_drwMax = 0.0;
		_frames = 0;
		setNativeEnabled(value);
		#if (VIDEOS_ALLOWED && hxvlc)
		hxvlc.uwp.UWPVideoBackend.setDebugLogsEnabled(value);
		#end
	}

	public static function init():Void
	{
		if (_initialized) return;
		_initialized = true;
		_winStart = Timer.stamp();
		FlxG.signals.preUpdate.add(onPreUpdate);
		FlxG.signals.postUpdate.add(onPostUpdate);
		FlxG.signals.preDraw.add(onPreDraw);
		FlxG.signals.postDraw.add(onPostDraw);
	}

	static function onPreUpdate():Void
	{
		if (!enabled) return;
		_tUpd0 = Timer.stamp();
	}

	static function onPostUpdate():Void
	{
		if (!enabled || _tUpd0 <= 0.0) return;
		final ms:Float = (Timer.stamp() - _tUpd0) * 1000.0;
		_tUpd0 = 0.0;
		if (ms >= 0.0 && ms < 60000.0)
		{
			_updSum += ms;
			if (ms > _updMax) _updMax = ms;
		}
	}

	static function onPreDraw():Void
	{
		if (!enabled) return;
		_tDrw0 = Timer.stamp();
	}

	static function onPostDraw():Void
	{
		if (!enabled) return;
		final now:Float = Timer.stamp();
		if (_tDrw0 > 0.0)
		{
			final ms:Float = (now - _tDrw0) * 1000.0;
			_tDrw0 = 0.0;
			if (ms >= 0.0 && ms < 60000.0)
			{
				_drwSum += ms;
				if (ms > _drwMax) _drwMax = ms;
			}
		}
		_frames++;

		if ((now - _winStart) < 2.0 || _frames <= 0) return;

		try
		{
			final avgUpd:Float = fmt2(_updSum / _frames);
			final maxUpd:Float = fmt2(_updMax);
			final avgDrw:Float = fmt2(_drwSum / _frames);
			final maxDrw:Float = fmt2(_drwMax);

			var gcU:Float = 0.0;
			var gcR:Float = 0.0;
			#if cpp
			gcU = fmt1(cpp.vm.Gc.memInfo64(cpp.vm.Gc.MEM_INFO_USAGE) / 1048576.0);
			gcR = fmt1(cpp.vm.Gc.memInfo64(cpp.vm.Gc.MEM_INFO_RESERVED) / 1048576.0);
			#end

			var twnCnt:Int = 0;
			if (FlxTween.globalManager != null)
				FlxTween.globalManager.forEach(function(_) twnCnt++);

			var tmrCnt:Int = 0;
			if (FlxTimer.globalManager != null)
				FlxTimer.globalManager.forEach(function(_) tmrCnt++);

			final sndCnt:Int = (FlxG.sound != null && FlxG.sound.list != null) ? FlxG.sound.list.length : -1;
			var gfxCnt:Int = 0;
			@:privateAccess
			if (FlxG.bitmap != null && FlxG.bitmap._cache != null)
			{
				for (_ in FlxG.bitmap._cache.keys()) gfxCnt++;
			}
			final stgCh:Int = (FlxG.stage != null) ? FlxG.stage.numChildren : -1;
			final gmCh:Int = (FlxG.game != null) ? FlxG.game.numChildren : -1;

			var stateName:String = 'null';
			if (FlxG.state != null)
			{
				final full:String = Type.getClassName(Type.getClass(FlxG.state));
				if (full != null)
				{
					final dot:Int = full.lastIndexOf('.');
					stateName = (dot >= 0) ? full.substr(dot + 1) : full;
				}
			}

			var extra:String = '';
			final ps:PlayState = PlayState.instance;
			if (ps != null)
			{
				final psM:Int = (ps.members != null) ? ps.members.length : -1;
				final notesN:Int = (ps.notes != null) ? ps.notes.length : -1;
				final unspN:Int = (ps.unspawnNotes != null) ? ps.unspawnNotes.length : -1;
				final comboN:Int = (ps.comboGroup != null && ps.comboGroup.members != null) ? ps.comboGroup.members.length : -1;
				final splN:Int = (ps.grpNoteSplashes != null) ? ps.grpNoteSplashes.length : -1;
				final evN:Int = (ps.eventNotes != null) ? ps.eventNotes.length : -1;
				var luaN:Int = 0;
				#if LUA_ALLOWED
				if (ps.luaArray != null) luaN = ps.luaArray.length;
				#end
				var hxN:Int = 0;
				#if HSCRIPT_ALLOWED
				if (ps.hscriptArray != null) hxN = ps.hscriptArray.length;
				#end
				var camF:Int = 0;
				if (ps.camGame != null && ps.camGame.filters != null) camF += ps.camGame.filters.length;
				if (ps.camHUD != null && ps.camHUD.filters != null) camF += ps.camHUD.filters.length;
				if (ps.camOther != null && ps.camOther.filters != null) camF += ps.camOther.filters.length;

				final hapOk:Int = mobile.backend.HapticUtil.areAllNoteControlsOnTriggersAndBumpers() ? 1 : 0;
				final hapMode:String = (backend.ClientPrefs.data != null) ? backend.ClientPrefs.data.hapticsMode : '?';
				final hapInt:Float = (backend.ClientPrefs.data != null) ? fmt2(backend.ClientPrefs.data.hapticsIntensity) : -1.0;
				final bL:String = fmtBinds('note_left');
				final bD:String = fmtBinds('note_down');
				final bU:String = fmtBinds('note_up');
				final bR:String = fmtBinds('note_right');
				extra = ' psM=$psM notes=$notesN unsp=$unspN combo=$comboN spl=$splN ev=$evN lua=$luaN hx=$hxN camF=$camF hap=$hapOk/$hapMode/$hapInt[$bL;$bD;$bU;$bR]';
			}

			#if funkin_modchart
			final fm = modchart.Manager.instance;
			if (fm != null && fm.stats != null)
			{
				final s = fm.stats;
				final pfN:Int = (fm.playfields != null) ? fm.playfields.length : 0;
				extra += ' fmMs=${fmt2(s.emitTimeMs)} fmCmd=${s.drawCommands} fmV=${s.vertexCount} fmPf=$pfN';
			}
			#end

			logNative('HXSTAT st=$stateName f=$_frames hxUpd=$avgUpd/$maxUpd hxDrw=$avgDrw/$maxDrw gc=$gcU/${gcR}MB twn=$twnCnt tmr=$tmrCnt snd=$sndCnt gfx=$gfxCnt stg=$stgCh gm=$gmCh$extra');
		}
		catch (_:Dynamic) {}

		_winStart = now;
		_updSum = 0.0;
		_updMax = 0.0;
		_drwSum = 0.0;
		_drwMax = 0.0;
		_frames = 0;
	}

	static inline function fmt1(v:Float):Float
		return Math.round(v * 10.0) / 10.0;

	static inline function fmt2(v:Float):Float
		return Math.round(v * 100.0) / 100.0;

	static function fmtBinds(key:String):String
	{
		final m = backend.ClientPrefs.gamepadBinds;
		if (m == null) return '';
		final arr = m.get(key);
		if (arr == null || arr.length == 0) return '';
		var out:String = '';
		for (i in 0...arr.length)
		{
			if (i > 0) out += ',';
			out += Std.string(arr[i]);
		}
		return out;
	}
}
#end
