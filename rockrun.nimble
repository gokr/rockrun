# Package

version       = "1.4.0"
author        = "Göran Krampe"
description   = "Rockrun - a physics-based Boulder Dash successor built with the Norx wrapper for the ORX game engine"
license       = "MIT"
srcDir        = "src"
installDirs   = @["data"]
bin           = @["rockrun"]

# Dependencies

requires "nim >= 2.2.4"
requires "norx >= 0.8.1"
requires "https://github.com/gokr/enetnim"

task check, "Compile-check every Rockrun source file":
  exec "nim check src/rockrun.nim"

task test, "Run the scripted in-engine startup test suite":
  # NOTE: ORX resolves the main ini from the executable name, so the test
  # binary must be called `rockrun` (it's gitignored).
  exec "nim c -o:rockrun src/rockrun.nim && ./rockrun -c test.ini --startup-test true"

task test_mp, "Run the multiplayer startup test variant":
  exec "nim c -o:rockrun src/rockrun.nim && ./rockrun -c test.ini --startup-test-mp true"

task test_net, "Run the loopback network smoke test (host + client)":
  exec "nim c -o:rockrun src/rockrun.nim && bash tools/test_net.sh"

task build_server, "Build the headless dedicated party server into build/server":
  # ORX resolves the ini from the executable name, so the server binary is
  # called `rockrun` too - but lives in its own directory with links to
  # data/ and assets/ so it can run next to the desktop build.
  exec "nim c -d:headless -o:build/server/rockrun src/rockrun.nim"
  exec "ln -sfn ../../data build/server/data"
  exec "ln -sfn ../../assets build/server/assets"

task test_server, "Run the headless dedicated server smoke test":
  exec "nimble build_server && bash tools/test_server.sh"

task release, "Build a release binary against the optimized ORX library":
  exec "nim c -d:release -o:rockrun src/rockrun.nim"
