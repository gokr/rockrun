import std/os

## Points the build at the local Norx checkout and the prebuilt ORX libraries.
## Override the Norx location with the NORX_DIR environment variable.
let norxDir = getEnv("NORX_DIR", getHomeDir() / "tankfeud/norx")
let orxLibraryDir = normalizedPath(norxDir / "orx/code/lib/dynamic")

when defined(windows):
  ## Windows cross builds (scripts/build-rockrun.bat) pass the orx.dll
  ## path explicitly; nothing to assert or link here.
  discard
else:
  doAssert dirExists(normalizedPath(norxDir / "src")),
           "Norx sources not found at " & norxDir &
           " - set NORX_DIR to your Norx checkout"
  when defined(macosx):
    doAssert fileExists(absolutePath(orxLibraryDir / "liborx.dylib")),
             "ORX dylib not built in " & orxLibraryDir
  else:
    doAssert fileExists(absolutePath(orxLibraryDir / "liborxd.so")) or
             fileExists(absolutePath(orxLibraryDir / "liborx.so")),
             "ORX libraries not built in " & orxLibraryDir

switch("warning", "[LockLevel]:off")
switch("hints", "off")
switch("linedir", "on")
switch("debuginfo")
switch("stacktrace", "on")
switch("linetrace", "on")
switch("path", norxDir / "src")

## enetnim: the hand-written ENet bindings (github.com/gokr/enetnim).
## A local checkout is preferred so the rockrun tree can be developed
## against work-in-progress bindings; nimble's package dir is the fallback.
let enetNimDir = getEnv("ENETNIM_DIR", getHomeDir() / "git/enetnim")
if dirExists(enetNimDir / "src"):
  switch("path", enetNimDir / "src")

when not defined(windows):
  switch("passL", "-L" & orxLibraryDir)
  when defined(linux) or defined(macosx):
    switch("passL", "-Wl,-rpath," & orxLibraryDir)
  # -d:headless links the ORX lib built with -D__orxHEADLESS__ (Dummy
  # display/sound plugins: no window, no GL context, no audio device) -
  # that is what the dedicated server uses.
  when defined(headless):
    switch("passL", "-lorxh")
  elif defined(release):
    switch("passL", "-lorx")
  elif defined(profile):
    switch("passL", "-lorxp")
  else:
    switch("passL", "-lorxd")
