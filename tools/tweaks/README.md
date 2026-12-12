# Tweaks (ElleKit)

`.github/workflows/ellekit.yml` builds ElleKit v1.1.3 from source as a rootless
deb, without its launchd loader, and `bluetweaktest.deb`.

How tweaks get loaded: kernel patch 0998 (`bluetweaks`, on with `blueapps=1`)
adds `/var/jb/usr/lib/ellekit/libinjector.dylib` to `DYLD_INSERT_LIBRARIES` of
SpringBoard and every app. libinjector loads the tweaks in
`/var/jb/usr/lib/TweakInject` whose filter plist matches. Boot arg
`bluetweaks=2` covers daemons too, and `bluetweaks=0` turns it off.

Safe mode, when a tweak breaks SpringBoard: create `/var/mobile/.eksafemode`
(`tools/bluesh.py run /var/jb/usr/bin/touch /var/mobile/.eksafemode`), then
kill SpringBoard. Remove the file to turn tweaks back on.

Install: `tools/tweaks/install.sh ellekit_*.deb [bluetweaktest.deb]`.
The test tweak writes `/var/mobile/bluetweaktest.log` with
"hook works" when SpringBoard starts.
