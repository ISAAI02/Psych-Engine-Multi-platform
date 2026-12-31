#!/bin/sh
# SETUP FOR MAC AND LINUX SYSTEMS!!!
# REMINDER THAT YOU NEED HAXE INSTALLED PRIOR TO USING THIS
# https://haxe.org/download
cd ..
echo Makking the main haxelib and setuping folder in same time..
mkdir ~/haxelib && haxelib setup ~/haxelib
echo Installing dependencies...
echo This might take a few moments depending on your internet speed.
haxelib git hxcpp https://github.com/kittycathy233/hxcpp --quiet
haxelib git lime https://github.com/kittycathy233/lime --quiet
haxelib install openfl 9.4.1 --quiet
haxelib git flixel https://github.com/kittycathy233/flixel --quiet
haxelib install flixel-addons 3.3.2 --quiet
haxelib install flixel-tools 1.5.1 --quiet
haxelib install hscript-iris 1.1.3 --quiet
haxelib install tjson 1.4.0 --quiet
haxelib git flxanimate https://github.com/Dot-Stuff/flxanimate 768740a56b26aa0c072720e0d1236b94afe68e3e --quiet
haxelib git linc_luajit https://github.com/kittycathy233/linc_luajit --quiet
haxelib install hxdiscord_rpc --quiet --skip-dependencies
haxelib install hxvlc 2.3.5 --quiet --skip-dependencies
haxelib git funkin.vis https://github.com/FunkinCrew/funkVis f99adae2e1aa18ef1b987ca97e49d1b3c6ee9b9f --quiet --skip-dependencies
haxelib git grig.audio https://github.com/FunkinCrew/grig.audio 6409f3c6d1b4c52176813d3ede86c0d34e8af2c1 --quiet
haxelib git extension-haptics https://github.com/LimeExtensions/extension-haptics 8978b34b437f943a0d164bd6b3d8b69bd0025081 --quiet
haxelib git funkin-modchart https://github.com/ISAAI02/FunkinModchart-Optimized a0c2ee3ec40c62599ebb7783f74c93fbb1186798 --quiet --skip-dependencies
echo Finished!
