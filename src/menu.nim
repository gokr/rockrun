## Start screen, character picker and credits for Rockrun.
##
## The start screen is rendered by the HUD viewport (camera-space objects
## between z=-1.05 and -1.25) so it scales with the resolution-independent
## 1280x720 logical layout exactly like the rest of the HUD. It shows the
## Rockrun logo, one card per controller slot with the four crew
## portraits, and lets every slot cycle its miner independently of the
## player slot (so controller 2 can play Finn if it wants).
import strformat
import math
import norx
import game
import ui

const
  CardX: array[4, float32] = [235.0'f32, 505.0'f32, 775.0'f32, 1045.0'f32]
  CardY = 345.0'f32
  PortraitY = 318.0'f32
  NameY = 438.0'f32
  SlotY = 472.0'f32
  CharacterColors: array[4, tuple[r, g, b: int]] = [
    (r: 255, g: 190, b: 30),
    (r: 255, g: 112, b: 86),
    (r: 80, g: 235, b: 215),
    (r: 205, g: 220, b: 240),
  ]

var
  menuSystem, creditsSystem: ptr orxOBJECT
  cards: array[4, ptr orxOBJECT]
  names: array[4, ptr orxOBJECT]
  slots: array[4, ptr orxOBJECT]
  portraits: array[4, array[4, ptr orxOBJECT]]
  prompt: ptr orxOBJECT
  navigateSound, selectSound: ptr orxSOUND
  initialized = false
  menuVisible = false
  creditsVisible = false
  promptPhase: float32
  lastPrompt = ""

proc setObjectColor(gameObject: ptr orxOBJECT; r, g, b: int; a = 255) =
  var
    rgb = newVector(r.float32 / 255.0'f32, g.float32 / 255.0'f32,
                    b.float32 / 255.0'f32)
    color: orxCOLOR
  discard setColor(addr color, addr rgb, a.float32 / 255.0'f32)
  discard setColor(gameObject, addr color)

proc ringSound(sound: ptr orxSOUND; pitch: float32) =
  if sound != nil:
    discard setPitch(sound, pitch)
    discard play(sound)

proc initMenu*(): bool =
  ## Creates the start screen and credits objects once. All of them live
  ## in the HUD viewport.
  if initialized:
    return true
  menuSystem = objectCreateFromConfig("MenuSystem")
  creditsSystem = objectCreateFromConfig("CreditsSystem")
  if menuSystem == nil or creditsSystem == nil:
    echo "Could not create the start screen"
    return false
  for slot in 0 ..< 4:
    cards[slot] = menuSystem.findChild(("MenuCard" & $(slot + 1)).cstring)
    names[slot] = menuSystem.findChild(("MenuName" & $(slot + 1)).cstring)
    slots[slot] = menuSystem.findChild(("MenuSlot" & $(slot + 1)).cstring)
    if cards[slot] == nil or names[slot] == nil or slots[slot] == nil:
      echo "Start screen card ", slot + 1, " is missing"
      return false
    for character in 0 ..< 4:
      # Each portrait config is instantiated once per slot: the four
      # crew portraits can then appear on any of the four cards.
      let portrait = objectCreateFromConfig("MenuPortrait" & $(character + 1))
      if portrait == nil:
        echo "Could not create crew portrait ", character + 1
        return false
      discard portrait.setPosition(newVector(CardX[slot], PortraitY, -1.16))
      discard portrait.enable(false)
      portraits[slot][character] = portrait
  prompt = menuSystem.findChild("MenuPrompt")
  if prompt == nil:
    echo "Start screen prompt is missing"
    return false
  navigateSound = soundCreateFromConfig("MenuNavigate")
  selectSound = soundCreateFromConfig("MenuSelect")
  menuSystem.enableRecursive(false)
  creditsSystem.enableRecursive(false)
  initialized = true
  result = true

proc updatePortraits() =
  for slot in 0 ..< 4:
    let chosen = clamp(gs.character[slot], 0, 3)
    for character in 0 ..< 4:
      let portrait = portraits[slot][character]
      if portrait != nil:
        discard portrait.enable(menuVisible and not creditsVisible and
                                character == chosen)

proc updateMenu*() =
  ## Refreshes slot labels, chosen miner names, portrait visibility and
  ## card highlight colors.
  if not initialized:
    return
  for slot in 0 ..< 4:
    let chosen = clamp(gs.character[slot], 0, 3)
    if names[slot] != nil:
      discard names[slot].setTextString(CharacterNames[chosen])
      let c = CharacterColors[chosen]
      setObjectColor(names[slot], c.r, c.g, c.b)
    if slots[slot] != nil:
      let joined = gs.joined[slot]
      let text =
        if joined: &"P{slot + 1} READY"
        else: &"P{slot + 1} JOIN: START"
      discard slots[slot].setTextString(text)
      if joined:
        let c = CharacterColors[chosen]
        setObjectColor(slots[slot], min(255, c.r + 60), min(255, c.g + 60),
                       min(255, c.b + 60))
      else:
        setObjectColor(slots[slot], 140, 148, 166)
    if cards[slot] != nil:
      if gs.joined[slot]:
        let c = CharacterColors[chosen]
        # Dark card, subtly tinted by the chosen miner.
        setObjectColor(cards[slot], 24 + c.r div 14, 26 + c.g div 14,
                       34 + c.b div 14, 235)
      else:
        setObjectColor(cards[slot], 15, 17, 26, 210)
  updatePortraits()

proc showMenu*() =
  ## Shows the start screen (called at startup; lobby phase).
  if not initialized:
    return
  menuVisible = true
  creditsVisible = false
  creditsSystem.enableRecursive(false)
  menuSystem.enableRecursive(true)
  updateMenu()

proc hideMenu*() =
  ## Hides the start screen when a run begins.
  menuVisible = false
  creditsVisible = false
  if initialized:
    menuSystem.enableRecursive(false)
    creditsSystem.enableRecursive(false)
    updatePortraits()

proc showCredits*() =
  ## Swaps the start screen for the credits screen (music attribution).
  if not initialized:
    return
  menuVisible = false
  creditsVisible = true
  menuSystem.enableRecursive(false)
  updatePortraits()
  creditsSystem.enableRecursive(true)

proc hideCredits*() =
  ## Returns from the credits screen to the start screen.
  if not initialized:
    return
  creditsVisible = false
  creditsSystem.enableRecursive(false)
  showMenu()

proc creditsOpen*(): bool = creditsVisible
proc isVisible*(): bool = menuVisible and not creditsVisible

proc joinActivated(index: int): bool =
  ## A controller Start press or any movement input of that player
  ## counts as a join request in the lobby.
  if hasBeenActivated("JoinP" & $(index + 1)):
    return true
  for base in ["MoveLeft", "MoveRight", "MoveUp", "MoveDown"]:
    if hasBeenActivated(base & "P" & $(index + 1)):
      return true
  false

proc pickInput(slot: int; base: string): string =
  if slot == 0: base
  else: base & "P" & $(slot + 1)

proc updatePrompt(deltaTime: float32) =
  ## Gentle pulse on the start prompt color so it draws the eye.
  if prompt == nil or not menuVisible:
    return
  promptPhase += deltaTime
  let pulse = int(128.0'f32 + 100.0'f32 * sin(promptPhase * 3.0'f32))
  let key = $pulse
  if key != lastPrompt:
    lastPrompt = key
    setObjectColor(prompt, 255, 205 + pulse div 4, 70 + pulse div 6)

proc handleLobby*(deltaTime: float32): bool =
  ## Processes lobby input. Returns true when the run should start (the
  ## caller then enters the game phase). Handles the credits screen and
  ## per-slot character cycling/joining.
  if not initialized:
    return false
  if creditsVisible:
    if hasBeenActivated("Confirm") or hasBeenActivated("Credits") or
        hasBeenActivated("PickNext") or hasBeenActivated("PickPrev") or
        hasBeenActivated("PickNextP2") or hasBeenActivated("PickPrevP2") or
        hasBeenActivated("PickNextP3") or hasBeenActivated("PickPrevP3") or
        hasBeenActivated("PickNextP4") or hasBeenActivated("PickPrevP4"):
      ringSound(selectSound, 1.15'f32)
      hideCredits()
    return false

  updatePrompt(deltaTime)

  if hasBeenActivated("Credits"):
    ringSound(selectSound, 1.25'f32)
    showCredits()
    return false

  # Join with movement keys / controller Start.
  for slot in 1 ..< gs.maxPlayers:
    if not gs.joined[slot] and joinActivated(slot):
      gs.joined[slot] = true
      ringSound(selectSound, 1.0'f32)
      ui.showSubMessage(&"PLAYER {slot + 1} JOINED", 1.5)
      updateMenu()

  # Character picker per controller slot: bumpers or dedicated keys.
  var changed = false
  for slot in 0 ..< 4:
    var delta = 0
    if hasBeenActivated(pickInput(slot, "PickPrev")):
      delta = -1
    elif hasBeenActivated(pickInput(slot, "PickNext")):
      delta = 1
    if delta != 0:
      if slot > 0 and not gs.joined[slot]:
        gs.joined[slot] = true
      gs.character[slot] = (gs.character[slot] + 4 + delta) mod 4
      changed = true
      ringSound(navigateSound, if delta < 0: 1.05'f32 else: 1.35'f32)
  if changed:
    updateMenu()

  hasBeenActivated("Confirm")

proc cleanupMenu*() =
  ## Frees standalone menu sounds on shutdown.
  if navigateSound != nil:
    discard soundDelete(navigateSound)
    navigateSound = nil
  if selectSound != nil:
    discard soundDelete(selectSound)
    selectSound = nil
