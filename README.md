# LiftDrop

**Removes the macOS trackpad drag release delay. Double-tap, drag, lift: the
drag ends the moment your finger leaves the trackpad, like on Windows.**

LiftDrop is a tiny, free menu bar app for MacBook trackpads. It gives you
Windows-style one-finger tap-to-drag (double-tap drag) without the delay macOS
adds when you lift your finger, and without giving up macOS's own tap to click
and palm rejection.

## The problem

macOS can drag with a double tap (*Use trackpad for dragging*, style *Without
Drag Lock*), but it keeps the drag alive for about half a second after you lift
your finger, so you can reposition your finger at the edge of the trackpad.
"Without Drag Lock" still behaves like a short drag lock: if you touch the
trackpad again within that time, the trackpad keeps dragging after you lifted
your finger, and the window, file or selection follows the pointer. There is
no setting, `defaults` key or Terminal command for this delay; Mac users have
asked about it since at least 2008.

## What LiftDrop does

LiftDrop turns macOS's own dragging off and does the double-tap drag itself,
while macOS still handles every tap and click:

| You do                                | What happens                                                  |
| ------------------------------------- | ------------------------------------------------------------- |
| Tap                                   | macOS clicks. LiftDrop holds back the click's mouse-up briefly |
| Touch again quickly and move          | The held mouse-up is dropped, so the button stays down: a drag |
| Lift your finger                      | The drag ends at once                                         |
| Touch again quickly without moving    | The held mouse-up is sent first: a normal double-click        |
| Nothing more                          | The held mouse-up is sent after 0.18 s: a normal click        |

Because LiftDrop never sends a click of its own, macOS's palm rejection,
double-clicks and physical presses work as usual, and the drag behaves like a
real button press: in Finder, the Dock, screenshots (⌘⇧4), drawing tools and
text selection.

## Other ways around the delay

- **Three-finger drag** (built into macOS) is a different gesture, moves
  Mission Control to four fingers, and some users report a release delay there
  too.
- **Tools that keep macOS dragging on and send their own mouse-up** when the
  finger lifts release instantly, but the trackpad driver stays in its drag
  state for a moment, so a new double-tap drag right after may not start.
- **BetterTouchTool's own tap to click** replaces macOS's taps, which also
  removes the delay but loses macOS's palm rejection.

LiftDrop keeps macOS's own taps and palm rejection, turns macOS's dragging
off and does only the one-finger drag itself.

## Requirements

- macOS 27 Golden Gate on Apple Silicon (developed and tested on a MacBook Air
  M5). Other versions and Intel Macs are untested.
- Accessibility permission for the app.

## Install

1. Download `LiftDrop-<version>.zip` from
   [Releases](../../releases), unzip it and move **LiftDrop.app** to
   **Applications**.
2. Open it. The app is ad-hoc signed, not notarized, so macOS blocks it the
   first time with *"LiftDrop" Not Opened: Apple could not verify "LiftDrop"
   is free of malware…*. That is expected for apps that aren't notarized: click
   **Done** (not *Move to Trash*). Then open **System Settings → Privacy &
   Security**, scroll down to *Security* and click **Open Anyway** next to
   *"LiftDrop" was blocked…*, and confirm. (Or in Terminal:
   `xattr -dr com.apple.quarantine /Applications/LiftDrop.app`)
3. Allow LiftDrop under **System Settings → Privacy & Security →
   Accessibility**, then quit and reopen it (menu bar icon → Quit).
4. Turn **off** macOS's own dragging: **System Settings → Accessibility →
   Pointer Control → Trackpad Options → Use trackpad for dragging**.
5. Keep **Tap to click** turned on (**System Settings → Trackpad**).

LiftDrop adds itself to your login items the first time it runs (macOS shows a
notification about it). To turn that off, untick **Launch at Login** in its
menu; it won't turn itself back on.

The app lives in the menu bar as **⥺**. *Launch at Login* is its only setting.

Read the source before you give any app Accessibility permission; this one is
about 570 lines in [`AppDelegate.m`](xcode/LiftDrop/AppDelegate.m).

## Build from source

Needs Xcode. No developer account: the project uses *Sign to Run Locally*.

```bash
git clone https://github.com/mistamonk/LiftDrop.git
cd LiftDrop/xcode
xcodebuild -project LiftDrop.xcodeproj -scheme LiftDrop -configuration Release \
  -derivedDataPath ../build build
ditto ../build/Build/Products/Release/LiftDrop.app /Applications/LiftDrop.app
```

Each build gets a new ad-hoc signature, and macOS then stops trusting the old
Accessibility entry: remove LiftDrop from the list (–), open the app, allow it
again, then quit and reopen it.

## Tuning

Constants at the top of `AppDelegate.m`. Trackpad distances are fractions of
the trackpad size.

| Constant            | Default | Meaning                                                        |
| ------------------- | ------- | -------------------------------------------------------------- |
| `kTapMaxDuration`   | 0.20 s  | A touch shorter than this can be a tap...                      |
| `kTapMaxMove`       | 0.03    | ...if it moved less than this                                  |
| `kDoubleTapWindow`  | 0.15 s  | The second touch must start this soon after the tap            |
| `kDragStartMove`    | 0.015   | The second touch becomes a drag after moving this much (~2 mm) |
| `kHoldWindow`       | 0.18 s  | A held mouse-up is sent this long after it, if no drag starts  |
| `kHoldMax`          | 0.5 s   | A mouse-up is never held longer than this                      |
| `kTypingGuard`      | 0.5 s   | Touches this soon after a key press are ignored                |

## Logs

Problems are logged at the default level:

```bash
log show --last 30m --style compact --predicate 'subsystem == "io.github.mistamonk.LiftDrop"'
```

Every tap and drag is logged at debug level, visible live only:

```bash
log stream --level debug --style compact --predicate 'subsystem == "io.github.mistamonk.LiftDrop"'
```

## Troubleshooting

- **Nothing happens.** Check the Accessibility permission, that *Use trackpad
  for dragging* is off, and that the log shows
  `LiftDrop v… started, click tap ON, move tap ON, holding ON`.
- **Stopped working after rebuilding or updating.** Remove LiftDrop from the
  Accessibility list, add it again and reopen it.
- **A marquee selection can't be started on the desktop.** If every desktop
  icon (labels included) is hidden behind opaque windows, Finder doesn't start
  a selection rectangle on the desktop, with a physical click too. That is a
  Finder bug (reported to Apple), not LiftDrop. Making any icon partly visible
  fixes it.

## Limitations

- **Single clicks from a tap are delayed by up to 0.18 s** while LiftDrop
  waits to see whether a drag follows. Double-clicks and physical presses are
  not delayed.
- A mouse click within 0.4 s of touching the trackpad is treated like a tap
  and delayed the same way.
- One-finger double-tap drag only.
- Uses Apple's private `MultitouchSupport` framework, so it can't be in the
  Mac App Store and a macOS update could break it.

## Uninstall

Untick **Launch at Login** and quit LiftDrop from the menu bar, delete it from Applications, remove it from
the Accessibility list, and turn *Use trackpad for dragging* back on if you
want macOS's own dragging back.

## Credits

LiftDrop is a fork of [InstaDrop](https://github.com/ludvigpalacios/InstaDrop)
by Ludvig Palacios, which is a rewrite of **No drag release delay** by
Pravdomil Toman (2017). The private multitouch declarations come from
[FingerMgmt](https://github.com/jnordberg/FingerMgmt) by Johan Nordberg. The
app and menu bar icons are InstaDrop's.

What LiftDrop adds is the "hold mode" described above: InstaDrop presses the
mouse button itself when the second touch moves; LiftDrop instead keeps
macOS's real click and only holds back its release.

## License

None yet. InstaDrop, which this is derived from, has no license, so LiftDrop
can't grant one for the whole code either. It is shared free of charge, as is,
without warranty or support. If upstream adds a license, LiftDrop will follow.
