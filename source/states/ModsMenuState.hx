package states;

import backend.WeekData;
import backend.Mods;

import flixel.FlxBasic;
import flixel.graphics.FlxGraphic;
import flash.geom.Rectangle;
import haxe.Json;

import flixel.util.FlxSpriteUtil;
#if winrt
import flixel.addons.display.shapes.FlxShapeCircle;
#end
import objects.AttachedSprite;
import options.ModSettingsSubState;

import openfl.display.BitmapData;
import lime.utils.Assets;

class ModsMenuState extends MusicBeatState
{
	var bg:FlxSprite;
	var icon:FlxSprite;
	var modName:Alphabet;
	var modDesc:FlxText;
	var modRestartText:FlxText;
	#if winrt
	var modStorageTxt:FlxText;
	#end
	var modsList:ModsList = null;

	var bgList:FlxSprite;
	var buttonReload:MenuButton;
	//var buttonModFolder:MenuButton;
	var buttonEnableAll:MenuButton;
	var buttonDisableAll:MenuButton;
	var buttons:Array<MenuButton> = [];
	var settingsButton:MenuButton;

	var bgTitle:FlxSprite;
	var bgDescription:FlxSprite;
	var bgButtons:FlxSprite;

	var modsGroup:FlxTypedGroup<ModItem>;
	var curSelectedMod:Int = 0;
	
	var hoveringOnMods:Bool = true;
	var curSelectedButton:Int = 0; ///-1 = Enable/Disable All, -2 = Reload
	var modNameInitialY:Float = 0;

	var noModsSine:Float = 0;
	var noModsTxt:FlxText;

	var _lastControllerMode:Bool = false;
	#if winrt
	var controllerPointer:FlxShapeCircle;
	var cursorActive:Bool = false;
	var cursorHoldingMod:Bool = false;
	var cursorPressPos:FlxPoint = new FlxPoint();
	var ftpBannerBg:FlxSprite;
	var ftpBannerTxt:FlxText;
	var ftpStatusTimer:Float = 0;
	var ftpFlashTimer:Float = 0;
	var ftpFlashMsg:String = '';
	var ftpLastShownStr:String = '';
	#end
	var startMod:String = null;
	public function new(startMod:String = null)
	{
		this.startMod = startMod;
		super();
	}
	override function create()
	{
		#if winrt
		StorageUtil.ensureUSBModsReadyBlocking();
		var daButton:String = "B";
		#else
		var daButton:String = "BACKSPACE";

		if (controls.mobileC)
			daButton = 'B';
		#end
		Paths.clearStoredMemory();
		Paths.clearUnusedMemory();
		persistentUpdate = false;

		#if !winrt
		Mods.updatedOnState = false;
		#end
		modsList = Mods.parseList();
		Mods.loadTopMod();

		#if DISCORD_ALLOWED
		// Updating Discord Rich Presence
		DiscordClient.changePresence("In the Menus", null);
		#end

		bg = new FlxSprite().loadGraphic(Paths.image('menuDesat'));
		bg.color = 0xFF665AFF;
		bg.antialiasing = ClientPrefs.data.antialiasing;
		add(bg);
		bg.screenCenter();

		bgList = FlxSpriteUtil.drawRoundRect(new FlxSprite(40, 40).makeGraphic(340, 440, FlxColor.TRANSPARENT), 0, 0, 340, 440, 15, 15, FlxColor.BLACK);
		bgList.alpha = 0.6;

		modsGroup = new FlxTypedGroup<ModItem>();

		for (i => mod in modsList.all)
		{
			if(startMod == mod) curSelectedMod = i;

			var modItem:ModItem = new ModItem(mod #if winrt , modsList.disabled.contains(mod) #end);
			if(modsList.disabled.contains(mod))
			{
				modItem.icon.color = 0xFFFF6666;
				modItem.text.color = FlxColor.GRAY;
			}
			modsGroup.add(modItem);
		}

		var mod:ModItem = modsGroup.members[curSelectedMod];
		if(mod != null) bg.color = mod.bgColor;

		//
		var buttonX = bgList.x;
		var buttonWidth = Std.int(bgList.width);
		var buttonHeight = 80;
		var daY = 20;

		buttonReload = new MenuButton(buttonX, bgList.y + bgList.height + daY, buttonWidth, buttonHeight, Language.getPhrase('reload_button', 'RELOAD'), reload);
		add(buttonReload);
		
		var myY = buttonReload.y + buttonReload.bg.height + 20;
		/*buttonModFolder = new MenuButton(buttonX, myY, buttonWidth, buttonHeight, "MODS FOLDER", function() {
			var modFolder = Paths.mods();
			if(!FileSystem.exists(modFolder))
			{
				trace('created missing folder');
				FileSystem.createDirectory(modFolder);
			}
			CoolUtil.openFolder(modFolder);
		});
		add(buttonModFolder);*/

		buttonEnableAll = new MenuButton(buttonX, myY, buttonWidth, buttonHeight, Language.getPhrase('enable_all_button', 'ENABLE ALL'), function() {
			if (toggleAllCooldown) return;
			toggleAllCooldown = true;
			buttonEnableAll.ignoreCheck = false;
			for (mod in modsGroup.members)
			{
				if(modsList.disabled.contains(mod.folder))
				{
					modsList.disabled.remove(mod.folder);
					modsList.enabled.push(mod.folder);
					mod.icon.color = FlxColor.WHITE;
					mod.text.color = FlxColor.WHITE;
					if (mod.mustRestart) waitingToRestart = true;
				}
			}
			updateModDisplayData();
			checkToggleButtons();
			FlxG.sound.play(Paths.sound('scrollMenu'), 0.6);
		});
		buttonEnableAll.bg.color = FlxColor.GREEN;
		buttonEnableAll.focusChangeCallback = function(focus:Bool) if(!focus) buttonEnableAll.bg.color = FlxColor.GREEN;
		add(buttonEnableAll);

		buttonDisableAll = new MenuButton(buttonX, myY, buttonWidth, buttonHeight, Language.getPhrase('disable_all_button', 'DISABLE ALL'), function() {
			if (toggleAllCooldown) return;
			toggleAllCooldown = true;
			buttonDisableAll.ignoreCheck = false;
			for (mod in modsGroup.members)
			{
				if(modsList.enabled.contains(mod.folder))
				{
					modsList.enabled.remove(mod.folder);
					modsList.disabled.push(mod.folder);
					mod.icon.color = 0xFFFF6666;
					mod.text.color = FlxColor.GRAY;
					if (mod.mustRestart) waitingToRestart = true;
				}
			}
			updateModDisplayData();
			checkToggleButtons();
			FlxG.sound.play(Paths.sound('scrollMenu'), 0.6);
		});
		buttonDisableAll.bg.color = 0xFFFF6666;
		buttonDisableAll.focusChangeCallback = function(focus:Bool) if(!focus) buttonDisableAll.bg.color = 0xFFFF6666;
		add(buttonDisableAll);
		checkToggleButtons();

		if(modsList.all.length < 1)
		{
			buttonDisableAll.visible = buttonDisableAll.enabled = false;
			buttonEnableAll.visible = true;

			var myX = bgList.x + bgList.width + 20;
			#if winrt
			var emptyModsMessage:String = "NO SE ENCONTRARON MODS EN USB\nCREA LA CARPETA \"xbox/mods\" EN TU USB,\nMETE AHI LAS CARPETAS DE TUS MODS\n(PULSA Y PARA RECARGAR O B PARA SALIR)";
			noModsTxt = new FlxText(myX, 0, FlxG.width - myX - 20, emptyModsMessage, 32);
			#else
			noModsTxt = new FlxText(myX, 0, FlxG.width - myX - 20, Language.getPhrase('no_mods_installed', "NO MODS INSTALLED\nPRESS {1} TO EXIT OR INSTALL A MOD", [daButton]), 48);
			if(FlxG.random.bool(0.1)) noModsTxt.text += '\nBITCH.'; //meanie
			#end
			noModsTxt.setFormat(Paths.font("vcr.ttf"), #if winrt 28 #else 32 #end, FlxColor.WHITE, CENTER, FlxTextBorderStyle.OUTLINE, FlxColor.BLACK);
			noModsTxt.borderSize = 2;
			add(noModsTxt);
			noModsTxt.screenCenter(Y);

			var txt = new FlxText(bgList.x + 15, bgList.y + 15, bgList.width - 30, Language.getPhrase('no_mods_found', "No Mods found."), 16);
			txt.setFormat(Paths.font("vcr.ttf"), 16, FlxColor.WHITE);
			add(txt);

			FlxG.autoPause = false;
			changeSelectedMod();
			addTouchPad('NONE', 'B');
			#if winrt
			initControllerPointer();
			#end
			return super.create();
		}
		//

		bgTitle = FlxSpriteUtil.drawRoundRectComplex(new FlxSprite(bgList.x + bgList.width + 20, 40).makeGraphic(840, 180, FlxColor.TRANSPARENT), 0, 0, 840, 180, 15, 15, 0, 0, FlxColor.BLACK);
		bgTitle.alpha = 0.6;
		add(bgTitle);

		icon = new FlxSprite(bgTitle.x + 15, bgTitle.y + 15);
		add(icon);

		modNameInitialY = icon.y + 80;
		modName = new Alphabet(icon.x + 165, modNameInitialY, "", true);
		modName.scaleY = 0.8;
		add(modName);

		bgDescription = FlxSpriteUtil.drawRoundRectComplex(new FlxSprite(bgTitle.x, bgTitle.y + 200).makeGraphic(840, 450, FlxColor.TRANSPARENT), 0, 0, 840, 450, 0, 0, 15, 15, FlxColor.BLACK);
		bgDescription.alpha = 0.6;
		add(bgDescription);
		
		modDesc = new FlxText(bgDescription.x + 15, bgDescription.y + 15, bgDescription.width - 30, "", 24);
		modDesc.setFormat(Paths.font("vcr.ttf"), 24, FlxColor.WHITE, LEFT);
		add(modDesc);

		var myHeight = 100;
		modRestartText = new FlxText(bgDescription.x + 15, bgDescription.y + bgDescription.height - myHeight - 25, bgDescription.width - 30, Language.getPhrase('mod_restart', '* Moving or Toggling On/Off this Mod will restart the game.'), 16);
		modRestartText.setFormat(Paths.font("vcr.ttf"), 16, FlxColor.WHITE, RIGHT);
		add(modRestartText);

		#if winrt
		modStorageTxt = new FlxText(bgDescription.x + 15, modRestartText.y - 22, bgDescription.width - 30, "", 16);
		modStorageTxt.setFormat(Paths.font("vcr.ttf"), 16, 0xFF9EE6FF, RIGHT);
		add(modStorageTxt);
		#end

		bgButtons = FlxSpriteUtil.drawRoundRectComplex(new FlxSprite(bgDescription.x, bgDescription.y + bgDescription.height - myHeight).makeGraphic(840, myHeight, FlxColor.TRANSPARENT), 0, 0, 840, myHeight, 0, 0, 15, 15, FlxColor.WHITE);
		bgButtons.color = FlxColor.BLACK;
		bgButtons.alpha = 0.2;
		add(bgButtons);

		var buttonsX = bgButtons.x + 320;
		var buttonsY = bgButtons.y + 10;

		var button = new MenuButton(buttonsX, buttonsY, 80, 80, Paths.image('modsMenuButtons'), function() moveModToPosition(0), 54, 54); //Move to the top
		button.icon.animation.add('icon', [0]);
		button.icon.animation.play('icon', true);
		add(button);
		buttons.push(button);
		
		var button = new MenuButton(buttonsX + 100, buttonsY, 80, 80, Paths.image('modsMenuButtons'), function() moveModToPosition(curSelectedMod - 1), 54, 54); //Move up
		button.icon.animation.add('icon', [1]);
		button.icon.animation.play('icon', true);
		add(button);
		buttons.push(button);
		
		var button = new MenuButton(buttonsX + 200, buttonsY, 80, 80, Paths.image('modsMenuButtons'), function() moveModToPosition(curSelectedMod + 1), 54, 54); //Move down
		button.icon.animation.add('icon', [2]);
		button.icon.animation.play('icon', true);
		add(button);
		buttons.push(button);
		
		if(modsList.all.length < 2)
		{
			for (button in buttons)
				button.enabled = false;
		}

		settingsButton = new MenuButton(buttonsX + 300, buttonsY, 80, 80, Paths.image('modsMenuButtons'), function() //Settings
		{
			var curMod:ModItem = modsGroup.members[curSelectedMod];
			if(curMod != null && curMod.settings != null && curMod.settings.length > 0)
			{
				openSubState(new ModSettingsSubState(curMod.settings, curMod.folder, curMod.name));
			}
		}, 54, 54);

		settingsButton.icon.animation.add('icon', [3]);
		settingsButton.icon.animation.play('icon', true);
		add(settingsButton);
		buttons.push(settingsButton);

		if(modsGroup.members[curSelectedMod].settings == null || modsGroup.members[curSelectedMod].settings.length < 1)
			settingsButton.enabled = false;

		var button = new MenuButton(buttonsX + 400, buttonsY, 80, 80, Paths.image('modsMenuButtons'), function() //On/Off
		{
			var curMod:ModItem = modsGroup.members[curSelectedMod];
			var mod:String = curMod.folder;
			if(!modsList.disabled.contains(mod)) //Enable
			{
				modsList.enabled.remove(mod);
				modsList.disabled.push(mod);
			}
			else //Disable
			{
				modsList.disabled.remove(mod);
				modsList.enabled.push(mod);
				#if winrt
				if (StorageUtil.isDirectUsbMode() && StorageUtil.isModDeferred(mod))
				{
					StorageUtil.scanActivatedModsDirectBlocking([mod]);
					curMod.loadSettings();
				}
				#end
			}
			curMod.icon.color = modsList.disabled.contains(mod) ? 0xFFFF6666 : FlxColor.WHITE;
			curMod.text.color = modsList.disabled.contains(mod) ? FlxColor.GRAY : FlxColor.WHITE;

			if(curMod.mustRestart) waitingToRestart = true;
			updateModDisplayData();
			checkToggleButtons();
			FlxG.sound.play(Paths.sound('scrollMenu'), 0.6);
		}, 54, 54);
		button.icon.animation.add('icon', [4]);
		button.icon.animation.play('icon', true);
		add(button);
		buttons.push(button);
		button.focusChangeCallback = function(focus:Bool) {
			if(!focus)
				button.bg.color = modsList.enabled.contains(modsGroup.members[curSelectedMod].folder) ? FlxColor.GREEN : 0xFFFF6666;
		};

		if(modsList.all.length < 1)
		{
			for (btn in buttons) btn.enabled = false;
			button.focusChangeCallback = null;
		}
		
		add(bgList);
		add(modsGroup);
		_lastControllerMode = controls.controllerMode;

		changeSelectedMod();

		#if (mobile || winrt)
		var bottomBG = new FlxSprite(0, FlxG.height - 26).makeGraphic(FlxG.width, 26, 0xFF000000);
		bottomBG.alpha = 0.6;
		add(bottomBG);

		var bottomText = new FlxText(bottomBG.x, bottomBG.y + 4, FlxG.width, #if winrt "B: Salir  |  Y: Recargar USB  |  X: FTP ON/OFF" #else Language.getPhrase('mods_leave', "Press {1} To Leave", [daButton]) #end, 16);
		bottomText.setFormat(Paths.font("vcr.ttf"), 16, FlxColor.WHITE, CENTER);
		bottomText.scrollFactor.set();
		add(bottomText);

		#if winrt
		ftpBannerBg = new FlxSprite(0, bottomBG.y - 28).makeGraphic(FlxG.width, 28, FlxColor.WHITE);
		ftpBannerBg.color = 0xFF0D2B1D;
		ftpBannerBg.alpha = 0.82;
		ftpBannerBg.scrollFactor.set();
		ftpBannerBg.visible = false;
		add(ftpBannerBg);

		ftpBannerTxt = new FlxText(16, ftpBannerBg.y + 5, FlxG.width - 32, '', 15);
		ftpBannerTxt.setFormat(Paths.font("vcr.ttf"), 15, FlxColor.WHITE, CENTER, FlxTextBorderStyle.OUTLINE, FlxColor.BLACK);
		ftpBannerTxt.borderSize = 1;
		ftpBannerTxt.scrollFactor.set();
		ftpBannerTxt.visible = false;
		add(ftpBannerTxt);
		refreshFtpBanner(true);
		#end
		#end

		#if mobile
		addTouchPad('UP_DOWN', 'B');
		touchPad.y -= 225; // so that you can press the buttons.
		if (controls.mobileC)
			touchPad.alpha = 0.3;
		#end
		#if winrt
		initControllerPointer();
		#end
		super.create();
	}

	#if winrt
	function initControllerPointer()
	{
		if (controllerPointer != null)
			return;
		controllerPointer = new FlxShapeCircle(0, 0, 14, {thickness: 2, color: FlxColor.BLACK}, FlxColor.WHITE);
		controllerPointer.offset.set(14, 14);
		controllerPointer.screenCenter();
		controllerPointer.alpha = 0.85;
		controllerPointer.visible = false;
		add(controllerPointer);
	}

	inline function pointerOverlapsObj(x:Float, y:Float, spr:FlxSpriteGroup):Bool
	{
		return (spr != null && spr.visible && spr.active && x >= spr.x && x <= spr.x + spr.width && y >= spr.y && y <= spr.y + spr.height);
	}

	inline function pointerOverlapsButton(x:Float, y:Float, btn:MenuButton):Bool
	{
		return (btn != null && btn.visible && btn.enabled && x >= btn.bg.x && x <= btn.bg.x + btn.bg.width && y >= btn.bg.y && y <= btn.bg.y + btn.bg.height);
	}

	function hideControllerCursor()
	{
		cursorActive = false;
		if (cursorHoldingMod)
		{
			cursorHoldingMod = false;
			holdingMod = false;
			holdingElapsed = 0;
			updateItemPositions();
		}
		if (controllerPointer != null)
			controllerPointer.visible = false;
	}

	function refreshFtpBanner(force:Bool = false)
	{
		if (ftpBannerBg == null || ftpBannerTxt == null)
			return;

		var running:Bool = backend.XboxFtpServer.isRunning();
		var msg:String = '';
		var bgCol:FlxColor = 0xFF0D2B1D;
		var show:Bool = false;

		if (running)
		{
			show = true;
			var url:String = backend.XboxFtpServer.getUrl();
			var label:String = backend.XboxFtpServer.getRootLabel();
			var clients:Int = backend.XboxFtpServer.getActiveClients();
			var changes:Int = backend.XboxFtpServer.getChangeCount();
			msg = 'FTP ON: $url  [$label]  |  Clientes: $clients  |  Cambios: $changes'
				+ (changes > 0 ? ' (pulsa Y para recargar)' : '  |  [X] Apagar');
			bgCol = (changes > 0) ? 0xFF3B2A00 : 0xFF0D2B1D;
		}
		else if (ftpFlashTimer > 0 && ftpFlashMsg.length > 0)
		{
			show = true;
			msg = ftpFlashMsg;
			bgCol = ftpFlashMsg.startsWith('FTP ERROR') ? 0xFF4D1212 : 0xFF222222;
		}

		ftpBannerBg.visible = show;
		ftpBannerTxt.visible = show;
		if (show)
		{
			ftpBannerBg.color = bgCol;
			if (force || msg != ftpLastShownStr)
			{
				ftpLastShownStr = msg;
				ftpBannerTxt.text = msg;
			}
		}
		else
		{
			ftpLastShownStr = '';
		}
	}

	override function destroy()
	{
		cursorPressPos.put();
		super.destroy();
	}
	#end
	
	var nextAttempt:Float = 1;
	var holdingMod:Bool = false;
	var mouseOffsets:FlxPoint = new FlxPoint();
	var holdingElapsed:Float = 0;
	var gottaClickAgain:Bool = false;

	var holdTime:Float = 0;
	var exiting:Bool = false;
	var toggleAllCooldown:Bool = false;
	override function update(elapsed:Float)
	{
		toggleAllCooldown = false;
		#if winrt
		if (ftpFlashTimer > 0)
		{
			ftpFlashTimer -= elapsed;
			if (ftpFlashTimer <= 0)
			{
				ftpFlashTimer = 0;
				ftpFlashMsg = '';
				refreshFtpBanner(true);
			}
		}
		ftpStatusTimer += elapsed;
		if (ftpStatusTimer >= 0.25)
		{
			ftpStatusTimer = 0;
			refreshFtpBanner(false);
		}
		if (!exiting && FlxG.gamepads.anyJustPressed(X))
		{
			var nowOn:Bool = backend.XboxFtpServer.toggle();
			if (nowOn)
			{
				ftpFlashMsg = '';
				ftpFlashTimer = 0;
				FlxG.sound.play(Paths.sound('confirmMenu'), 0.6);
			}
			else
			{
				var err:String = backend.XboxFtpServer.getLastError();
				ftpFlashMsg = (err != null && err.length > 0) ? ('FTP ERROR: ' + err) : 'FTP APAGADO';
				ftpFlashTimer = 3.0;
				FlxG.sound.play(Paths.sound('cancelMenu'), 0.6);
			}
			refreshFtpBanner(true);
		}
		if (!exiting && FlxG.gamepads.anyJustPressed(Y))
		{
			exiting = true;
			backend.XboxFtpServer.clearChangeCount();
			saveTxt();
			FlxG.sound.play(Paths.sound('scrollMenu'), 0.6);
			MusicBeatState.switchState(new states.XboxModsPreloadState(true));
			return;
		}
		#end
		if(controls.BACK && hoveringOnMods && !exiting)
		{
			exiting = true;
			saveTxt();

			FlxG.sound.play(Paths.sound('cancelMenu'));
			if(waitingToRestart)
			{
				//MusicBeatState.switchState(new TitleState());
				TitleState.initialized = false;
				TitleState.closedState = false;
				if(FlxG.sound.music != null) FlxG.sound.music.fadeOut(0.3);
				if(FreeplayState.vocals != null)
				{
					FreeplayState.vocals.fadeOut(0.3);
					FreeplayState.vocals = null;
				}
				FlxG.camera.fade(FlxColor.BLACK, 0.5, false, FlxG.resetGame, false);
			}
			else
			{
				#if winrt
				var pendingActivated:Array<String> = StorageUtil.getDeferredModsFromList(modsList.enabled);
				if (pendingActivated.length > 0)
					MusicBeatState.switchState(new states.XboxModsPreloadState(false, pendingActivated));
				else
					MusicBeatState.switchState(new MainMenuState());
				#else
				MusicBeatState.switchState(new MainMenuState());
				#end
			}

			persistentUpdate = false;
			FlxG.autoPause = ClientPrefs.data.autoPause;
			FlxG.mouse.visible = false;
			return;
		}

		if(Math.abs(FlxG.mouse.deltaX) > 10 || Math.abs(FlxG.mouse.deltaY) > 10)
		{
			controls.controllerMode = false;
			#if winrt hideControllerCursor(); #end
			if(!FlxG.mouse.visible) FlxG.mouse.visible = true;
		}
		
		if(controls.controllerMode != _lastControllerMode)
		{
			if(controls.controllerMode) FlxG.mouse.visible = false;
			#if winrt else hideControllerCursor(); #end
			_lastControllerMode = controls.controllerMode;
		}

		#if winrt
		// Right Analog Stick virtual cursor + A button left click (keeps D-Pad fast navigation working anytime)
		var rightStickX:Float = 0;
		var rightStickY:Float = 0;
		var rightStickMoved:Bool = false;
		for (gamepad in FlxG.gamepads.getActiveGamepads())
		{
			var rx:Float = gamepad.getXAxis(RIGHT_ANALOG_STICK);
			var ry:Float = gamepad.getYAxis(RIGHT_ANALOG_STICK);
			if (Math.abs(rx) < 0.15) rx = 0;
			if (Math.abs(ry) < 0.15) ry = 0;
			if (rx != 0 || ry != 0)
			{
				rightStickX = rx;
				rightStickY = ry;
				rightStickMoved = true;
				break;
			}
		}

		if (rightStickMoved)
		{
			controls.controllerMode = true;
			cursorActive = true;
			if (controllerPointer != null)
				controllerPointer.visible = true;
		}
		else if (FlxG.gamepads.anyJustPressed(DPAD_UP) || FlxG.gamepads.anyJustPressed(DPAD_DOWN)
			|| FlxG.gamepads.anyJustPressed(DPAD_LEFT) || FlxG.gamepads.anyJustPressed(DPAD_RIGHT)
			|| FlxG.gamepads.anyJustPressed(LEFT_TRIGGER) || FlxG.gamepads.anyJustPressed(RIGHT_TRIGGER))
		{
			if (cursorActive)
			{
				hideControllerCursor();
				if (buttonReload != null) buttonReload.onFocus = false;
				if (buttonEnableAll != null) buttonEnableAll.onFocus = false;
				if (buttonDisableAll != null) buttonDisableAll.onFocus = false;
				for (b in buttons) if (b != null) b.onFocus = false;
				if (!hoveringOnMods)
				{
					var btn = getButton();
					if (btn != null && btn.enabled) btn.ignoreCheck = btn.onFocus = true;
				}
			}
		}

		var consumedCursorAccept:Bool = false;
		if (cursorActive && controllerPointer != null)
		{
			controllerPointer.x = Math.max(0, Math.min(FlxG.width, controllerPointer.x + rightStickX * 850 * elapsed));
			controllerPointer.y = Math.max(0, Math.min(FlxG.height, controllerPointer.y + rightStickY * 850 * elapsed));
			var aHeld:Bool = FlxG.gamepads.anyPressed(A);
			controllerPointer.alpha = aHeld ? 1.0 : 0.85;
			var ptrScale:Float = aHeld ? 0.85 : 1.0;
			controllerPointer.scale.set(ptrScale, ptrScale);

			var px:Float = controllerPointer.x;
			var py:Float = controllerPointer.y;
			var hoveredButton:MenuButton = null;

			if (!cursorHoldingMod)
			{
				var candidates:Array<MenuButton> = [buttonReload, buttonEnableAll, buttonDisableAll];
				for (b in buttons) candidates.push(b);
				for (b in candidates)
				{
					if (pointerOverlapsButton(px, py, b))
					{
						hoveredButton = b;
						break;
					}
				}
				for (b in candidates)
				{
					if (b != null && b.enabled && b.visible)
						b.onFocus = (b == hoveredButton);
				}
			}

			if (FlxG.gamepads.anyJustPressed(A))
			{
				if (hoveredButton != null && hoveredButton.onClick != null)
				{
					hoveredButton.onClick();
					consumedCursorAccept = true;
				}
				else if (modsList.all.length > 0)
				{
					for (i in centerMod-2...centerMod+3)
					{
						var mod = modsGroup.members[i];
						if (mod != null && mod.visible && pointerOverlapsObj(px, py, mod))
						{
							hoveringOnMods = true;
							curSelectedMod = i;
							changeSelectedMod();
							if (modsList.all.length > 1)
							{
								cursorHoldingMod = true;
								cursorPressPos.set(px, py);
								mouseOffsets.x = px - mod.x;
								mouseOffsets.y = py - mod.y;
							}
							consumedCursorAccept = true;
							break;
						}
					}
				}
			}
			else if (cursorHoldingMod && aHeld && modsList.all.length > 1)
			{
				var curMod:ModItem = modsGroup.members[curSelectedMod];
				if (curMod != null)
				{
					if (!holdingMod && (Math.abs(px - cursorPressPos.x) > 10 || Math.abs(py - cursorPressPos.y) > 10))
						holdingMod = true;

					if (holdingMod)
					{
						var moved:Bool = false;
						for (i in centerMod-2...centerMod+3)
						{
							var mod = modsGroup.members[i];
							if (mod != null && mod.visible && pointerOverlapsObj(px, py, mod) && curSelectedMod != i)
							{
								moveModToPosition(i);
								moved = true;
								break;
							}
						}

						if (!moved)
						{
							var factor:Float = -1;
							if (py < bgList.y)
								factor = Math.abs(Math.max(0.2, Math.min(0.5, 0.5 - (bgList.y - py) / 100)));
							else if (py > bgList.y + bgList.height)
								factor = Math.abs(Math.max(0.2, Math.min(0.5, 0.5 - (py - bgList.y - bgList.height) / 100)));

							if (factor >= 0)
							{
								holdingElapsed += elapsed;
								if (holdingElapsed >= factor)
								{
									holdingElapsed = 0;
									var newPos = curSelectedMod;
									if (py < bgList.y) newPos--;
									else newPos++;
									moveModToPosition(Std.int(Math.max(0, Math.min(modsGroup.length - 1, newPos))));
								}
							}
						}
						curMod.x = px - mouseOffsets.x;
						curMod.y = py - mouseOffsets.y;
					}
				}
			}
			else if (cursorHoldingMod && !aHeld)
			{
				cursorHoldingMod = false;
				holdingMod = false;
				holdingElapsed = 0;
				updateItemPositions();
			}
		}
		#end

		if(controls.UI_DOWN_R || controls.UI_UP_R) holdTime = 0;

		if(modsList.all.length > 0)
		{
			if(controls.controllerMode && holdingMod #if winrt && !cursorHoldingMod #end)
			{
				holdingMod = false;
				holdingElapsed = 0;
				updateItemPositions();
			}

			var lastMode = hoveringOnMods;
			if(modsList.all.length > 1)
			{
				if(!controls.mobileC && FlxG.mouse.justPressed)
				{
					for (i in centerMod-2...centerMod+3)
					{
						var mod = modsGroup.members[i];
						if(mod != null && mod.visible && FlxG.mouse.overlaps(mod))
						{
							hoveringOnMods = true;
							var button = getButton();
							button.ignoreCheck = button.onFocus = false;
							mouseOffsets.x = FlxG.mouse.x - mod.x;
							mouseOffsets.y = FlxG.mouse.y - mod.y;
							curSelectedMod = i;
							changeSelectedMod();
							break;
						}
					}
					hoveringOnMods = true;
					var button = getButton();
					button.ignoreCheck = button.onFocus = false;
					gottaClickAgain = false;
				}

				if(hoveringOnMods)
				{
					var shiftMult:Int = (FlxG.keys.pressed.SHIFT || FlxG.gamepads.anyPressed(LEFT_SHOULDER) || FlxG.gamepads.anyPressed(RIGHT_SHOULDER)) ? 4 : 1;
					if(controls.UI_DOWN_P)
						changeSelectedMod(shiftMult);
					else if(controls.UI_UP_P)
						changeSelectedMod(-shiftMult);
					else if(FlxG.mouse.wheel != 0)
						changeSelectedMod(-FlxG.mouse.wheel * shiftMult, true);
					else if(FlxG.keys.justPressed.HOME || FlxG.keys.justPressed.END ||
						FlxG.gamepads.anyJustPressed(LEFT_TRIGGER) || FlxG.gamepads.anyJustPressed(RIGHT_TRIGGER))
					{
						if(FlxG.keys.justPressed.END || FlxG.gamepads.anyJustPressed(RIGHT_TRIGGER)) curSelectedMod = modsList.all.length-1;
						else curSelectedMod = 0;
						changeSelectedMod();
					}
					else if(controls.UI_UP || controls.UI_DOWN)
					{
						var lastHoldTime:Float = holdTime;
						holdTime += elapsed;
						if(holdTime > 0.5 && Math.floor(lastHoldTime * 8) != Math.floor(holdTime * 8)) changeSelectedMod(shiftMult * (controls.UI_UP ? -1 : 1));
					}

					else if(FlxG.mouse.pressed && !controls.mobileC && !gottaClickAgain)
					{
						var curMod:ModItem = modsGroup.members[curSelectedMod];
						if(curMod != null)
						{
							if(!holdingMod && FlxG.mouse.justMoved && FlxG.mouse.overlaps(curMod)) holdingMod = true;

							if(holdingMod)
							{
								var moved:Bool = false;
								for (i in centerMod-2...centerMod+3)
								{
									var mod = modsGroup.members[i];
									if(mod != null && mod.visible && FlxG.mouse.overlaps(mod) && curSelectedMod != i)
									{
										moveModToPosition(i);
										moved = true;
										break;
									}
								}
								
								if(!moved)
								{
									var factor:Float = -1;
									if(FlxG.mouse.y < bgList.y)
										factor = Math.abs(Math.max(0.2, Math.min(0.5, 0.5 - (bgList.y - FlxG.mouse.y) / 100)));
									else if(FlxG.mouse.y > bgList.y + bgList.height)
										factor = Math.abs(Math.max(0.2, Math.min(0.5, 0.5 - (FlxG.mouse.y - bgList.y - bgList.height) / 100)));
		
									if(factor >= 0)
									{
										holdingElapsed += elapsed;
										if(holdingElapsed >= factor)
										{
											holdingElapsed = 0;
											var newPos = curSelectedMod;
											if(FlxG.mouse.y < bgList.y) newPos--;
											else newPos++;
											moveModToPosition(Std.int(Math.max(0, Math.min(modsGroup.length - 1, newPos))));
										}
									}
								}
								curMod.x = FlxG.mouse.x - mouseOffsets.x;
								curMod.y = FlxG.mouse.y - mouseOffsets.y;
							}
						}
						
					}
					else if(FlxG.mouse.justReleased && !controls.mobileC && holdingMod)
					{
						holdingMod = false;
						holdingElapsed = 0;
						updateItemPositions();
					}
				}
			}

			if(lastMode == hoveringOnMods)
			{
				if(hoveringOnMods)
				{
					#if winrt
					if(controls.ACCEPT && !consumedCursorAccept)
					{
						var toggleBtn = buttons[buttons.length - 1];
						if(toggleBtn != null && toggleBtn.onClick != null) toggleBtn.onClick();
					}
					else if(!cursorActive && controls.UI_RIGHT_P)
					#else
					if(controls.UI_RIGHT_P)
					#end
					{
						hoveringOnMods = false;
						var button = getButton();
						button.ignoreCheck = button.onFocus = false;
						curSelectedButton = 0;
						changeSelectedButton();
					}
				}
				else 
				{
					if(controls.BACK)
					{
						hoveringOnMods = true;
						var button = getButton();
						button.ignoreCheck = button.onFocus = false;
						changeSelectedMod();
					}
					else if(controls.ACCEPT #if winrt && !consumedCursorAccept #end)
					{
						var button = getButton();
						if(button.onClick != null) button.onClick();
					}
					else if(curSelectedButton < 0)
					{
						if(controls.UI_UP_P)
						{
							switch(curSelectedButton)
							{
								case -2:
									curSelectedMod = 0;
									hoveringOnMods = true;
									var button = getButton();
									button.ignoreCheck = button.onFocus = false;
									changeSelectedMod();
								case -1:
									changeSelectedButton(-1);
							}
						}
						else if(controls.UI_DOWN_P)
						{
							switch(curSelectedButton)
							{
								case -2:
									changeSelectedButton(1);
								case -1:
									curSelectedMod = 0;
									hoveringOnMods = true;
									var button = getButton();
									button.ignoreCheck = button.onFocus = false;
									changeSelectedMod();
							}
						}
						else if(controls.UI_RIGHT_P)
						{
							var button = getButton();
							button.ignoreCheck = button.onFocus = false;
							curSelectedButton = 0;
							changeSelectedButton();
						}
					}
					else if(controls.UI_LEFT_P)
						changeSelectedButton(-1);
					else if(controls.UI_RIGHT_P)
						changeSelectedButton(1);
				}
			}
		}
		else
		{
			noModsSine += 180 * elapsed;
			noModsTxt.alpha = 1 - Math.sin((Math.PI * noModsSine) / 180);
			
			#if !winrt
			// Keep refreshing mods list every 2 seconds until you add a mod on the folder
			nextAttempt -= elapsed;
			if(nextAttempt < 0)
			{
				nextAttempt = 1;
				@:privateAccess
				Mods.updateModList();
				modsList = Mods.parseList();
				if(modsList.all.length > 0)
				{
					trace('mod(s) found! reloading');
					reload();
				}
			}
			#end
		}
		super.update(elapsed);
	}

	function changeSelectedButton(add:Int = 0)
	{
		var max = buttons.length - 1;
		
		var button = getButton();
		button.ignoreCheck = button.onFocus = false;

		curSelectedButton += add;
		if(curSelectedButton < -2)
			curSelectedButton = -2;
		else if(curSelectedButton > max)
			curSelectedButton = max;

		var button = getButton();
		button.ignoreCheck = button.onFocus = true;

		var curMod:ModItem = modsGroup.members[curSelectedMod];
		if(curMod != null) curMod.selectBg.visible = false;
		if(curSelectedButton < 0)
		{
			bgButtons.color = FlxColor.BLACK;
			bgButtons.alpha = 0.2;
		}
		else
		{
			bgButtons.color = FlxColor.WHITE;
			bgButtons.alpha = 0.8;
		}

		FlxG.sound.play(Paths.sound('scrollMenu'), 0.6);
	}

	function getButton()
	{
		switch(curSelectedButton)
		{
			case -2: return buttonReload;
			case -1: return buttonEnableAll.enabled ? buttonEnableAll : buttonDisableAll;
		}

		if(modsList.all.length < 1) return buttonReload; //prevent possible crash from my irresponsibility
		return buttons[Std.int(Math.max(0, Math.min(buttons.length-1, curSelectedButton)))];
	}

	function changeSelectedMod(add:Int = 0, isMouseWheel:Bool = false)
	{
		var max = modsList.all.length - 1;
		if(max < 0) return;

		if(hoveringOnMods)
		{
			var button = getButton();
			button.ignoreCheck = button.onFocus = false;
		}

		#if (mobile || winrt)
		curSelectedMod = FlxMath.wrap(curSelectedMod + add, 0, max);
		#else
		var lastSelected = curSelectedMod;
		curSelectedMod += add;

		var limited:Bool = false;
		if(curSelectedMod < 0)
		{
			curSelectedMod = 0;
			limited = true;
		}
		else if(curSelectedMod > max)
		{
			curSelectedMod = max;
			limited = true;
		}

		if(!isMouseWheel && limited && Math.abs(add) == 1)
		{
			if(add < 0) // pressed up on first mod
			{
				curSelectedMod = lastSelected;
				hoveringOnMods = false;
				curSelectedButton = -1;
				changeSelectedButton();
				return;
			}
			else // pressed down on last mod
			{
				curSelectedMod = lastSelected;
				hoveringOnMods = false;
				curSelectedButton = -2;
				changeSelectedButton();
				return;
			}
		}
		#end
		
		holdingMod = false;
		holdingElapsed = 0;
		gottaClickAgain = true;
		updateModDisplayData();
		FlxG.sound.play(Paths.sound('scrollMenu'), 0.6);
		
		if(hoveringOnMods)
		{
			var curMod:ModItem = modsGroup.members[curSelectedMod];
			if(curMod != null) curMod.selectBg.visible = true;
			bgButtons.color = FlxColor.BLACK;
			bgButtons.alpha = 0.2;
		}
	}

	function updateModDisplayData()
	{
		var curMod:ModItem = modsGroup.members[curSelectedMod];
		if(curMod == null) return;

		FlxTween.cancelTweensOf(bg);
		FlxTween.color(bg, 1, bg.color, curMod.bgColor);

		if(Math.abs(centerMod - curSelectedMod) > 2)
		{
			if(centerMod < curSelectedMod)
				centerMod = curSelectedMod - 2;
			else centerMod = curSelectedMod + 2;
		}
		centerMod = Std.int(Math.max(2, Math.min(Math.max(2, modsList.all.length - 3), centerMod)));
		updateItemPositions();

		icon.loadGraphic(curMod.icon.graphic, true, 150, 150);
		icon.antialiasing = curMod.icon.antialiasing;

		if(curMod.totalFrames > 0)
		{
			icon.animation.add("icon", [for (i in 0...curMod.totalFrames) i], curMod.iconFps);
			icon.animation.play("icon");
			icon.animation.curAnim.curFrame = curMod.icon.animation.curAnim.curFrame;
		}

		if(modName.scaleX != 0.8) modName.setScale(0.8);
		modName.text = curMod.name;
		var newScale = Math.min(620 / (modName.width / 0.8), 0.8);
		modName.setScale(newScale, Math.min(newScale * 1.35, 0.8));
		modName.y = modNameInitialY - (modName.height / 2);
		modRestartText.visible = curMod.mustRestart;
		#if winrt
		if (modStorageTxt != null)
		{
			modStorageTxt.text = backend.XboxFtpServer.getStorageBadge(curMod.folder);
			modStorageTxt.y = curMod.mustRestart ? (modRestartText.y - 22) : modRestartText.y;
		}
		#end
		modDesc.text = curMod.desc;

		for (button in buttons) if(button.focusChangeCallback != null) button.focusChangeCallback(button.onFocus);
		settingsButton.enabled = (curMod.settings != null && curMod.settings.length > 0);
	}

	var centerMod:Int = 2;
	function updateItemPositions()
	{
		var maxVisible = Math.max(4, centerMod + 2);
		var minVisible = Math.max(0, centerMod - 2);
		for (i => mod in modsGroup.members)
		{
			if(mod == null)
			{
				trace('Mod #$i is null, maybe it was ' + modsList.all[i]);
				continue;
			}

			mod.visible = (i >= minVisible && i <= maxVisible);
			mod.x = bgList.x + 5;
			mod.y = bgList.y + (86 * (i - centerMod + 2)) + 5;
			
			mod.alpha = 0.6;
			if(i == curSelectedMod) mod.alpha = 1;
			mod.selectBg.visible = (i == curSelectedMod && hoveringOnMods);
		}
	}

	var waitingToRestart:Bool = false;
	function moveModToPosition(?mod:String = null, position:Int = 0)
	{
		if(mod == null) mod = modsList.all[curSelectedMod];
		if(position >= modsList.all.length) position = 0;
		else if(position < 0) position = modsList.all.length-1;

		trace('Moved mod $mod to position $position');
		var id:Int = modsList.all.indexOf(mod);
		if(position == id) return;

		var curMod:ModItem = modsGroup.members[id];
		if(curMod == null) return;

		if(curMod.mustRestart || modsGroup.members[position].mustRestart) waitingToRestart = true;

		modsGroup.remove(curMod, true);
		modsList.all.remove(mod);
		//if(position > id) position--;
		modsGroup.insert(position, curMod);
		modsList.all.insert(position, mod);

		curSelectedMod = position;
		updateModDisplayData();
		updateItemPositions();
		
		if(!hoveringOnMods)
		{
			var curMod:ModItem = modsGroup.members[curSelectedMod];
			if(curMod != null) curMod.selectBg.visible = false;
		}
		FlxG.sound.play(Paths.sound('scrollMenu'), 0.6);
	}

	function checkToggleButtons()
	{
		var hasEnabledMods:Bool = (modsList.enabled.length > 0);
		buttonDisableAll.visible = buttonDisableAll.enabled = buttonDisableAll.active = hasEnabledMods;
		buttonEnableAll.visible = buttonEnableAll.enabled = buttonEnableAll.active = !hasEnabledMods;
		buttonDisableAll.bg.color = 0xFFFF6666;
		buttonEnableAll.bg.color = FlxColor.GREEN;
	}

	function reload()
	{
		saveTxt();
		FlxG.autoPause = ClientPrefs.data.autoPause;
		#if winrt
		backend.XboxFtpServer.clearChangeCount();
		MusicBeatState.switchState(new states.XboxModsPreloadState(true));
		#else
		FlxTransitionableState.skipNextTransIn = true;
		FlxTransitionableState.skipNextTransOut = true;
		var curMod:ModItem = modsGroup.members[curSelectedMod];
		MusicBeatState.switchState(new ModsMenuState(curMod != null ? curMod.folder : null));
		#end
	}
	
	function saveTxt()
	{
		var fileStr:String = '';
		for (mod in modsList.all)
		{
			if(mod.trim().length < 1) continue;

			if(fileStr.length > 0) fileStr += '\n';

			var on = '1';
			if(modsList.disabled.contains(mod)) on = '0';
			fileStr += '$mod|$on';
		}

		#if winrt
		try {
			File.saveContent(StorageUtil.getModsListPath(), fileStr);
		} catch(e:Dynamic) { trace(e); }
		Mods.reloadModListOnce();
		#else
		var path:String = #if android StorageUtil.getExternalStorageDirectory() + #else Sys.getCwd() + #end 'modsList.txt';
		File.saveContent(path, fileStr);
		#end
		Mods.parseList();
		Mods.loadTopMod();
		#if winrt
		Mods.pushGlobalMods();
		#end
	}
}

class ModItem extends FlxSpriteGroup
{
	public var selectBg:FlxSprite;
	public var icon:FlxSprite;
	public var text:FlxText;
	public var totalFrames:Int = 0;

	// options
	public var name:String = 'Unknown Mod';
	public var desc:String = 'No description provided.';
	public var iconFps:Int = 10;
	public var bgColor:FlxColor = 0xFF665AFF;
	public var pack:Dynamic = null;
	public var folder:String = 'unknownMod';
	public var mustRestart:Bool = false;
	public var settings:Array<Dynamic> = null;

	private var _settingsLoaded:Bool = false;

	public function new(folder:String, isDisabled:Bool = false)
	{
		super();

		this.folder = folder;
		pack = Mods.getPack(folder);

		#if winrt
		if (!isDisabled)
			loadSettings();
		#else
		loadSettings();
		#end

		selectBg = new FlxSprite().makeGraphic(1, 1, FlxColor.WHITE);
		selectBg.alpha = 0.8;
		selectBg.visible = false;
		add(selectBg);

		icon = new FlxSprite(5, 5);
		icon.antialiasing = ClientPrefs.data.antialiasing;
		add(icon);

		text = new FlxText(95, 38, 230, "", 16);
		text.setFormat(Paths.font("vcr.ttf"), 16, FlxColor.WHITE, LEFT, FlxTextBorderStyle.OUTLINE, FlxColor.BLACK);
		text.borderSize = 2;
		text.y -= Std.int(text.height / 2);
		add(text);

		var isPixel = false;
		var file:String = Paths.mods('$folder/pack.png');
		if (!Paths.fastModOrDiskExists(file))
		{
			file = Paths.mods('$folder/pack-pixel.png');
			isPixel = true;
		}
		
		var bmp:BitmapData = null;
		var cachedIcon = Paths.currentTrackedAssets.exists(file) ? Paths.currentTrackedAssets.get(file) : null;
		if (cachedIcon != null && cachedIcon.bitmap != null)
		{
			bmp = cachedIcon.bitmap;
			icon.loadGraphic(cachedIcon, true, 150, 150);
			if(isPixel) icon.antialiasing = false;
		}
		else if (Paths.fastModOrDiskExists(file))
		{
			bmp = BitmapData.fromFile(file);
			if (bmp != null)
			{
				icon.loadGraphic(Paths.cacheBitmap(file, bmp), true, 150, 150);
				if(isPixel) icon.antialiasing = false;
			}
			else icon.loadGraphic(Paths.image('unknownMod'), true, 150, 150);
		}
		else
		{
			isPixel = false;
			icon.loadGraphic(Paths.image('unknownMod'), true, 150, 150);
		}
		icon.scale.set(0.5, 0.5);
		icon.updateHitbox();
		
		this.name = folder;
		if(pack != null)
		{
			if(pack.name != null && Std.string(pack.name).trim().length > 0 && pack.name != 'Name')
				this.name = pack.name;
			if(pack.description != null && Std.string(pack.description).trim().length > 0)
				this.desc = pack.description;
			if(pack.iconFramerate != null) this.iconFps = pack.iconFramerate;
			if(pack.color != null)
			{
				this.bgColor = FlxColor.fromRGB(pack.color[0] != null ? pack.color[0] : 170,
											  pack.color[1] != null ? pack.color[1] : 0,
											  pack.color[2] != null ? pack.color[2] : 255);
			}
			this.mustRestart = (pack.restart == true);
		}
		text.text = this.name;

		if(bmp != null)
		{
			totalFrames = Math.floor(bmp.width / 150) * Math.floor(bmp.height / 150);
			icon.animation.add("icon", [for (i in 0...totalFrames) i], iconFps);
			icon.animation.play("icon");
		}
		selectBg.scale.set(width + 5, height + 5);
		selectBg.updateHitbox();
	}

	public function loadSettings():Void
	{
		if (_settingsLoaded)
			return;
		_settingsLoaded = true;
		var path:String = Paths.mods('$folder/data/settings.json');
		if(Paths.fastModOrDiskExists(path))
		{
			try
			{
				//trace('trying to load settings: $folder');
				settings = tjson.TJSON.parse(Paths.getCachedText(path));
			}
			catch(e:Dynamic)
			{
				var errorTitle = 'Mod name: ' + Mods.currentModDirectory;
				var errorMsg = 'An error occurred: $e';
				CoolUtil.showPopUp(errorMsg, errorTitle);
			}
		}
	}
}

class MenuButton extends FlxSpriteGroup
{
	public var bg:FlxSprite;
	public var textOn:Alphabet;
	public var textOff:Alphabet;
	public var icon:FlxSprite;
	public var onClick:Void->Void = null;
	public var enabled(default, set):Bool = true;
	public function new(x:Float, y:Float, width:Int, height:Int, ?text:String = null, ?img:FlxGraphic = null, onClick:Void->Void = null, animWidth:Int = 0, animHeight:Int = 0)
	{
		super(x, y);
		
		bg = FlxSpriteUtil.drawRoundRect(new FlxSprite().makeGraphic(width, height, FlxColor.TRANSPARENT), 0, 0, width, height, 15, 15, FlxColor.WHITE);
		bg.color = FlxColor.BLACK;
		add(bg);

		if(text != null)
		{
			textOn = new Alphabet(0, 0, "", false);
			textOn.setScale(0.6);
			textOn.text = text;
			textOn.alpha = 0.6;
			textOn.visible = false;
			centerOnBg(textOn);
			textOn.y -= 30;
			add(textOn);
			
			textOff = new Alphabet(0, 0, "", true);
			textOff.setScale(0.52);
			textOff.text = text;
			textOff.alpha = 0.6;
			centerOnBg(textOff);
			add(textOff);
		}
		else if(img != null)
		{
			icon = new FlxSprite();
			if(animWidth > 0 || animHeight > 0) icon.loadGraphic(img, true, animWidth, animHeight);
			else icon.loadGraphic(img);
			centerOnBg(icon);
			add(icon);
		}

		this.onClick = onClick;
		setButtonVisibility(false);
	}

	public var focusChangeCallback:Bool->Void = null;
	public var onFocus(default, set):Bool = false;
	public var ignoreCheck:Bool = false;
	private var _needACheck:Bool = false;
	override function update(elapsed:Float)
	{
		super.update(elapsed);

		if(!enabled)
		{
			onFocus = false;
			return;
		}

		#if mobile
		if (Controls.instance.mobileC) {
			if(!ignoreCheck)
				onFocus = TouchUtil.overlaps(this);

			if(onFocus && TouchUtil.justReleased)
				onFocus = false;

			if(onFocus && onClick != null && TouchUtil.justPressed)
				onClick();

			if(_needACheck) {
				_needACheck = false;
				setButtonVisibility(TouchUtil.overlaps(this));
			}
		} else #end {
			if(!ignoreCheck && !Controls.instance.controllerMode && (FlxG.mouse.justPressed || FlxG.mouse.justMoved) && FlxG.mouse.visible)
				onFocus = FlxG.mouse.overlaps(this);
			
			if(onFocus && onClick != null && FlxG.mouse.justPressed)
				onClick();

			if(_needACheck) {
				_needACheck = false;
				if(!Controls.instance.controllerMode)
					setButtonVisibility(FlxG.mouse.overlaps(this));
			}
		}
	}

	function set_onFocus(newValue:Bool)
	{
		var lastFocus:Bool = onFocus;
		onFocus = newValue;
		if(onFocus != lastFocus && enabled) setButtonVisibility(onFocus);
		return newValue;
	}

	function set_enabled(newValue:Bool)
	{
		enabled = newValue;
		setButtonVisibility(false);
		alpha = enabled ? 1 : 0.4;

		_needACheck = enabled;
		return newValue;
	}

	public function setButtonVisibility(focusVal:Bool)
	{
		alpha = 1;
		bg.color = focusVal ? FlxColor.WHITE : FlxColor.BLACK;
		bg.alpha = focusVal ? 0.8 : 0.6;

		var focusAlpha = focusVal ? 1 : 0.6;
		if(textOn != null && textOff != null)
		{
			textOn.alpha = textOff.alpha = focusAlpha;
			textOn.visible = focusVal;
			textOff.visible = !focusVal;
		}
		else if(icon != null)
		{
			icon.alpha = focusAlpha;
			icon.color = focusVal ? FlxColor.BLACK : FlxColor.WHITE;
		}

		if(!enabled) alpha = 0.4;
		if(focusChangeCallback != null) focusChangeCallback(focusVal);
	}

	public function centerOnBg(spr:FlxSprite)
	{
		spr.x = bg.width/2 - spr.width/2;
		spr.y = bg.height/2 - spr.height/2;
	}
}
