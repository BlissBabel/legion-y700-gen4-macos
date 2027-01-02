// SPDX-License-Identifier: BSD-2-Clause-Patent
// Shared by the gesture, external display, color and tone applets.
var desktopPanel = (function() {
    var panel, pinButton, pinned = false
    var barHeight = 48
    var trackingMenu = false

    function updatePin() {
        panel.level = pinned ? $.NSFloatingWindowLevel : $.NSNormalWindowLevel
        pinButton.toolTip = pinned ? "取消置顶" : "置顶面板"
        pinButton.setAccessibilityLabel(pinButton.toolTip)
        pinButton.image = $.NSImage.imageWithSystemSymbolNameAccessibilityDescription(
            pinned ? "pin.fill" : "pin", pinButton.toolTip)
        pinButton.contentTintColor = pinned ? $.NSColor.systemBlueColor : $.NSColor.whiteColor
    }

    function show() {
        if (!panel) return
        if (!panel.screen || panel.screen.isNil()) panel.center
        panel.makeKeyAndOrderFront($())
        panel.orderFrontRegardless
    }

    function hide() {
        if (!panel || !panel.isVisible) return
        panel.orderOut($())
        if (pinned) {
            pinned = false
            updatePin()
        }
    }

    function dismiss() {
        if (!pinned && !trackingMenu && panel.isVisible) hide()
    }

    ObjC.registerSubclass({name:"EldenDesktopPanel", superclass:"NSPanel", methods:{
        "canBecomeKeyWindow":{types:["bool",[]],implementation:function(){ return true }},
        "dismissPanel:":method(dismiss),
        "menuBegan:":method(function(){ trackingMenu = true }),
        "menuEnded:":method(function(){ trackingMenu = false }),
        "closePanel:":method(hide),
        "performClose:":method(hide),
        "cancelOperation:":method(hide),
        "pinPanel:":method(function() {
            pinned = !pinned
            updatePin()
            show()
        })
    }})
    ObjC.registerSubclass({name:"EldenPanelDragView", superclass:"NSView", methods:{
        "acceptsFirstMouse:":{types:["bool",["id"]],implementation:function(){return true}},
        "mouseDown:":method(function(event){ panel.performWindowDragWithEvent(event) })
    }})

    function create(title, height) {
        panel = $.EldenDesktopPanel.alloc.initWithContentRectStyleMaskBackingDefer(
            $.NSMakeRect(0,0,430,height + barHeight),128,2,false)
        panel.releasedWhenClosed = false
        panel.animationBehavior = $.NSWindowAnimationBehaviorNone
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = 2 | 256
        panel.title = title
        glassWindow(panel,18)
        return panel
    }

    // Install after the applet has positioned its content. Only the title area drags.
    function attach() {
        var parent = panel.contentView
        var width = parent.bounds.size.width
        var y = parent.bounds.size.height - barHeight
        var title = $.NSTextField.labelWithString(panel.title)
        title.frame = $.NSMakeRect(18,y+11,width-130,24)
        title.font = $.NSFont.boldSystemFontOfSize(17)
        title.textColor = $.NSColor.whiteColor
        parent.addSubview(title)
        var drag = $.EldenPanelDragView.alloc.initWithFrame($.NSMakeRect(0,y,width-100,barHeight))
        parent.addSubview(drag)
        function button(x, selector) {
            var b = $.NSButton.buttonWithTitleTargetAction("",panel,selector)
            b.frame = $.NSMakeRect(x,y+2,46,44)
            b.bordered = false
            b.imagePosition = 1
            parent.addSubview(b)
            return b
        }
        pinButton = button(width-100, "pinPanel:")
        updatePin()
        var close = button(width-52, "closePanel:")
        close.toolTip = "关闭面板"
        close.setAccessibilityLabel(close.toolTip)
        close.image = $.NSImage.imageWithSystemSymbolNameAccessibilityDescription("xmark",close.toolTip)
        close.contentTintColor = $.NSColor.whiteColor
        close.keyEquivalent = "w"
        close.keyEquivalentModifierMask = $.NSEventModifierFlagCommand
        var center = $.NSNotificationCenter.defaultCenter
        center.addObserverSelectorNameObject(panel,"dismissPanel:",$.NSWindowDidResignKeyNotification,panel)
        center.addObserverSelectorNameObject(panel,"menuBegan:",$.NSMenuDidBeginTrackingNotification,$())
        center.addObserverSelectorNameObject(panel,"menuEnded:",$.NSMenuDidEndTrackingNotification,$())
        $.NSWorkspace.sharedWorkspace.notificationCenter.addObserverSelectorNameObject(
            panel,"closePanel:",$.NSWorkspaceScreensDidSleepNotification,$())
        $.NSDistributedNotificationCenter.defaultCenter.addObserverSelectorNameObject(
            panel,"closePanel:",$("com.apple.screenIsLocked"),$())
        panel.center
        show()
    }
    return {create:create, attach:attach, show:show}
})()
