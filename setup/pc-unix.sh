#!/bin/sh
# SETUP FOR PC (LINUX / MAC) - Aligned with Android/Xbox where compatible
cd "$(dirname "$0")/.."
echo Making the main haxelib and setting up folder...
mkdir -p ~/haxelib && haxelib setup ~/haxelib
echo Installing PC dependencies...
haxelib install hxcpp 4.3.2 --quiet
haxelib install flixel 6.2.1 --quiet
haxelib install flixel-addons 4.0.2 --quiet
haxelib install flixel-tools 1.5.1 --quiet
haxelib install hscript-iris 1.1.3 --quiet
haxelib install tjson 1.4.0 --quiet
haxelib install hxdiscord_rpc 1.3.0 --quiet --skip-dependencies
haxelib install hxvlc 2.3.5 --quiet --skip-dependencies
haxelib install lime 8.4.0 --quiet
haxelib install openfl 9.5.3 --quiet
haxelib set lime 8.4.0
haxelib set openfl 9.5.3
haxelib set flixel 6.2.1
haxelib set flixel-addons 4.0.2
haxelib git flxanimate https://github.com/Dot-Stuff/flxanimate 768740a56b26aa0c072720e0d1236b94afe68e3e --quiet
haxelib git linc_luajit https://github.com/superpowers04/linc_luajit 1906c4a96f6bb6df66562b3f24c62f4c5bba14a7 --quiet
haxelib git funkin.vis https://github.com/FunkinCrew/funkVis f99adae2e1aa18ef1b987ca97e49d1b3c6ee9b9f --quiet --skip-dependencies
haxelib git grig.audio https://github.com/FunkinCrew/grig.audio 6409f3c6d1b4c52176813d3ede86c0d34e8af2c1 --quiet
haxelib git funkin-modchart https://github.com/ISAAI02/FunkinModchart-Optimized 3c85dc480848760b32ca126d579d4a25f01dc7c7 --quiet --skip-dependencies
echo Finished!
