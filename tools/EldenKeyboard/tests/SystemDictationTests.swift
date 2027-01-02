// SPDX-License-Identifier: BSD-2-Clause-Patent
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

@MainActor
private final class FakeSystemDictationBackend: SystemDictationBackend {
    var sessionDict: [String: Any]? = [
        kCGSessionOnConsoleKey as String: true,
        kCGSessionLoginDoneKey as String: true,
        "CGSSessionScreenIsLocked": false,
    ]
    var secureEventInput = false
    var focus: SystemDictationFocusState = .editable
    var editor: AXUIElement?
    var accessibilityTrusted = true
    var postEventTrusted = true
    var prefStatus: SystemDictationPreferenceStatus = .enabled
    var menuItemState: SystemDictationMenuState = .idle
    var menuStartEnabled = true
    var menuStartSucceeds = true
    var menuStopSucceeds = true
    var menuStartUncertain = false
    var menuStopUncertain = false
    var duringScan: (() -> Void)?
    var afterStart: (() -> Void)?
    var hotkey: DictationHotkeyAction? = .keyCombo(
        keyCode: CGKeyCode(kVK_ANSI_D),
        flagsRawValue: CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue
    )
    var postHotkeySucceeds = true
    var postEscapeSucceeds = true
    var events: [String] = []

    func currentSecurityContext(
        frontmostPID: pid_t?,
        frontmostBundleURL: URL?,
        modelSecure: Bool
    ) -> SystemDictationSecurityContext {
        var context = SystemDictationSecurityContext.from(
            sessionDict: sessionDict,
            secureEventInput: secureEventInput,
            modelSecure: modelSecure,
            focus: focus
        )
        context.editor = editor
        return context
    }

    func sessionSecurityContext(modelSecure: Bool, focus: SystemDictationFocusState) -> SystemDictationSecurityContext {
        SystemDictationSecurityContext.from(
            sessionDict: sessionDict,
            secureEventInput: secureEventInput,
            modelSecure: modelSecure,
            focus: focus
        )
    }

    func isAccessibilityTrusted() -> Bool { accessibilityTrusted }
    func isPostEventTrusted() -> Bool { postEventTrusted }
    func preferenceStatus() -> SystemDictationPreferenceStatus { prefStatus }

    func probeMenuState(pid: pid_t) async -> SystemDictationMenuState {
        menuItemState
    }

    func performMenuAction(
        pid: pid_t,
        allowStart: Bool,
        allowStop: Bool,
        prePressCheck: @escaping @MainActor (_ isStarting: Bool) -> Bool
    ) async -> SystemDictationMenuToggleOutcome {
        events.append("menu:scan:\(pid):start=\(allowStart):stop=\(allowStop)")
        duringScan?()
        switch menuItemState {
        case .active:
            guard allowStop, prePressCheck(false) else { return .unavailable }
            events.append("menu:stop:\(pid)")
            if menuStopUncertain {
                menuItemState = .idle
                return .uncertain(.stop)
            }
            return menuStopSucceeds ? .stopped : .unavailable
        case .idle:
            guard menuStartEnabled else { return .unavailable }
            if !allowStart { return .alreadyIdle }
            guard prePressCheck(true) else { return .unavailable }
            events.append("menu:start:\(pid)")
            afterStart?()
            if menuStartUncertain {
                menuItemState = .active
                return .uncertain(.start)
            }
            return menuStartSucceeds ? .started : .unavailable
        case .unknown:
            return .unavailable
        }
    }

    func resolveHotkey() -> DictationHotkeyAction? { hotkey }

    func postHotkey(
        _ action: DictationHotkeyAction,
        targetPID: pid_t,
        validate: @escaping @MainActor () -> Bool
    ) async -> Bool {
        guard validate() else { return false }
        switch action {
        case .keyCombo(let code, let flags):
            events.append("hotkey:combo:\(code):\(flags)")
        case .doubleTapModifier(let mod):
            events.append("hotkey:double:\(mod.keyCode):\(mod.flagRawValue)")
        }
        afterStart?()
        return postHotkeySucceeds
    }

    func postEscape(targetPID: pid_t, validate: @escaping @MainActor () -> Bool) async -> Bool {
        guard validate() else { return false }
        events.append("key:escape")
        return postEscapeSucceeds
    }
}

private final class FakeMenuNode: DictationMenuNode {
    let id: String
    let menuTitle: String?
    let menuRole: String?
    let isMenuEnabled: Bool
    private let children: [FakeMenuNode]
    var childrenAccessed = false

    init(
        id: String,
        title: String? = nil,
        role: String? = "AXMenuItem",
        enabled: Bool = true,
        children: [FakeMenuNode] = []
    ) {
        self.id = id
        self.menuTitle = title
        self.menuRole = role
        self.isMenuEnabled = enabled
        self.children = children
    }

    func menuChildren() -> [FakeMenuNode] {
        childrenAccessed = true
        return children
    }
}

private func checkVoiceEnginePreferences() throws {
    // 1. Legacy Typing.v2 JSON without voiceEngine decodes cleanly for localVoice = nil / false / true.
    let baseData = try JSONEncoder().encode(Preferences())
    let baseJSON = try JSONSerialization.jsonObject(with: baseData) as! [String: Any]

    func decodeCustom(voiceEngine: Any?, localVoice: Any?, extraHidden: [String]? = nil) throws -> Preferences {
        var copy = baseJSON
        if let voiceEngine {
            copy["voiceEngine"] = voiceEngine
        } else {
            copy.removeValue(forKey: "voiceEngine")
        }
        if let localVoice {
            copy["localVoice"] = localVoice
        } else {
            copy.removeValue(forKey: "localVoice")
        }
        if let extraHidden {
            copy["hidden"] = extraHidden
        }
        let encoded = try JSONSerialization.data(withJSONObject: copy)
        return try JSONDecoder().decode(Preferences.self, from: encoded)
    }

    let legacyNil = try decodeCustom(voiceEngine: nil, localVoice: nil)
    precondition(legacyNil.resolvedVoiceEngine == .doubao)
    precondition(legacyNil.voiceShortcut == .voice && legacyNil.voiceShortcut.isHold)
    precondition(legacyNil.voiceButtonTitle == "按住说")

    let legacyFalse = try decodeCustom(voiceEngine: nil, localVoice: false)
    precondition(legacyFalse.resolvedVoiceEngine == .doubao)
    precondition(legacyFalse.voiceButtonTitle == "按住说")

    let legacyTrue = try decodeCustom(voiceEngine: nil, localVoice: true)
    precondition(legacyTrue.resolvedVoiceEngine == .tinyASR)
    precondition(legacyTrue.voiceShortcut == .voice && legacyTrue.voiceShortcut.isHold)
    precondition(legacyTrue.voiceButtonTitle == "按住说")

    // 2. P2-3 forward compatibility: unknown/invalid voiceEngine falls back to nil without losing Typing.v2.
    let futureStringTiny = try decodeCustom(voiceEngine: "future_cloud_v9", localVoice: true, extraHidden: ["表情"])
    precondition(futureStringTiny.voiceEngine == nil)
    precondition(futureStringTiny.resolvedVoiceEngine == .tinyASR)
    precondition(futureStringTiny.hidden == ["表情"])

    let futureStringDoubao = try decodeCustom(voiceEngine: "future_cloud_v9", localVoice: false, extraHidden: ["Fn"])
    precondition(futureStringDoubao.voiceEngine == nil)
    precondition(futureStringDoubao.resolvedVoiceEngine == .doubao)
    precondition(futureStringDoubao.hidden == ["Fn"])

    let wrongType = try decodeCustom(voiceEngine: 42, localVoice: true)
    precondition(wrongType.voiceEngine == nil && wrongType.resolvedVoiceEngine == .tinyASR)

    let nullEngine = try decodeCustom(voiceEngine: NSNull(), localVoice: false)
    precondition(nullEngine.voiceEngine == nil && nullEngine.resolvedVoiceEngine == .doubao)

    // 3. Three-state round-trip, toolbar ID compatibility, and preservation of custom Doubao shortcut.
    var prefs = Preferences()
    var customDoubao = Shortcut.voice
    customDoubao.key = "Space"
    customDoubao.hold = false
    prefs.saveShortcut(customDoubao)
    precondition(prefs.voiceButtonTitle == "语音" && !prefs.voiceShortcut.isHold)
    precondition(prefs[showsTool: Shortcut.voice.id])

    prefs.resolvedVoiceEngine = .systemDictation
    precondition(prefs.voiceEngine == .systemDictation && prefs.localVoice == false)
    precondition(prefs.voiceShortcut.id == Shortcut.voice.id && prefs.voiceShortcut.isVoice)
    precondition(!prefs.voiceShortcut.isHold && prefs.voiceButtonTitle == "听写")
    precondition(prefs[showsTool: Shortcut.voice.id])

    prefs[showsTool: Shortcut.voice.id] = false
    let decodedSystem = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(prefs))
    precondition(decodedSystem.resolvedVoiceEngine == .systemDictation)
    precondition(decodedSystem.localVoice == false)
    precondition(decodedSystem.voice == customDoubao)
    precondition(!decodedSystem[showsTool: Shortcut.voice.id])
    precondition(decodedSystem.voiceShortcut == .systemDictation && !decodedSystem.voiceShortcut.isHold)
    precondition(decodedSystem.voiceButtonTitle == "听写")

    var switched = decodedSystem
    switched[showsTool: Shortcut.voice.id] = true
    switched.resolvedVoiceEngine = .tinyASR
    let decodedTiny = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(switched))
    precondition(decodedTiny.resolvedVoiceEngine == .tinyASR && decodedTiny.localVoice == true)
    precondition(decodedTiny.voiceShortcut.isHold && decodedTiny.voiceButtonTitle == "按住说")
    precondition(decodedTiny.voice == customDoubao)

    var backToDoubao = decodedTiny
    backToDoubao.resolvedVoiceEngine = .doubao
    let decodedDoubao = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(backToDoubao))
    precondition(decodedDoubao.resolvedVoiceEngine == .doubao && decodedDoubao.localVoice == false)
    precondition(decodedDoubao.voiceShortcut == customDoubao && decodedDoubao.voiceButtonTitle == "语音")
    print("PASS VoiceEngine Typing.v2 backward/forward compatibility and three-state preferences")
}

private func checkPreferenceSnapshotParsing() {
    let empty = SystemDictationPreferencesSnapshot.from(assistant: nil, hiToolbox: nil, speechPrefs: nil)
    precondition(empty.status == .unknown)

    // P0-2: Either assistant or speechPrefs == true means enabled (even if the other is false or autoEnable <= 0).
    let assistantOnSpeechOff = SystemDictationPreferencesSnapshot.from(
        assistant: [SystemDictationPreferencesSnapshot.assistantKey: true],
        hiToolbox: [SystemDictationPreferencesSnapshot.hiToolboxKey: 0],
        speechPrefs: [SystemDictationPreferencesSnapshot.speechPrefsKey: false]
    )
    precondition(assistantOnSpeechOff.status == .enabled)

    let assistantOffSpeechOn = SystemDictationPreferencesSnapshot.from(
        assistant: [SystemDictationPreferencesSnapshot.assistantKey: false],
        hiToolbox: [SystemDictationPreferencesSnapshot.hiToolboxKey: -1],
        speechPrefs: [SystemDictationPreferencesSnapshot.speechPrefsKey: true]
    )
    precondition(assistantOffSpeechOn.status == .enabled)

    // Disabled only when neither primary domain is true and at least one is explicitly false.
    let bothOff = SystemDictationPreferencesSnapshot.from(
        assistant: [SystemDictationPreferencesSnapshot.assistantKey: false],
        hiToolbox: [SystemDictationPreferencesSnapshot.hiToolboxKey: 1],
        speechPrefs: [SystemDictationPreferencesSnapshot.speechPrefsKey: false]
    )
    precondition(bothOff.status == .disabled)

    let assistantOffSpeechMissing = SystemDictationPreferencesSnapshot.from(
        assistant: [SystemDictationPreferencesSnapshot.assistantKey: false],
        hiToolbox: [SystemDictationPreferencesSnapshot.hiToolboxKey: 1],
        speechPrefs: nil
    )
    precondition(assistantOffSpeechMissing.status == .disabled)

    let speechOffAssistantMissing = SystemDictationPreferencesSnapshot.from(
        assistant: nil,
        hiToolbox: nil,
        speechPrefs: [SystemDictationPreferencesSnapshot.speechPrefsKey: "false"]
    )
    precondition(speechOffAssistantMissing.status == .disabled)

    // P0-2: AppleDictationAutoEnable > 0 is a positive hint; 0 or -1 must yield .unknown, NEVER .disabled.
    let hiToolboxPositive = SystemDictationPreferencesSnapshot.from(
        assistant: nil,
        hiToolbox: [SystemDictationPreferencesSnapshot.hiToolboxKey: 1],
        speechPrefs: nil
    )
    precondition(hiToolboxPositive.status == .enabled)

    let hiToolboxZero = SystemDictationPreferencesSnapshot.from(
        assistant: nil,
        hiToolbox: [SystemDictationPreferencesSnapshot.hiToolboxKey: 0],
        speechPrefs: nil
    )
    precondition(hiToolboxZero.hiToolboxAutoEnable == nil && hiToolboxZero.status == .unknown)

    let hiToolboxNegOne = SystemDictationPreferencesSnapshot.from(
        assistant: nil,
        hiToolbox: [SystemDictationPreferencesSnapshot.hiToolboxKey: -1],
        speechPrefs: nil
    )
    precondition(hiToolboxNegOne.hiToolboxAutoEnable == nil && hiToolboxNegOne.status == .unknown)

    let hiToolboxNegOneWithSpeechOn = SystemDictationPreferencesSnapshot.from(
        assistant: nil,
        hiToolbox: [SystemDictationPreferencesSnapshot.hiToolboxKey: -1],
        speechPrefs: [SystemDictationPreferencesSnapshot.speechPrefsKey: 1]
    )
    precondition(hiToolboxNegOneWithSpeechOn.status == .enabled)
    print("PASS SystemDictation preference snapshot multi-domain resolution (P0-2)")
}

private func checkHotkeyParsing() {
    let ctrlOptFlags = Int(CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue)
    let symbolicCombo: [String: Any] = [
        "164": [
            "enabled": true,
            "value": [
                "type": "standard",
                "parameters": [100, kVK_ANSI_D, ctrlOptFlags],
            ],
        ],
    ]
    let parsedCombo = SystemDictationHotkeyParser.parse(symbolicHotKeys: symbolicCombo, hiToolbox: nil)
    precondition(parsedCombo == .keyCombo(
        keyCode: CGKeyCode(kVK_ANSI_D),
        flagsRawValue: CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue
    ))

    let symbolicF5: [String: Any] = [
        "AppleSymbolicHotKeys": [
            "164": [
                "enabled": 1,
                "value": ["parameters": [65535, kVK_F5, 0]],
            ],
        ],
    ]
    precondition(
        SystemDictationHotkeyParser.parse(symbolicHotKeys: symbolicF5, hiToolbox: nil)
            == .keyCombo(keyCode: CGKeyCode(kVK_F5), flagsRawValue: 0)
    )

    // P0-3: type == "modifier" with 2 parameters (flags with device side bits).
    let rightCmdModifier: [String: Any] = [
        "164": [
            "enabled": true,
            "value": [
                "type": "modifier",
                "parameters": [
                    Int(CGEventFlags.maskCommand.rawValue | DictationModifierKey.deviceRightCommandMask),
                    2,
                ],
            ],
        ],
    ]
    precondition(
        SystemDictationHotkeyParser.parse(symbolicHotKeys: rightCmdModifier, hiToolbox: nil)
            == .doubleTapModifier(.rightCommand)
    )

    let rightCtrlModifier: [String: Any] = [
        "164": [
            "enabled": true,
            "value": [
                "type": "modifier",
                "parameters": [
                    Int(CGEventFlags.maskControl.rawValue | DictationModifierKey.deviceRightControlMask),
                    2,
                ],
            ],
        ],
    ]
    precondition(
        SystemDictationHotkeyParser.parse(symbolicHotKeys: rightCtrlModifier, hiToolbox: nil)
            == .doubleTapModifier(.rightControl)
    )

    let fnModifier: [String: Any] = [
        "164": [
            "enabled": true,
            "value": [
                "type": "modifier",
                "parameters": [Int(CGEventFlags.maskSecondaryFn.rawValue), 2],
            ],
        ],
    ]
    precondition(
        SystemDictationHotkeyParser.parse(symbolicHotKeys: fnModifier, hiToolbox: nil)
            == .doubleTapModifier(.function)
    )

    // Device-dependent flags included in DictationModifierKey.flagRawValue for left/right disambiguation.
    precondition((DictationModifierKey.control.flagRawValue & DictationModifierKey.deviceLeftControlMask) != 0)
    precondition((DictationModifierKey.rightControl.flagRawValue & DictationModifierKey.deviceRightControlMask) != 0)
    precondition((DictationModifierKey.command.flagRawValue & DictationModifierKey.deviceLeftCommandMask) != 0)
    precondition((DictationModifierKey.rightCommand.flagRawValue & DictationModifierKey.deviceRightCommandMask) != 0)
    precondition((DictationModifierKey.option.flagRawValue & DictationModifierKey.deviceLeftOptionMask) != 0)
    precondition((DictationModifierKey.rightOption.flagRawValue & DictationModifierKey.deviceRightOptionMask) != 0)

    let symbolicDoubleFn: [String: Any] = [
        "164": [
            "enabled": true,
            "value": ["parameters": [65535, 65535, Int(CGEventFlags.maskSecondaryFn.rawValue)]],
        ],
    ]
    precondition(
        SystemDictationHotkeyParser.parse(symbolicHotKeys: symbolicDoubleFn, hiToolbox: nil)
            == .doubleTapModifier(.function)
    )

    let disabledSymbolic: [String: Any] = [
        "164": [
            "enabled": false,
            "value": ["parameters": [100, kVK_ANSI_D, ctrlOptFlags]],
        ],
    ]
    precondition(SystemDictationHotkeyParser.parse(symbolicHotKeys: disabledSymbolic, hiToolbox: nil) == nil)

    // P0-3: CustomizedDictationHotKey parsed from AppleSpeechRecognition.prefs domain.
    precondition(
        SystemDictationHotkeyParser.parse(
            symbolicHotKeys: disabledSymbolic,
            hiToolbox: nil,
            speechPrefs: [
                SystemDictationHotkeyParser.customizedHotKeyName: [
                    "keyCode": kVK_ANSI_J,
                    "modifiers": Int(CGEventFlags.maskCommand.rawValue),
                ],
            ]
        ) == .keyCombo(keyCode: CGKeyCode(kVK_ANSI_J), flagsRawValue: CGEventFlags.maskCommand.rawValue)
    )

    // P0-3: HIToolbox AppleFnUsageType == 3 maps to double-tap Fn.
    precondition(
        SystemDictationHotkeyParser.parse(
            symbolicHotKeys: disabledSymbolic,
            hiToolbox: [SystemDictationHotkeyParser.fnUsageTypeKey: 3]
        ) == .doubleTapModifier(.function)
    )
    precondition(
        SystemDictationHotkeyParser.parse(
            symbolicHotKeys: disabledSymbolic,
            hiToolbox: [SystemDictationHotkeyParser.fnUsageTypeKey: 2]
        ) == nil
    )
    precondition(
        SystemDictationHotkeyParser.parse(
            symbolicHotKeys: disabledSymbolic,
            hiToolbox: ["AppleDictationHotKey": "doubleControl"]
        ) == .doubleTapModifier(.control)
    )
    print("PASS SystemDictation symbolic type=modifier, speechPrefs CustomizedDictationHotKey and AppleFnUsageType=3 (P0-3)")
}

private func checkMenuTitleMatchingAndScanner() {
    for title in ["开始听写", "开始听写…", "开始听写...", "開始聽寫…", "Start Dictation", "Start Dictation…", "Start Dictation...", "听写…", "聽寫", "Dictation"] {
        precondition(SystemDictationMenuMatcher.classify(title: title) == .start, "expected .start for \(title)")
    }
    for title in ["停止听写", "停止听写…", "停止聽寫", "Stop Dictation", "Stop Dictation…"] {
        precondition(SystemDictationMenuMatcher.classify(title: title) == .stop, "expected .stop for \(title)")
    }
    for ignored in ["", "听写设置…", "聽寫設定", "Dictation Settings…", "Keyboard Preferences", "复制", "Edit"] {
        precondition(SystemDictationMenuMatcher.classify(title: ignored) == nil, "expected nil for \(ignored)")
    }
    precondition(SystemDictationMenuMatcher.isEditMenuTitle("编辑"))
    precondition(SystemDictationMenuMatcher.isEditMenuTitle("編輯"))
    precondition(SystemDictationMenuMatcher.isEditMenuTitle("Edit"))
    precondition(!SystemDictationMenuMatcher.isEditMenuTitle("文件"))

    // P0-1: Only Edit menu is inspected; unrelated menu bar items are never expanded (avoids menuNeedsUpdate:).
    let topUnrelated = FakeMenuNode(id: "copy", title: "复制")
    let bottomStart = FakeMenuNode(id: "start", title: "开始听写…")
    let bottomEmoji = FakeMenuNode(id: "emoji", title: "表情与符号")
    let editMenu = FakeMenuNode(id: "edit-menu", role: "AXMenu", children: [topUnrelated, bottomStart, bottomEmoji])
    let fileBarItem = FakeMenuNode(id: "file-bar", title: "文件", role: "AXMenuBarItem", children: [
        FakeMenuNode(id: "file-menu", role: "AXMenu", children: [FakeMenuNode(id: "wrong", title: "开始听写…")]),
    ])
    let editBarItem = FakeMenuNode(id: "edit-bar", title: "编辑", role: "AXMenuBarItem", children: [editMenu])
    let windowBarItem = FakeMenuNode(id: "win-bar", title: "窗口", role: "AXMenuBarItem", children: [
        FakeMenuNode(id: "win-menu", role: "AXMenu", children: []),
    ])
    let appleBarItem = FakeMenuNode(id: "apple", title: "Apple", role: "AXMenuBarItem", children: [])
    let appBarItem = FakeMenuNode(id: "app-bar", title: "备忘录", role: "AXMenuBarItem", children: [
        FakeMenuNode(id: "app-menu", role: "AXMenu", children: []),
    ])

    var titleBudget = 2
    let expired = SystemDictationMenuScanner.targetEditBarItem(in: [appleBarItem, appBarItem, fileBarItem, editBarItem]) {
        titleBudget -= 1
        return titleBudget < 0
    }
    precondition(expired == nil && titleBudget == -1)
    let found = SystemDictationMenuScanner.findDictationItem(in: [appleBarItem, appBarItem, fileBarItem, editBarItem, windowBarItem])
    precondition(found?.node.id == "start" && found?.action == .start && found?.enabled == true)
    precondition(!appBarItem.childrenAccessed && !fileBarItem.childrenAccessed && !windowBarItem.childrenAccessed)
    // Reverse leaf scan stops at bottomStart without even touching topUnrelated's children.
    precondition(!topUnrelated.childrenAccessed)

    // P2: Non-zh/en fallback prefers barItems[3] ([0] Apple, [1] App, [2] File, [3] Edit); barItems[4+] untouched.
    let localizedApp = FakeMenuNode(id: "bar1", title: "Notizen", role: "AXMenuBarItem", children: [
        FakeMenuNode(id: "l-app-menu", role: "AXMenu", children: []),
    ])
    let localizedFile = FakeMenuNode(id: "bar2", title: "Ablage", role: "AXMenuBarItem", children: [
        FakeMenuNode(id: "l-file-menu", role: "AXMenu", children: [FakeMenuNode(id: "wrong-file", title: "Start Dictation")]),
    ])
    let localizedEdit = FakeMenuNode(id: "bar3", title: "Bearbeiten", role: "AXMenuBarItem", children: [editMenu])
    let bar4 = FakeMenuNode(id: "bar4", title: "Darstellung", role: "AXMenuBarItem", children: [
        FakeMenuNode(id: "view-menu", role: "AXMenu", children: [FakeMenuNode(id: "never", title: "Start Dictation")]),
    ])
    let fallbackMatch = SystemDictationMenuScanner.findDictationItem(in: [appleBarItem, localizedApp, localizedFile, localizedEdit, bar4])
    precondition(fallbackMatch?.node.id == "start" && !localizedFile.childrenAccessed && !bar4.childrenAccessed)

    // Fallback uses barItems[2] only when the menu bar has exactly 3 items.
    let compactEdit = FakeMenuNode(id: "compact-bar2", title: "Bearbeiten", role: "AXMenuBarItem", children: [editMenu])
    let compactMatch = SystemDictationMenuScanner.findDictationItem(in: [appleBarItem, localizedApp, compactEdit])
    precondition(compactMatch?.node.id == "start")

    // P1-4: A parent item titled "听写" owning an AXMenu submenu is NOT returned as a clickable leaf; descend instead.
    let nestedLeaf = FakeMenuNode(id: "nested-start", title: "开始听写…")
    let nestedSubmenu = FakeMenuNode(id: "dict-submenu", role: "AXMenu", children: [nestedLeaf])
    let parentWithSubmenu = FakeMenuNode(id: "parent-dict", title: "听写", role: "AXMenuItem", children: [nestedSubmenu])
    let parentEditMenu = FakeMenuNode(id: "parent-edit-menu", role: "AXMenu", children: [parentWithSubmenu])
    let parentEditBar = FakeMenuNode(id: "parent-edit-bar", title: "Edit", role: "AXMenuBarItem", children: [parentEditMenu])
    let nestedMatch = SystemDictationMenuScanner.findDictationItem(in: [appleBarItem, parentEditBar])
    precondition(nestedMatch?.node.id == "nested-start" && nestedMatch?.action == .start)
    print("PASS SystemDictation AX menu title matching, Edit-only reverse scan and submenu descent (P0-1, P1-4)")
}

private func checkSecurityGates() {
    let unlockedDict: [String: Any] = [
        kCGSessionOnConsoleKey as String: true,
        kCGSessionLoginDoneKey as String: true,
        "CGSSessionScreenIsLocked": false,
    ]
    let valid = SystemDictationSecurityContext.from(
        sessionDict: unlockedDict, secureEventInput: false, modelSecure: false, focus: .editable
    )
    precondition(
        SystemDictationGate.checkStart(
            security: valid, accessibilityTrusted: true, preferenceStatus: .enabled, hasFrontmostTarget: true
        ) == nil
    )

    // P1-2: Strict fail-closed session dictionary checks (missing onConsole / loginDone must reject).
    let missingOnConsole = SystemDictationSecurityContext.from(
        sessionDict: [kCGSessionLoginDoneKey as String: true],
        secureEventInput: false, modelSecure: false, focus: .editable
    )
    precondition(SystemDictationGate.checkSecurity(missingOnConsole) == .lockedOrInactiveSession)

    let missingLoginDone = SystemDictationSecurityContext.from(
        sessionDict: [kCGSessionOnConsoleKey as String: true],
        secureEventInput: false, modelSecure: false, focus: .editable
    )
    precondition(SystemDictationGate.checkSecurity(missingLoginDone) == .lockedOrInactiveSession)

    let emptySessionDict = SystemDictationSecurityContext.from(
        sessionDict: [:],
        secureEventInput: false, modelSecure: false, focus: .editable
    )
    precondition(SystemDictationGate.checkSecurity(emptySessionDict) == .lockedOrInactiveSession)

    let nilSession = SystemDictationSecurityContext.from(
        sessionDict: nil, secureEventInput: false, modelSecure: false, focus: .editable
    )
    precondition(SystemDictationGate.checkSecurity(nilSession) == .lockedOrInactiveSession)

    let locked = SystemDictationSecurityContext.from(
        sessionDict: [
            kCGSessionOnConsoleKey as String: true,
            kCGSessionLoginDoneKey as String: true,
            "CGSSessionScreenIsLocked": true,
        ],
        secureEventInput: false, modelSecure: false, focus: .editable
    )
    precondition(SystemDictationGate.checkSecurity(locked) == .lockedOrInactiveSession)

    let preLogin = SystemDictationSecurityContext.from(
        sessionDict: [
            kCGSessionOnConsoleKey as String: true,
            kCGSessionLoginDoneKey as String: false,
            "CGSSessionScreenIsLocked": false,
        ],
        secureEventInput: false, modelSecure: false, focus: .editable
    )
    precondition(SystemDictationGate.checkSecurity(preLogin) == .lockedOrInactiveSession)

    let offConsole = SystemDictationSecurityContext.from(
        sessionDict: [
            kCGSessionOnConsoleKey as String: false,
            kCGSessionLoginDoneKey as String: true,
            "CGSSessionScreenIsLocked": false,
        ],
        secureEventInput: false, modelSecure: false, focus: .editable
    )
    precondition(SystemDictationGate.checkSecurity(offConsole) == .lockedOrInactiveSession)

    let secureEvent = SystemDictationSecurityContext.from(
        sessionDict: unlockedDict, secureEventInput: true, modelSecure: false, focus: .editable
    )
    precondition(SystemDictationGate.checkSecurity(secureEvent) == .secureInputEnabled)

    let secureField = SystemDictationSecurityContext.from(
        sessionDict: unlockedDict, secureEventInput: false, modelSecure: false, focus: .secureField
    )
    precondition(SystemDictationGate.checkSecurity(secureField) == .secureTextField)

    let modelSecure = SystemDictationSecurityContext.from(
        sessionDict: unlockedDict, secureEventInput: false, modelSecure: true, focus: .editable
    )
    precondition(SystemDictationGate.checkSecurity(modelSecure) == .secureTextField)

    let noFocus = SystemDictationSecurityContext.from(
        sessionDict: unlockedDict, secureEventInput: false, modelSecure: false, focus: .nonEditable
    )
    precondition(
        SystemDictationGate.checkStart(
            security: noFocus, accessibilityTrusted: true, preferenceStatus: .enabled, hasFrontmostTarget: true
        ) == .noEditableFocus
    )
    precondition(
        SystemDictationGate.checkStart(
            security: valid, accessibilityTrusted: false, preferenceStatus: .enabled, hasFrontmostTarget: true
        ) == .missingAccessibility
    )
    precondition(
        SystemDictationGate.checkStart(
            security: valid, accessibilityTrusted: true, preferenceStatus: .disabled, hasFrontmostTarget: true
        ) == .dictationDisabled
    )
    precondition(
        SystemDictationGate.checkStart(
            security: valid, accessibilityTrusted: true, preferenceStatus: .unknown, hasFrontmostTarget: true
        ) == nil
    )

    // P2-1: Concise messages for 384pt nine-key top strip, no middot separator.
    precondition(SystemDictationMessages.notice(for: .lockedOrInactiveSession) == nil)
    precondition(SystemDictationMessages.notice(for: .secureInputEnabled) == nil)
    precondition(SystemDictationMessages.notice(for: .secureTextField) == nil)
    precondition(SystemDictationMessages.notice(for: .dictationDisabled) == "请先开启系统听写")
    precondition(SystemDictationMessages.notice(for: .missingAccessibility) == "请开启辅助功能")
    precondition(SystemDictationMessages.notice(for: .missingPostEventAccess) == "请开启事件发送权限")
    precondition(SystemDictationMessages.notice(for: .noEditableFocus) == "请先点输入框")
    precondition(SystemDictationMessages.notice(for: .triggerFailed) == "未能启动系统听写")
    for rejection in [
        SystemDictationRejection.dictationDisabled, .missingAccessibility,
        .missingPostEventAccess, .noEditableFocus, .triggerFailed, .stopFailed,
    ] {
        let msg = SystemDictationMessages.notice(for: rejection)!
        precondition(!msg.contains("·") && msg.count <= 10)
    }
    print("PASS SystemDictation fail-closed security gates and concise error messages (P1-2, P2-1)")
}

@MainActor
private func expectToggle(
    _ expected: SystemDictationState,
    controller: SystemDictationController,
    pid: pid_t,
    file: StaticString = #file,
    line: UInt = #line
) async {
    let actual = await controller.toggle(frontmostPID: pid, frontmostBundleURL: nil, modelSecure: false)
    precondition(actual == expected, "expected \(expected), got \(actual)", file: file, line: line)
}

@MainActor
private func checkControllerStateMachine() async {
    var clock: TimeInterval = 100
    let backend = FakeSystemDictationBackend()
    let controller = SystemDictationController(
        backend: backend,
        now: { clock },
        menuProbeInterval: 0.75,
        startupConfirmationWindow: 2.5
    )
    var notices: [String] = []
    var states: [SystemDictationState] = []
    controller.onNotice = { notices.append($0) }
    controller.onStateChanged = { states.append($0) }

    // 1. Primary path: single-pass AX menu start -> observed active -> AX menu stop -> idle.
    await expectToggle(.active(targetPID: 42, trigger: .menuItem), controller: controller, pid: 42)
    precondition(backend.events == ["menu:scan:42:start=true:stop=true", "menu:start:42"] && notices.isEmpty)
    precondition(controller.shouldProbeExternalMenu(for: 42) == nil)
    clock = 100.8
    let token1 = controller.shouldProbeExternalMenu(for: 42)
    precondition(token1 == controller.sessionToken)
    precondition(controller.shouldProbeExternalMenu(for: 42) == nil)
    backend.menuItemState = .active
    controller.syncExternalState(frontmostPID: 42, modelSecure: false, focus: .editable, sampledMenuState: .active, menuSampleToken: token1)
    precondition(controller.isActive)
    backend.events = []
    await expectToggle(.idle, controller: controller, pid: 42)
    precondition(backend.events == ["menu:scan:42:start=false:stop=true", "menu:stop:42"])
    precondition(states == [.active(targetPID: 42, trigger: .menuItem), .idle])

    // 1b. Stale background menu sample from an older session cannot corrupt a restarted session.
    backend.events = []
    backend.menuItemState = .idle
    clock = 150
    _ = await controller.toggle(frontmostPID: 42, frontmostBundleURL: nil, modelSecure: false)
    clock = 151
    let staleToken = controller.shouldProbeExternalMenu(for: 42)
    precondition(staleToken != nil)
    _ = await controller.toggle(frontmostPID: 42, frontmostBundleURL: nil, modelSecure: false)
    _ = await controller.toggle(frontmostPID: 42, frontmostBundleURL: nil, modelSecure: false)
    precondition(controller.isActive && controller.sessionToken != staleToken)
    controller.syncExternalState(frontmostPID: 42, modelSecure: false, focus: .editable, sampledMenuState: .active, menuSampleToken: staleToken)
    controller.syncExternalState(frontmostPID: 42, modelSecure: false, focus: .editable, sampledMenuState: .idle, menuSampleToken: controller.sessionToken)
    precondition(controller.isActive, "stale background menu sample must be ignored across session generations")
    _ = await controller.toggle(frontmostPID: 42, frontmostBundleURL: nil, modelSecure: false)
    precondition(!controller.isActive)

    // 2. Lazy AXTitle refresh: .idle is ignored only during the bounded startup confirmation window.
    backend.events = []
    backend.menuItemState = .idle
    clock = 200
    await expectToggle(.active(targetPID: 42, trigger: .menuItem), controller: controller, pid: 42)
    clock = 201.0
    controller.syncExternalState(frontmostPID: 42, modelSecure: false, focus: .editable, sampledMenuState: .idle)
    precondition(controller.isActive, "lazy menu refresh must be tolerated within the startup confirmation window")
    clock = 202.0
    controller.syncExternalState(frontmostPID: 42, modelSecure: false, focus: .editable, sampledMenuState: .idle)
    precondition(controller.isActive, "still inside the 2.5s startup confirmation window")
    clock = 203.5
    controller.syncExternalState(frontmostPID: 42, modelSecure: false, focus: .editable, sampledMenuState: .idle)
    precondition(!controller.isActive, "continuous .idle after the bounded window must reconcile to idle")
    // Once .active IS observed and then flips back to .idle, auto-reset immediately.
    clock = 210
    backend.menuItemState = .idle
    _ = await controller.toggle(frontmostPID: 42, frontmostBundleURL: nil, modelSecure: false)
    controller.syncExternalState(frontmostPID: 42, modelSecure: false, focus: .editable, sampledMenuState: .active)
    precondition(controller.isActive)
    controller.syncExternalState(frontmostPID: 42, modelSecure: false, focus: .editable, sampledMenuState: .idle)
    precondition(!controller.isActive)

    // 3. Unconfirmed menu-item session: tapping stop after native dictation ended must not restart it.
    backend.events = []
    backend.menuItemState = .idle
    clock = 300
    _ = await controller.toggle(frontmostPID: 42, frontmostBundleURL: nil, modelSecure: false)
    backend.events = []
    await expectToggle(.idle, controller: controller, pid: 42)
    precondition(backend.events == ["menu:scan:42:start=false:stop=true", "key:escape"])

    // 4. Hotkey-triggered unconfirmed session stops with stop-only Escape, never the toggle hotkey.
    let combo = DictationHotkeyAction.keyCombo(
        keyCode: CGKeyCode(kVK_ANSI_D),
        flagsRawValue: CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue
    )
    backend.events = []
    backend.hotkey = combo
    backend.menuItemState = .unknown
    clock = 400
    await expectToggle(.active(targetPID: 77, trigger: .hotkey(combo)), controller: controller, pid: 77)
    backend.events = []
    await expectToggle(.idle, controller: controller, pid: 77)
    precondition(backend.events == [
        "menu:scan:77:start=false:stop=true",
        "key:escape",
    ])

    // 4b. Disabled "Start Dictation" menu item falls back to hotkey on start; stop is stop-only.
    backend.events = []
    backend.menuItemState = .idle
    backend.menuStartEnabled = false
    clock = 420
    await expectToggle(.active(targetPID: 77, trigger: .hotkey(combo)), controller: controller, pid: 77)
    backend.events = []
    await expectToggle(.idle, controller: controller, pid: 77)
    precondition(backend.events == [
        "menu:scan:77:start=false:stop=true",
        "key:escape",
    ])

    // 4c. Enabled "Start Dictation" whose AXPress failed (fallback to hotkey) also uses stop-only Escape.
    backend.events = []
    backend.menuItemState = .idle
    backend.menuStartEnabled = true
    backend.menuStartSucceeds = false
    clock = 430
    await expectToggle(.active(targetPID: 77, trigger: .hotkey(combo)), controller: controller, pid: 77)
    backend.events = []
    await expectToggle(.idle, controller: controller, pid: 77)
    precondition(backend.events == [
        "menu:scan:77:start=false:stop=true",
        "key:escape",
    ])
    backend.menuStartSucceeds = true
    backend.menuItemState = .unknown

    // 4d. A confirmed hotkey session (menu .active was observed) can use the toggle stop.
    backend.events = []
    _ = await controller.toggle(frontmostPID: 77, frontmostBundleURL: nil, modelSecure: false)
    precondition(controller.isActive)
    backend.menuItemState = .active
    controller.syncExternalState(frontmostPID: 77, modelSecure: false, focus: .editable, sampledMenuState: .active)
    backend.events = []
    await expectToggle(.idle, controller: controller, pid: 77)
    precondition(backend.events == [
        "menu:scan:77:start=false:stop=true",
        "menu:stop:77",
    ])
    backend.menuItemState = .unknown

    // 5. Never send hotkey or Escape on stop when focus is non-editable or AX is untrusted.
    backend.events = []
    backend.focus = .editable
    _ = await controller.toggle(frontmostPID: 77, frontmostBundleURL: nil, modelSecure: false)
    precondition(controller.isActive)
    backend.events = []
    backend.focus = .nonEditable
    await expectToggle(.idle, controller: controller, pid: 77)
    precondition(backend.events == ["menu:scan:77:start=false:stop=true"])

    backend.focus = .editable
    _ = await controller.toggle(frontmostPID: 77, frontmostBundleURL: nil, modelSecure: false)
    backend.events = []
    backend.accessibilityTrusted = false
    await expectToggle(.active(targetPID: 77, trigger: .hotkey(combo)), controller: controller, pid: 77)
    precondition(backend.events.isEmpty)
    controller.cancelIfActiveWithoutStopping()
    backend.accessibilityTrusted = true

    // 6. syncExternalState resets when focus becomes .nonEditable and menu is not active.
    _ = await controller.toggle(frontmostPID: 77, frontmostBundleURL: nil, modelSecure: false)
    precondition(controller.isActive)
    controller.syncExternalState(frontmostPID: 77, modelSecure: false, focus: .nonEditable, sampledMenuState: nil)
    precondition(!controller.isActive)

    // 7. Even when preferences report .disabled, an already-active external dictation menu can still be stopped.
    backend.events = []
    notices = []
    backend.prefStatus = .disabled
    backend.menuItemState = .active
    await expectToggle(.idle, controller: controller, pid: 77)
    precondition(backend.events == ["menu:scan:77:start=false:stop=true", "menu:stop:77"] && notices.isEmpty)

    // 8. Disabled preference blocks starting when menu is idle.
    backend.events = []
    notices = []
    backend.menuItemState = .idle
    await expectToggle(.idle, controller: controller, pid: 77)
    precondition(backend.events == ["menu:scan:77:start=false:stop=true"])
    precondition(notices == ["请先开启系统听写"])

    // 9. Missing postEvent access, missing AX access, and non-editable focus notices.
    notices = []
    backend.prefStatus = .enabled
    backend.menuItemState = .unknown
    backend.postEventTrusted = false
    await expectToggle(.idle, controller: controller, pid: 77)
    precondition(notices == ["请开启事件发送权限"])
    backend.postEventTrusted = true

    notices = []
    backend.menuItemState = .idle
    backend.accessibilityTrusted = false
    await expectToggle(.idle, controller: controller, pid: 77)
    precondition(notices == ["请开启辅助功能"])

    notices = []
    backend.accessibilityTrusted = true
    backend.focus = .nonEditable
    await expectToggle(.idle, controller: controller, pid: 77)
    precondition(notices == ["请先点输入框"])

    // 10. Secure field / IsSecureEventInputEnabled / app switch never emit keys on reject or cancel.
    notices = []
    backend.events = []
    backend.focus = .secureField
    await expectToggle(.idle, controller: controller, pid: 77)
    precondition(backend.events.isEmpty && notices.isEmpty)

    backend.focus = .editable
    _ = await controller.toggle(frontmostPID: 77, frontmostBundleURL: nil, modelSecure: false)
    precondition(controller.isActive)
    backend.events = []
    backend.secureEventInput = true
    controller.syncExternalState(frontmostPID: 77, modelSecure: false, focus: .editable, sampledMenuState: nil)
    precondition(!controller.isActive && backend.events.isEmpty)
    backend.secureEventInput = false

    _ = await controller.toggle(frontmostPID: 77, frontmostBundleURL: nil, modelSecure: false)
    backend.events = []
    controller.syncExternalState(frontmostPID: 88, modelSecure: false, focus: .editable, sampledMenuState: nil)
    precondition(!controller.isActive && backend.events.isEmpty)

    // 11. cancelIfActive(stopIfSafe: true) uses one-pass AX stop.
    _ = await controller.toggle(frontmostPID: 77, frontmostBundleURL: nil, modelSecure: false)
    backend.events = []
    backend.menuItemState = .active
    await controller.cancelIfActive(stopIfSafe: true, frontmostPID: 77, modelSecure: false)
    precondition(!controller.isActive && backend.events == ["menu:scan:77:start=false:stop=true", "menu:stop:77"])

    // 12. P1: focus change during the background menu scan blocks the hotkey fallback.
    backend.events = []
    backend.menuItemState = .unknown
    backend.focus = .editable
    backend.duringScan = { backend.focus = .nonEditable }
    notices = []
    let blocked = await controller.toggle(frontmostPID: 77, frontmostBundleURL: nil, modelSecure: false)
    precondition(blocked == .idle && backend.events == ["menu:scan:77:start=true:stop=true"], "blocked=\(blocked) events=\(backend.events) notices=\(notices)")
    precondition(notices == ["未能启动系统听写"])
    backend.duringScan = nil
    backend.focus = .editable

    // 13. P1: external end / macOS 30s silence timeout resets an unconfirmed hotkey session.
    backend.events = []
    backend.menuItemState = .unknown
    clock = 500
    _ = await controller.toggle(frontmostPID: 77, frontmostBundleURL: nil, modelSecure: false)
    precondition(controller.isActive)
    clock = 532
    controller.syncExternalState(frontmostPID: 77, modelSecure: false, focus: .editable, sampledMenuState: .idle)
    precondition(!controller.isActive, "continuous .idle after the bounded startup window must reconcile to idle")

    // 14. P2: AXPress .cannotComplete is re-probed before deciding on a hotkey fallback.
    backend.events = []
    backend.menuItemState = .idle
    backend.menuStartUncertain = true
    clock = 540
    await expectToggle(.active(targetPID: 77, trigger: .menuItem), controller: controller, pid: 77)
    precondition(backend.events == ["menu:scan:77:start=true:stop=true", "menu:start:77"])
    backend.menuStartUncertain = false
    backend.menuItemState = .unknown
    backend.events = []
    backend.menuItemState = .active
    backend.menuStopUncertain = true
    await expectToggle(.idle, controller: controller, pid: 77)
    precondition(backend.events == ["menu:scan:77:start=false:stop=true", "menu:stop:77"])
    backend.menuStopUncertain = false
    backend.menuItemState = .unknown

    // 15. P2: cancelling an unconfirmed hotkey session sends stop-only Escape when AX is unavailable.
    backend.events = []
    clock = 560
    _ = await controller.toggle(frontmostPID: 77, frontmostBundleURL: nil, modelSecure: false)
    precondition(controller.isActive)
    backend.events = []
    backend.menuItemState = .unknown
    await controller.cancelIfActive(stopIfSafe: true, frontmostPID: 77, modelSecure: false)
    precondition(!controller.isActive && backend.events == [
        "menu:scan:77:start=false:stop=true",
        "key:escape",
    ])

    // 16. P2: a failed stop keeps the active indicator retryable instead of claiming idle.
    backend.events = []
    backend.menuItemState = .unknown
    clock = 570
    _ = await controller.toggle(frontmostPID: 77, frontmostBundleURL: nil, modelSecure: false)
    precondition(controller.isActive)
    backend.events = []
    notices = []
    backend.postEscapeSucceeds = false
    await expectToggle(.active(targetPID: 77, trigger: .hotkey(combo)), controller: controller, pid: 77)
    precondition(notices == ["未能结束系统听写"])
    backend.postEscapeSucceeds = true
    await expectToggle(.idle, controller: controller, pid: 77)

    // A hide during the menu scan must cancel both the AX press and the shortcut fallback.
    for menu in [SystemDictationMenuState.idle, .unknown] {
        backend.events = []
        backend.menuItemState = menu
        backend.duringScan = { controller.cancelIfActiveWithoutStopping() }
        await expectToggle(.idle, controller: controller, pid: 77)
        precondition(backend.events == ["menu:scan:77:start=true:stop=true"])
    }
    backend.duringScan = nil

    // A second editable field in the same process must not inherit the pending start.
    backend.menuItemState = .idle
    backend.events = []
    backend.editor = AXUIElementCreateApplication(77)
    backend.duringScan = { backend.editor = AXUIElementCreateApplication(78) }
    await expectToggle(.idle, controller: controller, pid: 77)
    precondition(backend.events == ["menu:scan:77:start=true:stop=true"])
    backend.duringScan = nil
    backend.editor = nil

    // An external session may stop successfully even when AXPress times out.
    backend.menuItemState = .active
    backend.menuStopUncertain = true
    backend.events = []
    await expectToggle(.idle, controller: controller, pid: 77)
    precondition(backend.events == ["menu:scan:77:start=true:stop=true", "menu:stop:77"])
    backend.menuStopUncertain = false

    // An AX menu action needs no PostEvent access. An unavailable stop must stay retryable.
    backend.postEventTrusted = false
    await expectToggle(.active(targetPID: 77, trigger: .menuItem), controller: controller, pid: 77)
    backend.menuItemState = .unknown
    await expectToggle(.active(targetPID: 77, trigger: .menuItem), controller: controller, pid: 77)
    backend.menuItemState = .active
    await expectToggle(.idle, controller: controller, pid: 77)
    precondition(backend.events.last == "menu:stop:77")
    backend.postEventTrusted = true

    // A previously active menu is no reason to send a second toggle after an external stop.
    backend.menuItemState = .unknown
    await expectToggle(.active(targetPID: 77, trigger: .hotkey(combo)), controller: controller, pid: 77)
    controller.syncExternalState(frontmostPID: 77, modelSecure: false, focus: .editable, sampledMenuState: .active)
    backend.events = []
    await expectToggle(.idle, controller: controller, pid: 77)
    precondition(backend.events == ["menu:scan:77:start=false:stop=true", "key:escape"])

    // A close after the request was sent must also settle a successful late start.
    for menu in [SystemDictationMenuState.idle, .unknown] {
        backend.menuItemState = menu
        backend.events = []
        backend.afterStart = {
            backend.menuItemState = .active
            controller.cancelPendingStart(stopIfStillFocused: 77)
        }
        await expectToggle(.idle, controller: controller, pid: 77)
        precondition(backend.events.last == "menu:stop:77")
    }
    backend.menuItemState = .idle
    backend.events = []
    backend.afterStart = {
        controller.cancelPendingStart(stopIfStillFocused: 77)
        backend.focus = .secureField
    }
    await expectToggle(.idle, controller: controller, pid: 77)
    precondition(backend.events.last == "menu:start:77")
    backend.afterStart = nil
    backend.focus = .editable

    await expectToggle(.active(targetPID: 77, trigger: .menuItem), controller: controller, pid: 77)
    backend.menuItemState = .active
    backend.focus = .nonEditable
    notices = []
    await expectToggle(.active(targetPID: 77, trigger: .menuItem), controller: controller, pid: 77)
    precondition(notices == ["未能结束系统听写"])
    controller.syncExternalState(frontmostPID: 77, modelSecure: false, focus: .nonEditable, sampledMenuState: nil)
    precondition(controller.isActive)
    backend.focus = .editable
    await expectToggle(.idle, controller: controller, pid: 77)

    // 17. System settings URL fallback chain.
    var openedURLs: [String] = []
    let opened = SystemDictationSettings.open { url in
        openedURLs.append(url.absoluteString)
        return openedURLs.count == 2
    }
    precondition(opened && openedURLs == Array(SystemDictationSettings.preferredURLStrings.prefix(2)))
    print("PASS SystemDictationController state machine, async validation, bounded startup sync, stop-only fallback and uncertain AXPress")
}

@MainActor
func checkSystemDictation() async throws {
    try checkVoiceEnginePreferences()
    checkPreferenceSnapshotParsing()
    checkHotkeyParsing()
    checkMenuTitleMatchingAndScanner()
    checkSecurityGates()
    await checkControllerStateMachine()
}
