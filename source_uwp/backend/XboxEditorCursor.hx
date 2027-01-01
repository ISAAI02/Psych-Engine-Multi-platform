package backend;

#if winrt
import flixel.FlxG;
import flixel.FlxState;
import flixel.input.FlxInput.FlxInputState;
import flixel.input.gamepad.FlxGamepadInputID;
import flixel.input.mouse.FlxMouseButton;
import openfl.display.Sprite;

/**
 * Virtual gamepad-driven mouse cursor for Psych Engine editors on Xbox UWP (#if winrt).
 *
 * Controls (matching ModsMenuState style):
 *   - Right Stick or Left Stick : Move cursor (RT = fast 1.8x, LT = fine 0.4x)
 *   - A                         : Left click / hold to drag
 *   - X                         : Right click / hold
 *   - Y                         : Middle click / hold
 *   - LB / RB                   : Mouse wheel up / down (tap or hold repeat)
 *
 * Automatically yields to a physical USB mouse when moved and hides outside editors
 * (or while playtesting inside EditorPlayState).
 */
@:access(flixel.input.mouse.FlxMouse)
@:access(flixel.input.mouse.FlxMouseButton)
class XboxEditorCursor
{
	static inline final BASE_SPEED:Float = 850.0;
	static inline final STICK_DEADZONE:Float = 0.15;
	static inline final WHEEL_REPEAT_DELAY:Float = 0.25;
	static inline final WHEEL_REPEAT_RATE:Float = 0.06;
	static inline final REAL_MOUSE_WAKE_PX:Float = 6.0;

	static var initialized:Bool = false;
	static var pointer:Sprite = null;
	static var cursorActive:Bool = false;
	static var wasInEditor:Bool = false;

	static var cursorX:Float = 640.0;
	static var cursorY:Float = 360.0;
	static var lastRealMouseX:Float = 0.0;
	static var lastRealMouseY:Float = 0.0;
	static var realMouseSeeded:Bool = false;

	static var prevLeftDown:Bool = false;
	static var prevRightDown:Bool = false;
	static var prevMiddleDown:Bool = false;

	static var wheelHoldTimer:Float = 0.0;
	static var wheelRepeatTimer:Float = 0.0;
	static var lastWheelDir:Int = 0;

	public static function init():Void
	{
		if (initialized)
			return;
		initialized = true;

		FlxG.signals.preUpdate.add(onPreUpdate);
		FlxG.signals.preStateSwitch.add(onPreStateSwitch);
	}

	static function ensurePointer():Void
	{
		if (pointer != null || FlxG.game == null)
			return;

		pointer = new Sprite();
		pointer.mouseEnabled = false;
		pointer.mouseChildren = false;
		pointer.graphics.lineStyle(2, 0x000000, 1.0);
		pointer.graphics.beginFill(0xFFFFFF, 1.0);
		pointer.graphics.drawCircle(0, 0, 14);
		pointer.graphics.endFill();
		pointer.alpha = 0.85;
		pointer.visible = false;
		FlxG.game.addChild(pointer);
	}

	static function isEditorState(state:FlxState):Bool
	{
		if (state == null)
			return false;

		if (state.subState != null && Std.isOfType(state.subState, states.editors.content.EditorPlayState))
			return false;

		return Std.isOfType(state, states.editors.ChartingState)
			|| Std.isOfType(state, states.editors.CharacterEditorState)
			|| Std.isOfType(state, states.editors.StageEditorState)
			|| Std.isOfType(state, states.editors.WeekEditorState)
			|| Std.isOfType(state, states.editors.MenuCharacterEditorState)
			|| Std.isOfType(state, states.editors.DialogueEditorState)
			|| Std.isOfType(state, states.editors.DialogueCharacterEditorState)
			|| Std.isOfType(state, states.editors.NoteSplashEditorState);
	}

	static function onPreStateSwitch():Void
	{
		releaseVirtualButtons();
		cursorActive = false;
		wasInEditor = false;
		wheelHoldTimer = 0.0;
		wheelRepeatTimer = 0.0;
		lastWheelDir = 0;
		if (pointer != null)
			pointer.visible = false;
	}

	static inline function applyButtonState(btn:FlxMouseButton, down:Bool, wasDown:Bool):Bool
	{
		if (btn == null)
			return false;

		if (down && !wasDown)
		{
			btn.last = FlxInputState.RELEASED;
			btn.current = FlxInputState.JUST_PRESSED;
			btn.justPressedPosition.set(FlxG.mouse.x, FlxG.mouse.y);
			btn.justPressedTimeInTicks = FlxG.game.ticks;
		}
		else if (down && wasDown)
		{
			btn.last = FlxInputState.PRESSED;
			btn.current = FlxInputState.PRESSED;
		}
		else if (!down && wasDown)
		{
			btn.last = FlxInputState.PRESSED;
			btn.current = FlxInputState.JUST_RELEASED;
		}
		return down;
	}

	static function releaseVirtualButtons():Void
	{
		if (FlxG.mouse == null)
		{
			prevLeftDown = false;
			prevRightDown = false;
			prevMiddleDown = false;
			return;
		}
		if (prevLeftDown)
			prevLeftDown = applyButtonState(FlxG.mouse._leftButton, false, true);
		#if FLX_MOUSE_ADVANCED
		if (prevRightDown)
			prevRightDown = applyButtonState(FlxG.mouse._rightButton, false, true);
		if (prevMiddleDown)
			prevMiddleDown = applyButtonState(FlxG.mouse._middleButton, false, true);
		#else
		prevRightDown = false;
		prevMiddleDown = false;
		#end
	}

	static function readBestStick():{x:Float, y:Float, moved:Bool}
	{
		var bestX:Float = 0.0;
		var bestY:Float = 0.0;
		var bestMagSq:Float = 0.0;
		var moved:Bool = false;

		for (gamepad in FlxG.gamepads.getActiveGamepads())
		{
			if (gamepad == null)
				continue;

			var rx:Float = gamepad.getXAxis(FlxGamepadInputID.RIGHT_ANALOG_STICK);
			var ry:Float = gamepad.getYAxis(FlxGamepadInputID.RIGHT_ANALOG_STICK);
			if (Math.abs(rx) < STICK_DEADZONE) rx = 0.0;
			if (Math.abs(ry) < STICK_DEADZONE) ry = 0.0;
			var rMagSq:Float = rx * rx + ry * ry;
			if (rMagSq > bestMagSq)
			{
				bestMagSq = rMagSq;
				bestX = rx;
				bestY = ry;
				moved = true;
			}

			var lx:Float = gamepad.getXAxis(FlxGamepadInputID.LEFT_ANALOG_STICK);
			var ly:Float = gamepad.getYAxis(FlxGamepadInputID.LEFT_ANALOG_STICK);
			if (Math.abs(lx) < STICK_DEADZONE) lx = 0.0;
			if (Math.abs(ly) < STICK_DEADZONE) ly = 0.0;
			var lMagSq:Float = lx * lx + ly * ly;
			if (lMagSq > bestMagSq)
			{
				bestMagSq = lMagSq;
				bestX = lx;
				bestY = ly;
				moved = true;
			}
		}

		return {x: bestX, y: bestY, moved: moved};
	}

	static function onPreUpdate():Void
	{
		if (FlxG.game == null || FlxG.mouse == null)
			return;

		final inEditor:Bool = isEditorState(FlxG.state);
		if (!inEditor)
		{
			if (wasInEditor || cursorActive)
				onPreStateSwitch();
			return;
		}

		ensurePointer();

		final realX:Float = FlxG.game.mouseX;
		final realY:Float = FlxG.game.mouseY;
		if (!realMouseSeeded)
		{
			lastRealMouseX = realX;
			lastRealMouseY = realY;
			realMouseSeeded = true;
		}

		final realMoved:Bool = (Math.abs(realX - lastRealMouseX) > REAL_MOUSE_WAKE_PX
			|| Math.abs(realY - lastRealMouseY) > REAL_MOUSE_WAKE_PX);
		if (realMoved)
		{
			lastRealMouseX = realX;
			lastRealMouseY = realY;
			if (cursorActive)
			{
				releaseVirtualButtons();
				cursorActive = false;
				if (pointer != null)
					pointer.visible = false;
				Controls.instance.controllerMode = false;
				FlxG.mouse.visible = true;
			}
		}

		final enteredEditor:Bool = !wasInEditor;
		wasInEditor = true;
		if (enteredEditor)
		{
			cursorX = FlxG.width * 0.5;
			cursorY = FlxG.height * 0.5;
			lastRealMouseX = realX;
			lastRealMouseY = realY;
			wheelHoldTimer = 0.0;
			wheelRepeatTimer = 0.0;
			lastWheelDir = 0;
			if (Controls.instance.controllerMode)
				cursorActive = true;
		}

		final stick = readBestStick();
		final aDown:Bool = FlxG.gamepads.anyPressed(FlxGamepadInputID.A);
		final xDown:Bool = FlxG.gamepads.anyPressed(FlxGamepadInputID.X);
		final yDown:Bool = FlxG.gamepads.anyPressed(FlxGamepadInputID.Y);
		final lbDown:Bool = FlxG.gamepads.anyPressed(FlxGamepadInputID.LEFT_SHOULDER);
		final rbDown:Bool = FlxG.gamepads.anyPressed(FlxGamepadInputID.RIGHT_SHOULDER);
		final rtDown:Bool = FlxG.gamepads.anyPressed(FlxGamepadInputID.RIGHT_TRIGGER);
		final ltDown:Bool = FlxG.gamepads.anyPressed(FlxGamepadInputID.LEFT_TRIGGER);

		if (stick.moved || aDown || xDown || yDown || lbDown || rbDown)
		{
			cursorActive = true;
			Controls.instance.controllerMode = true;
		}

		if (!cursorActive)
		{
			if (pointer != null)
				pointer.visible = false;
			return;
		}

		final elapsed:Float = FlxG.elapsed;
		var speedMult:Float = 1.0;
		if (rtDown) speedMult = 1.8;
		else if (ltDown) speedMult = 0.4;

		if (stick.moved)
		{
			cursorX += stick.x * BASE_SPEED * speedMult * elapsed;
			cursorY += stick.y * BASE_SPEED * speedMult * elapsed;
			if (cursorX < 0) cursorX = 0;
			else if (cursorX > FlxG.width) cursorX = FlxG.width;
			if (cursorY < 0) cursorY = 0;
			else if (cursorY > FlxG.height) cursorY = FlxG.height;
		}

		final scaleX:Float = (FlxG.scaleMode != null && FlxG.scaleMode.scale.x > 0) ? FlxG.scaleMode.scale.x : 1.0;
		final scaleY:Float = (FlxG.scaleMode != null && FlxG.scaleMode.scale.y > 0) ? FlxG.scaleMode.scale.y : 1.0;
		final gameScaleX:Float = (FlxG.game.scaleX > 0) ? FlxG.game.scaleX : 1.0;
		final gameScaleY:Float = (FlxG.game.scaleY > 0) ? FlxG.game.scaleY : 1.0;
		final rawX:Float = cursorX * (scaleX / gameScaleX);
		final rawY:Float = cursorY * (scaleY / gameScaleY);

		#if (flixel >= "5.9.0")
		FlxG.mouse.setRawPositionUnsafe(rawX, rawY);
		#else
		FlxG.mouse.setGlobalScreenPositionUnsafe(rawX, rawY);
		#end

		// Suppress the hardware/Flixel mouse graphic while the virtual cursor is active
		if (FlxG.mouse.visible)
			FlxG.mouse.visible = false;

		if (pointer != null)
		{
			pointer.visible = true;
			pointer.x = rawX;
			pointer.y = rawY;
			final held:Bool = (aDown || xDown || yDown);
			pointer.alpha = held ? 1.0 : 0.85;
			final ptrScale:Float = held ? 0.85 : 1.0;
			pointer.scaleX = ptrScale;
			pointer.scaleY = ptrScale;

			final topIdx:Int = FlxG.game.numChildren - 1;
			if (FlxG.game.getChildIndex(pointer) != topIdx)
				FlxG.game.setChildIndex(pointer, topIdx);
		}

		prevLeftDown = applyButtonState(FlxG.mouse._leftButton, aDown, prevLeftDown);
		#if FLX_MOUSE_ADVANCED
		prevRightDown = applyButtonState(FlxG.mouse._rightButton, xDown, prevRightDown);
		prevMiddleDown = applyButtonState(FlxG.mouse._middleButton, yDown, prevMiddleDown);
		#end

		// LB = wheel up (+1), RB = wheel down (-1) with tap + hold repeat
		final wheelDir:Int = (lbDown ? 1 : 0) + (rbDown ? -1 : 0);
		if (wheelDir != 0)
		{
			if (wheelDir != lastWheelDir)
			{
				lastWheelDir = wheelDir;
				wheelHoldTimer = 0.0;
				wheelRepeatTimer = 0.0;
				FlxG.mouse.wheel = wheelDir;
			}
			else
			{
				wheelHoldTimer += elapsed;
				if (wheelHoldTimer >= WHEEL_REPEAT_DELAY)
				{
					wheelRepeatTimer += elapsed;
					if (wheelRepeatTimer >= WHEEL_REPEAT_RATE)
					{
						wheelRepeatTimer -= WHEEL_REPEAT_RATE;
						FlxG.mouse.wheel = wheelDir;
					}
				}
			}
		}
		else
		{
			lastWheelDir = 0;
			wheelHoldTimer = 0.0;
			wheelRepeatTimer = 0.0;
		}
	}
}
#end
