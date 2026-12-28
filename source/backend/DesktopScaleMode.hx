package backend;

import flixel.system.scaleModes.RatioScaleMode;

/**
 * RatioScaleMode variant that aligns gameSize.x to a multiple of 10 so
 * scaleX = gameSize.x / 1280 has an exact power-of-two binary denominator (128).
 * This eliminates the 1px right-edge rounding/glScissor bleed where 1280x720
 * HUD sprites reveal camGame on the rightmost column at non-16:9 / DPI-scaled sizes.
 */
class DesktopScaleMode extends RatioScaleMode
{
	override function updateGameSize(Width:Int, Height:Int):Void
	{
		super.updateGameSize(Width, Height);

		var ratio:Float = FlxG.width / FlxG.height;
		var alignedW:Int = Std.int(gameSize.x);
		alignedW -= (alignedW % 10);
		if (alignedW > 0)
		{
			gameSize.x = alignedW;
			var alignedH:Int = Math.round(alignedW / ratio);
			alignedH -= (alignedH % 2);
			gameSize.y = Math.min(Height, alignedH);
		}
	}

	override function updateGamePosition():Void
	{
		super.updateGamePosition();
		FlxG.game.x = Math.floor(FlxG.game.x);
		FlxG.game.y = Math.floor(FlxG.game.y);
	}
}
