#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Exercise real AppKit controls with display changes and sensor access stubbed out.
set -euo pipefail
cd "$(dirname "$0")/.."
for role in gestures display color tone; do
    echo "$role"
    {
        echo "var eldenRole = '$role'"
        if [[ "$role" == gestures ]]; then
            sed 's/^function run()/function startPanel()/' Gestures.js
        else
            sed 's/^function run()/function startPanel()/' Display.js
            cat layout.js
            cat <<'STUBS'
function innerScreen(){return null}
function readLighting(){}
function screens(){return {display:0, mode:"inactive"}}
STUBS
        fi
        cat DesktopPanel.js
        cat <<'JXA'
function run() {
    var app = $.NSApplication.sharedApplication
    app.setActivationPolicy(1)
    var other = $.NSWindow.alloc.initWithContentRectStyleMaskBackingDefer($.NSMakeRect(0,0,50,50),7,2,false)
    other.releasedWhenClosed=false
    other.setFrameOrigin($.NSMakePoint(-3000,-3000))
    function assert(cond, name) {
        if (!cond) throw new Error(name+" visible="+win.isVisible+" key="+win.isKeyWindow+" level="+win.level)
    }
    startPanel()
    var views=win.contentView.subviews, n=Number(views.count)
    var pin=views.objectAtIndex(n-2), close=views.objectAtIndex(n-1)
    assert(win.isVisible && win.isKeyWindow,"initial key")
    assert(Number(win.animationBehavior) === Number($.NSWindowAnimationBehaviorNone),"instant dismissal")
    assert(Number(win.level) === Number($.NSNormalWindowLevel),"initial level")
    var parent = win.contentView, y = parent.bounds.size.height-24
    var drag = parent.hitTest($.NSMakePoint(120,y))
    assert(drag.isKindOfClass($.EldenPanelDragView.class),"drag area")
    assert(parent.hitTest($.NSMakePoint(353,y)).isEqual(pin),"pin hit")
    assert(parent.hitTest($.NSMakePoint(401,y)).isEqual(close),"close hit")
    var origin = win.frame.origin
    win.setFrameOrigin($.NSMakePoint(origin.x+12,origin.y+7))
    pin.performClick($())
    assert(Number(win.level) === Number($.NSFloatingWindowLevel),"pin")
    other.makeKeyAndOrderFront($())
    assert(win.isVisible && !win.isKeyWindow,"pinned remains")
    reopen()
    assert(win.isKeyWindow && win.isVisible && win.frame.origin.x === origin.x+12,"reopen")
    pin.performClick($())
    other.makeKeyAndOrderFront($())
    assert(!win.isVisible,"outside click")
    reopen()
    // A pending orderOut animation can hide a panel again after a quick reopen.
    $.NSRunLoop.currentRunLoop.runUntilDate($.NSDate.dateWithTimeIntervalSinceNow(0.3))
    assert(win.isKeyWindow && win.isVisible && win.frame.origin.x === origin.x+12,"reopen hidden")
    pin.performClick($())
    close.performClick($())
    assert(!win.isVisible && Number(win.level) === Number($.NSNormalWindowLevel),"close while pinned")
    reopen()
    win.performClose($())
    assert(!win.isVisible,"performClose")
    other.orderOut($())
    return "PASS key, pin, outside, unpin, reopen, position, explicit close"
}
JXA
    } | osascript -l JavaScript -
done
