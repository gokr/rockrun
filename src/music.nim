## Background music selection for Rockrun.
##
## One looping track for the start screen (and credits) and one per cave,
## all by Kevin MacLeod (incompetech.com), licensed CC-BY 4.0 and credited
## by title on the in-game Credits screen (see menu.nim / rockrun.ini).
## Tracks are streamed through ORX; only one plays at a time.
import norx
import game

const
  MenuTrack* = "MenuMusic"
  ## One track per cave, in level order. Level 1 uses the original theme.
  ## Ten caves, five tracks: caves 6-10 reuse the set from the start, in the
  ## same order (see `trackForPhase`).
  CaveTracks*: array[5, string] = [
    "GameMusic", "GameMusic2", "GameMusic3", "GameMusic4", "GameMusic5"
  ]

var
  currentSound: ptr orxSOUND
  currentTrack = ""
  muted = false

proc trackForPhase(): string =
  ## Which track belongs to the current game phase: menu music in the
  ## lobby/credits, otherwise the current cave's track. Caves beyond the
  ## fifth wrap around the track list (modulo, never clamped: a clamped
  ## index would play the last track for every late cave).
  case gs.phase
  of phModeSelect: MenuTrack
  else:
    let index = max(0, gs.levelIndex) mod CaveTracks.len
    CaveTracks[index]

proc playMusic*(config: string): bool =
  ## Switches to `config` if it is not already playing.
  if muted:
    return false
  if config == currentTrack and currentSound != nil:
    return true
  if currentSound != nil:
    discard stop(currentSound)
    discard soundDelete(currentSound)
    currentSound = nil
    currentTrack = ""
  let sound = soundCreateFromConfig(config.cstring)
  if sound == nil:
    echo "Could not create music track ", config
    return false
  if play(sound).isFailure:
    echo "Could not play music track ", config
    discard soundDelete(sound)
    return false
  currentSound = sound
  currentTrack = config
  result = true

proc stopMusic*() =
  if currentSound != nil:
    discard stop(currentSound)
    discard soundDelete(currentSound)
    currentSound = nil
    currentTrack = ""

proc setMuted*(value: bool) =
  ## --no-sound: stop whatever is playing and never start another track.
  muted = value
  if muted:
    stopMusic()

proc isMuted*(): bool = muted

proc updateMusic*() =
  ## Keeps the playing track in sync with the phase/cave.
  if muted:
    return
  let wanted = trackForPhase()
  if wanted != currentTrack:
    discard playMusic(wanted)

proc currentMusicTrack*(): string =
  ## Config section of the track currently playing (tests/diagnostics).
  currentTrack
