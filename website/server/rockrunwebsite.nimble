# Package

version       = "0.1.0"
author        = "Göran Krampe"
description   = "Rockrun homepage server (www.rockrun.win) - MummyX HTTP server for the static site plus server-side features"
license       = "MIT"
srcDir        = "."
bin           = @["rockrunwebsite"]

# Dependencies
# The pinned commit is MummyX 0.4.6 (github.com/gokr/mummy, formerly
# gokr/mummyx): the fork with SSE/uploads/taskpools that Tankfeud and NimCP
# run on. It is not in nimble's package directory (which only lists upstream
# guzba/mummy 0.4.5), so a version requirement would silently install the
# wrong package - pin the git URL and commit instead, as tankfeudserver does.

requires "nim >= 2.2.0"
requires "https://github.com/gokr/mummy#32f0ef9769cf65e73bb214983ea9c71b7f834b43"

task build, "Build the release binary":
  exec "nim c -d:release --threads:on --mm:orc -o:rockrunwebsite rockrunwebsite.nim"

task run, "Build and run on :8080 against ../website":
  exec "nim c -d:release --threads:on --mm:orc -o:rockrunwebsite rockrunwebsite.nim"
  exec "STATIC_DIR=.. ./rockrunwebsite"
