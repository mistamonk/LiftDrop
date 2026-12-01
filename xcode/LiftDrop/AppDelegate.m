//
//  AppDelegate.m
//  LiftDrop
//
//  One-finger double-tap drag that releases the instant the finger lifts,
//  while macOS itself keeps handling the taps (palm rejection, click counts):
//
//    tap               ->  macOS clicks; that click's mouse-up is held back
//    touch again, move ->  the held mouse-up is dropped: the button stays down
//                          from macOS's real mouse-down, movement drags
//    lift finger       ->  mouse-up at once
//
//  If the second touch does not move, the held mouse-up is sent after
//  kHoldWindow (a plain click, slightly delayed) or right before macOS's next
//  mouse-down (double-click, press), so clicks and double-clicks work as usual.
//
//  Requires "Use trackpad for dragging" to be OFF in System Settings >
//  Accessibility > Pointer Control > Trackpad Options (Tap to click stays on),
//  and Accessibility permission for this app. Details: README.md.
//
//  LiftDrop is a fork of InstaDrop by Ludvig Palacios, itself a rewrite of
//  "No drag release delay" by Pravdomil Toman. Version numbers continue from
//  the fork's development history:
//  v1-v4.18 posted their own mouse-down when the second touch moved. The
//  first tap had by then already been a complete click, so Cmd-Shift-4, the
//  Dock and drawing tools acted on it, and Finder needed a reset click (with
//  special cases for list view and desktop icons) to lift its drag lock.
//  v4.9-v4.15 added the palm check (drag only after a real macOS click, seen
//  at the HID level) and the press check (a physical press is not a tap).
//  v5.0 holds the real mouse-up back instead ("hold mode"): no own mouse-down,
//  no reset click; the palm and press checks follow from holding only the
//  mouse-up of a short real click right after a trackpad touch.
//  v5.1 posts a drag event at the mouse-down point first, and logs positions.
//  (v5.2, moving tap clicks back to the landing point, never triggered: the
//  click already lands there. Marquees on the desktop start slightly off in
//  Finder itself, also with a physical press and macOS's own dragging.)
//  v6.0: the v4 logic, the hold-off switch and the v5.2 change are removed.
//  Behaviour is that of v5.1.
//  v6.1 (robustness, gesture logic unchanged): a mouse-up is only held while
//  both event taps are installed and enabled, and a held one is sent at once
//  if macOS disables either tap; state read across threads is atomic;
//  cursorLocation() handles a failed event; comments say what the code
//  guarantees.
//  v6.2 (logging only, gesture logic unchanged): os_log instead of NSLog.
//  Every tap and drag is logged at debug level (not stored, shown only by
//  "log stream --level debug"); problems are logged at the default level.
//  The button-state check no longer warns at the start of a drag, where the
//  button is meant to be down, nor after a drag when the next tap is already
//  being held or a new click has begun.
//  v6.3: "Launch at Login" menu item. The app adds itself as a login item on
//  its first launch only; if the user turns it off, it stays off.
//
//  Threads: both event taps run on the main run loop, so they never run at
//  the same time as each other; the trackpad callback runs on its own thread.
//  Shared state is changed under @synchronized ([AppDelegate class]); the few
//  values read without the lock (dragging, holding, holdEnabled) are atomic.
//
//  Safety: a held mouse-up is sent when it has been held for kHoldMax
//  (checked every 30 ms on the main thread), and at once if a too-late touch,
//  a touch while typing or a second finger arrives, if macOS disables either
//  event tap, and when the app quits (also on killall). If the main thread
//  were blocked, the checks would wait too, but so would the event taps, and
//  macOS then disables them, which also sends the held mouse-up.
//  While a mouse-up is held, movement stays a plain move (no micro-drags).
//
#import "AppDelegate.h"
#import "MultiTouch.h"
#import <ApplicationServices/ApplicationServices.h>
#import <ServiceManagement/ServiceManagement.h>
#import <os/log.h>
#import <signal.h>
#import <stdatomic.h>

static NSString *const kVersion = @"6.3";

// Logging. Subsystem = the app's bundle identifier, category "gesture".
//   LOG_DEBUG    every tap and drag (live only: log stream --level debug)
//   LOG_INFO     tuning data (log show --info, kept in memory for a while)
//   LOG_PROBLEM  things worth knowing about (log show, stored on disk)
static os_log_t instaLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *subsystem = [[NSBundle mainBundle] bundleIdentifier] ?: @"LiftDrop";
        log = os_log_create(subsystem.UTF8String, "gesture");
    });
    return log;
}
#define LOG_DEBUG(fmt, ...)   os_log_debug(instaLog(), fmt, ##__VA_ARGS__)
#define LOG_INFO(fmt, ...)    os_log_info(instaLog(), fmt, ##__VA_ARGS__)
#define LOG_PROBLEM(fmt, ...) os_log(instaLog(), fmt, ##__VA_ARGS__)

// Tuning. Trackpad positions are normalized (0...1), times are in seconds.
static const double kTapMaxDuration  = 0.20;   // a touch shorter than this can be a tap...
static const double kTapMaxMove      = 0.03;   // ...if it moved less than this
static const double kDoubleTapWindow = 0.15;   // second touch must start this soon after a tap
static const double kDragStartMove   = 0.015;  // second touch becomes a drag after moving this much (~2 mm)
static const double kTypingGuard     = 0.5;    // ignore touches that start this soon after a key press
static const double kPostDragGuard   = 0.15;   // no tap is counted this soon after a drag ended
static const double kPressMinDuration = 0.06;  // a real click held this long was a physical press, not a tap
static const double kHoldWindow      = 0.18;   // send a held mouse-up this long after it, if no second touch
static const double kHoldMax         = 0.5;    // never hold a mouse-up longer than this
static const double kHoldRecentTouch = 0.4;    // only hold if a trackpad touch began this recently
static const int64_t kHoldMarker     = 0x1D50; // user-data marker on events we re-send, so our own tap passes them
static const double kNoTap           = -100;

// Link opened by the "Donate" menu item (GitHub Sponsors, Ko-fi, PayPal.me, ...).
// Leave empty to hide the menu item.
static NSString *const kDonateURL = @"";

// Set once the app has added itself as a login item on its first launch.
static NSString *const kLoginItemSetUpKey = @"LoginItemSetUp";

typedef NS_ENUM(int, Phase) {
    PhaseIdle,           // no finger down
    PhaseFirstTouch,     // one finger down, may become a tap
    PhaseDragCandidate,  // touched again right after a tap, not yet a drag
    PhaseDragging,       // the button is down and we will release it on lift
    PhaseIgnore          // multi-finger or non-tap touch; wait for all fingers to lift
};

static Phase phase = PhaseIdle;
static double touchStart;
static double lastTapEnd = kNoTap;
static double lastDragEnd = kNoTap;
static double firstTouchWall = kNoTap;        // wall-clock start of the current/last touch
static double maxMove;
static mtPoint startPos;
static atomic_bool dragging;                  // our drag is in progress (read without the lock)

static CGEventRef heldUp;                     // the real mouse-up being held back, or NULL (lock only)
static atomic_bool holding;                   // heldUp != NULL, for reads without the lock
static atomic_bool holdEnabled;               // both event taps installed and enabled
static double heldWall;                       // when it was held
static CGPoint heldDownPoint;                 // mouse-down point of the click whose mouse-up is held
static double lastRealDownWall = kNoTap;     // wall-clock time of the last real mouse-down (main thread)
static int64_t lastRealDownClickState = 1;   // click count of the last real mouse-down (main thread)
static CGPoint lastRealDownPoint;             // where the last real mouse-down happened (main thread)

static CGEventSourceRef eventSource;
static CFMachPortRef moveTap;
static CFMachPortRef clickTap;                // HID-level tap on real mouse-downs and -ups
static CFArrayRef devices;

#pragma mark - Events

static void postMouse(CGEventType type, CGPoint location, int64_t dx, int64_t dy) {
    CGEventRef event = CGEventCreateMouseEvent(eventSource, type, location, kCGMouseButtonLeft);
    if (!event) return;
    CGEventSetIntegerValueField(event, kCGMouseEventClickState, 1);
    CGEventSetIntegerValueField(event, kCGMouseEventDeltaX, dx);
    CGEventSetIntegerValueField(event, kCGMouseEventDeltaY, dy);
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
}

static CGPoint cursorLocation(void) {
    static CGPoint last;                      // fallback: the last position read
    CGEventRef event = CGEventCreate(NULL);
    if (!event) return last;
    last = CGEventGetLocation(event);
    CFRelease(event);
    return last;
}

// What macOS currently believes about the left button (diagnostics).
// With expectUp, a button that is down is reported as a problem.
static void logButtonState(const char *when, bool expectUp) {
    bool session = CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft);
    bool hid = CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft);
    if (expectUp && (session || hid)) {
        LOG_PROBLEM("button state %{public}s: session=%{public}s hid=%{public}s <- STUCK?", when,
                    session ? "DOWN" : "up", hid ? "DOWN" : "up");
    } else {
        LOG_DEBUG("button state %{public}s: session=%{public}s hid=%{public}s", when,
                  session ? "DOWN" : "up", hid ? "DOWN" : "up");
    }
}

#pragma mark - Holding the mouse-up

// Call under @synchronized. Sends the held mouse-up now, at the current
// pointer position (so the pointer never jumps back), unless proxy is given:
// then it goes into the event stream right at our tap, ahead of what follows.
static void releaseHeldLocked(NSString *reason, CGEventTapProxy proxy) {
    if (!heldUp) return;
    CGEventRef e = heldUp;
    heldUp = NULL;
    atomic_store(&holding, false);
    CGEventSetIntegerValueField(e, kCGEventSourceUserData, kHoldMarker);
    if (proxy) {
        CGEventTapPostEvent(proxy, e);
    } else {
        CGEventSetLocation(e, cursorLocation());
        CGEventPost(kCGHIDEventTap, e);
    }
    LOG_DEBUG("HOLD released (%{public}@) after %.0f ms", reason, (CFAbsoluteTimeGetCurrent() - heldWall) * 1000);
    CFRelease(e);
}

// Call under @synchronized. The drag takes over: the held mouse-up is never sent.
static void dropHeldLocked(void) {
    if (!heldUp) return;
    CFRelease(heldUp);
    heldUp = NULL;
    atomic_store(&holding, false);
}

// Watches the held mouse-up every 30 ms until it is gone.
static void scheduleHoldCheck(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.03 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        @synchronized ([AppDelegate class]) {
            if (!heldUp) return;
            double age = CFAbsoluteTimeGetCurrent() - heldWall;
            if (age > kHoldMax) {
                LOG_PROBLEM("safety limit: held mouse-up sent after %.0f ms", age * 1000);
                releaseHeldLocked(@"safety limit", NULL);
                if (phase == PhaseDragCandidate) phase = PhaseIgnore;
                return;
            }
            if (age > kHoldWindow && phase != PhaseDragCandidate) {
                releaseHeldLocked(@"no second touch -> plain click", NULL);
                return;
            }
        }
        scheduleHoldCheck();
    });
}

// Call under @synchronized. The second touch moved: the real mouse-down of the
// first tap becomes the start of the drag.
static void startHeldDragLocked(void) {
    dropHeldLocked();
    atomic_store(&dragging, true);
    phase = PhaseDragging;
    CGPoint now = cursorLocation();
    // First a drag event exactly on the mouse-down point, so the drag starts
    // there even in apps that take the first drag event as the start; then
    // straight to the pointer.
    postMouse(kCGEventLeftMouseDragged, heldDownPoint, 0, 0);
    postMouse(kCGEventLeftMouseDragged, now, 0, 0);
    logButtonState("at HOLD DRAG GO (DOWN expected)", false);
    LOG_DEBUG("HOLD DRAG GO: mouse-down at (%.0f,%.0f), pointer now at (%.0f,%.0f), %.0f px apart",
          heldDownPoint.x, heldDownPoint.y, now.x, now.y,
          hypot(now.x - heldDownPoint.x, now.y - heldDownPoint.y));
}

#pragma mark - Event taps

// Holding a mouse-up is only safe while both taps exist and are enabled: the
// move tap keeps movement a plain move while the button is held.
static void updateHoldEnabled(void) {
    bool ok = moveTap && clickTap && CGEventTapIsEnabled(moveTap) && CGEventTapIsEnabled(clickTap);
    atomic_store(&holdEnabled, ok);
}

// Session-level tap on pointer movement. While a mouse-up is held, macOS may
// see the button as down: movement stays a plain move until a drag really
// starts. During our drag, plain moves are turned into drag events.
static CGEventRef moveTapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        // Without this tap a held mouse-up is not safe: send it first.
        @synchronized ([AppDelegate class]) {
            releaseHeldLocked(@"move tap was disabled", NULL);
        }
        CGEventTapEnable(moveTap, true);
        updateHoldEnabled();
        LOG_PROBLEM("move tap disabled by macOS (%{public}s), re-enabled%{public}s%{public}s",
              type == kCGEventTapDisabledByTimeout ? "timeout" : "user input",
              atomic_load(&dragging) ? " DURING A DRAG" : "",
              atomic_load(&holdEnabled) ? "" : " - FAILED, no holding");
        return event;
    }
    if (type == kCGEventLeftMouseDragged) {
        if (atomic_load(&holding) && !atomic_load(&dragging)) CGEventSetType(event, kCGEventMouseMoved);
        return event;
    }
    if (type == kCGEventMouseMoved && atomic_load(&dragging)) {
        CGEventSetType(event, kCGEventLeftMouseDragged);
        CGEventSetIntegerValueField(event, kCGMouseEventButtonNumber, kCGMouseButtonLeft);
    }
    return event;
}

static void installMoveTap(void) {
    moveTap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                               CGEventMaskBit(kCGEventMouseMoved) | CGEventMaskBit(kCGEventLeftMouseDragged),
                               moveTapCallback, NULL);
    if (!moveTap) {
        LOG_PROBLEM("Could not create move tap; is Accessibility permission granted?");
        return;
    }
    CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, moveTap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
    CFRelease(source);
}

// HID-level tap on real clicks (trackpad tap or press, or a mouse), where they
// enter the system, before anything else can consume them. Real clicks have
// source pid 0; our own posted ones do not and pass untouched. Holds back the
// mouse-up of a trackpad tap, and sends it right before the next real
// mouse-down (double-click, press).
static CGEventRef clickTapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        @synchronized ([AppDelegate class]) {
            releaseHeldLocked(@"click tap was disabled", NULL);
        }
        CGEventTapEnable(clickTap, true);
        updateHoldEnabled();
        LOG_PROBLEM("click tap disabled by macOS (%{public}s), re-enabled%{public}s",
              type == kCGEventTapDisabledByTimeout ? "timeout" : "user input",
              atomic_load(&holdEnabled) ? "" : " - FAILED, no holding");
        return event;
    }
    if (CGEventGetIntegerValueField(event, kCGEventSourceUserData) == kHoldMarker) return event; // re-sent by us
    if (CGEventGetIntegerValueField(event, kCGEventSourceUnixProcessID) != 0) return event;      // posted by a program

    double now = CFAbsoluteTimeGetCurrent();
    if (type == kCGEventLeftMouseDown) {
        lastRealDownWall = now;
        lastRealDownClickState = CGEventGetIntegerValueField(event, kCGMouseEventClickState);
        lastRealDownPoint = CGEventGetLocation(event);
        @synchronized ([AppDelegate class]) {
            if (heldUp) {
                // Double-click or press: the first click must be complete
                // before this one. Send both, in order, right here.
                releaseHeldLocked([NSString stringWithFormat:@"next real mouse-down, click %lld",
                                   lastRealDownClickState], proxy);
                CGEventRef down = CGEventCreateCopy(event);
                if (!down) return event;
                CGEventSetIntegerValueField(down, kCGEventSourceUserData, kHoldMarker);
                CGEventTapPostEvent(proxy, down);
                CFRelease(down);
                return NULL;
            }
        }
        return event;
    }
    if (type == kCGEventLeftMouseUp) {
        double clickLength = now - lastRealDownWall;
        @synchronized ([AppDelegate class]) {
            // Meant for the instantaneous click of a trackpad tap: a short
            // real click (not a physical press, not the second click of a
            // double-click) right after a trackpad touch began. The device is
            // not known, so a quick mouse click within kHoldRecentTouch of
            // touching the trackpad is also held, and simply sent after
            // kHoldWindow (a slightly delayed click). Nothing is held unless
            // both taps are working.
            bool trackpadTap = now - firstTouchWall < kHoldRecentTouch;
            if (atomic_load(&holdEnabled) && CGEventTapIsEnabled(moveTap) &&
                !heldUp && !atomic_load(&dragging) && trackpadTap && clickLength < kPressMinDuration &&
                lastRealDownClickState < 2) {
                heldUp = CGEventCreateCopy(event);
                if (!heldUp) return event;
                atomic_store(&holding, true);
                heldWall = now;
                heldDownPoint = lastRealDownPoint;
                LOG_DEBUG("HOLD mouse-up of tap (click %.0f ms), mouse-down at (%.0f,%.0f)", clickLength * 1000,
                      heldDownPoint.x, heldDownPoint.y);
                scheduleHoldCheck();
                return NULL;
            }
        }
        return event;
    }
    return event;
}

static void installClickTap(void) {
    clickTap = CGEventTapCreate(kCGHIDEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                                CGEventMaskBit(kCGEventLeftMouseDown) | CGEventMaskBit(kCGEventLeftMouseUp),
                                clickTapCallback, NULL);
    if (!clickTap) {
        LOG_PROBLEM("Could not create click tap; no drags possible. Is Accessibility permission granted?");
        return;
    }
    CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, clickTap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
    CFRelease(source);
}

#pragma mark - Gesture detection

static int touchCallback(MTDeviceRef device, Finger *data, int nFingers, double timestamp, int frame) {
    // nFingers also includes hovering/lingering fingers; only count real contact
    // (state 4 = making touch, 5 = touching).
    int touching = 0;
    Finger *first = NULL;
    for (int i = 0; i < nFingers; i++) {
        if (data[i].state == 4 || data[i].state == 5) {
            if (!first) first = &data[i];
            touching++;
        }
    }

    @synchronized ([AppDelegate class]) {
        if (first && (phase == PhaseFirstTouch || phase == PhaseDragCandidate)) {
            float dx = first->normalized.pos.x - startPos.x;
            float dy = first->normalized.pos.y - startPos.y;
            maxMove = MAX(maxMove, sqrt(dx * dx + dy * dy));
        }

        // Any second finger cancels a tap or drag start.
        if (touching > 1 && phase != PhaseDragging) {
            releaseHeldLocked(@"second finger", NULL);
            lastTapEnd = kNoTap;
            phase = PhaseIgnore;
            return 0;
        }

        switch (phase) {
            case PhaseIdle:
                if (touching == 1) {
                    // A touch that starts while typing is almost certainly accidental.
                    if (CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateHIDSystemState,
                                                               kCGEventKeyDown) < kTypingGuard) {
                        releaseHeldLocked(@"touch while typing", NULL);
                        lastTapEnd = kNoTap;
                        phase = PhaseIgnore;
                        break;
                    }
                    touchStart = timestamp;
                    firstTouchWall = CFAbsoluteTimeGetCurrent();
                    startPos = first->normalized.pos;
                    maxMove = 0;
                    phase = (timestamp - lastTapEnd < kDoubleTapWindow) ? PhaseDragCandidate : PhaseFirstTouch;
                    if (phase == PhaseDragCandidate) {
                        CGPoint p = cursorLocation();
                        LOG_DEBUG("touch2 after %.3f s -> CANDIDATE (mouse-up %{public}s), pointer at (%.0f,%.0f)",
                                  timestamp - lastTapEnd, heldUp ? "held" : "NOT held", p.x, p.y);
                    } else {
                        // Too late to be a double-tap drag: the tap was a plain click.
                        releaseHeldLocked(@"new touch, too late for a drag", NULL);
                        if (lastTapEnd != kNoTap && timestamp - lastTapEnd < 0.4) {
                            // Logged so the double-tap window can be tuned from real data.
                            LOG_INFO("touch2 after %.3f s -> too late, not a drag", timestamp - lastTapEnd);
                        }
                    }
                }
                break;

            case PhaseFirstTouch:
                if (touching == 0) {
                    BOOL isTap = timestamp - touchStart < kTapMaxDuration && maxMove < kTapMaxMove;
                    if (isTap && touchStart - lastDragEnd < kPostDragGuard) {
                        // The tail end of lifting after a drag, not a real tap.
                        LOG_DEBUG("tap ignored: %.3f s after drag end", touchStart - lastDragEnd);
                        isTap = NO;
                    }
                    lastTapEnd = isTap ? timestamp : kNoTap;
                    phase = PhaseIdle;
                }
                break;

            case PhaseDragCandidate:
                if (touching == 0) {
                    // Plain double tap: macOS's second mouse-down sends the held
                    // mouse-up first (click tap); the hold check covers the case
                    // where macOS sends no second click.
                    LOG_DEBUG("second touch lifted without moving (double-click)");
                    lastTapEnd = kNoTap;
                    phase = PhaseIdle;
                } else if (maxMove > kDragStartMove) {
                    if (heldUp) {
                        startHeldDragLocked();
                    } else {
                        // No held tap click: palm (macOS made no click), a
                        // physical press, or the hold already ran out.
                        LOG_PROBLEM("no held tap click -> NOT a drag");
                        lastTapEnd = kNoTap;
                        phase = PhaseIgnore;
                    }
                }
                break;

            case PhaseDragging:
                if (touching == 0) {
                    postMouse(kCGEventLeftMouseUp, cursorLocation(), 0, 0);
                    atomic_store(&dragging, false);
                    lastTapEnd = kNoTap;
                    lastDragEnd = timestamp;
                    LOG_DEBUG("DRAG END");
                    phase = PhaseIdle;
                    // Diagnostics: the button should be up again shortly after,
                    // unless a new click has begun since (the next tap's
                    // mouse-up held, a new drag, a new real mouse-down).
                    double endWall = CFAbsoluteTimeGetCurrent();
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), ^{
                        bool newClick = atomic_load(&dragging) || atomic_load(&holding) ||
                                        lastRealDownWall > endWall;
                        logButtonState(newClick ? "200 ms after DRAG END (new click begun)"
                                                : "200 ms after DRAG END", !newClick);
                    });
                }
                break;

            case PhaseIgnore:
                if (touching == 0) phase = PhaseIdle;
                break;
        }
    }
    return 0;
}

static void startTouchTracking(void) {
    // MTDeviceCreateDefault() is unreliable on Apple Silicon; use every device.
    devices = MTDeviceCreateList();
    for (CFIndex i = 0; devices && i < CFArrayGetCount(devices); i++) {
        MTDeviceRef device = (MTDeviceRef)CFArrayGetValueAtIndex(devices, i);
        MTRegisterContactFrameCallback(device, touchCallback);
        MTDeviceStart(device, 0);
    }
}

#pragma mark - App

@interface AppDelegate () <NSMenuDelegate>
@property (strong) NSMenuItem *loginMenuItem;
@end

@implementation AppDelegate

- (void)awakeFromNib {
    self.statusBar = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSImage *icon = [NSImage imageNamed:@"StatusIcon"];
    icon.size = NSMakeSize(18, 18);
    icon.template = YES;
    self.statusBar.button.image = icon;

    self.statusBar.menu = _statusMenu;

    if (kDonateURL.length == 0) {
        NSInteger index = [_statusMenu indexOfItemWithTarget:self andAction:@selector(donate:)];
        if (index >= 0) {
            [_statusMenu removeItemAtIndex:index];
            if (index < _statusMenu.numberOfItems && _statusMenu.itemArray[index].isSeparatorItem) {
                [_statusMenu removeItemAtIndex:index]; // the separator that followed it
            }
        }
    }

    if (@available(macOS 13.0, *)) {
        self.loginMenuItem = [[NSMenuItem alloc] initWithTitle:@"Launch at Login"
                                                        action:@selector(toggleLaunchAtLogin:)
                                                 keyEquivalent:@""];
        self.loginMenuItem.target = self;
        [_statusMenu insertItem:self.loginMenuItem atIndex:0];
        [_statusMenu insertItem:[NSMenuItem separatorItem] atIndex:1];
        _statusMenu.delegate = self;
    }
}

#pragma mark - Launch at login

// On the very first launch, add the app as a login item (macOS shows a
// notification about it). Afterwards the user's choice in the menu is kept.
- (void)setUpLoginItem {
    if (@available(macOS 13.0, *)) {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        if ([defaults boolForKey:kLoginItemSetUpKey]) return;
        [defaults setBool:YES forKey:kLoginItemSetUpKey];
        SMAppService *service = [SMAppService mainAppService];
        if (service.status == SMAppServiceStatusEnabled) return;
        NSError *error = nil;
        if ([service registerAndReturnError:&error]) {
            LOG_PROBLEM("added as login item on first launch");
        } else {
            LOG_PROBLEM("could not add login item: %{public}@", error.localizedDescription);
        }
    }
}

- (IBAction)toggleLaunchAtLogin:(id)sender {
    if (@available(macOS 13.0, *)) {
        SMAppService *service = [SMAppService mainAppService];
        NSError *error = nil;
        if (service.status == SMAppServiceStatusEnabled) {
            if (![service unregisterAndReturnError:&error]) {
                LOG_PROBLEM("could not remove login item: %{public}@", error.localizedDescription);
            }
        } else if (service.status == SMAppServiceStatusRequiresApproval) {
            // Turned off in System Settings: only the user can turn it back on there.
            [SMAppService openSystemSettingsLoginItems];
        } else if (![service registerAndReturnError:&error]) {
            LOG_PROBLEM("could not add login item: %{public}@", error.localizedDescription);
            if (service.status == SMAppServiceStatusRequiresApproval) [SMAppService openSystemSettingsLoginItems];
        }
    }
}

// Shows the current login item state each time the menu opens (it can also
// be changed in System Settings).
- (void)menuNeedsUpdate:(NSMenu *)menu {
    if (@available(macOS 13.0, *)) {
        self.loginMenuItem.state = [SMAppService mainAppService].status == SMAppServiceStatusEnabled
                                       ? NSControlStateValueOn : NSControlStateValueOff;
    }
}

- (IBAction)donate:(id)sender {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:kDonateURL]];
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    // Prompts for Accessibility permission, needed to post events and run the taps.
    NSDictionary *options = @{ (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES };
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)options);

    eventSource = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    installMoveTap();
    installClickTap();
    updateHoldEnabled();

    // killall sends SIGTERM, which skips applicationWillTerminate: send a held
    // mouse-up before quitting so the button is never left down.
    signal(SIGTERM, SIG_IGN);
    static dispatch_source_t termSource;
    termSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(termSource, ^{
        @synchronized ([AppDelegate class]) {
            releaseHeldLocked(@"app quitting (SIGTERM)", NULL);
        }
        exit(0);
    });
    dispatch_resume(termSource);

    startTouchTracking();
    [self setUpLoginItem];
    LOG_PROBLEM("LiftDrop v%{public}@ started, click tap %{public}s, move tap %{public}s, holding %{public}s",
                kVersion, clickTap ? "ON" : "MISSING", moveTap ? "ON" : "MISSING",
                atomic_load(&holdEnabled) ? "ON" : "OFF (no drags)");
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    @synchronized ([AppDelegate class]) {
        releaseHeldLocked(@"app quitting", NULL);
    }
}

@end
