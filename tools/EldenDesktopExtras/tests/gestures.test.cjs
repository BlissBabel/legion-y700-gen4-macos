// SPDX-License-Identifier: BSD-2-Clause-Patent
'use strict'
const fs = require('node:fs')
const path = require('node:path')
const vm = require('node:vm')
const assert = require('node:assert/strict')

const root = path.join(__dirname, '..')
const context = vm.createContext({ ObjC: { import() {} } })
function load(name, end) {
    const file = fs.readFileSync(path.join(root, name + '.js'), 'utf8')
    const marker = file.indexOf(end)
    assert.ok(marker > 0, name + '.js 缺少加载边界')
    vm.runInContext(file.slice(0, marker), context, { filename: name + '.js' })
}
load('Gestures', 'var scaleTimeout')
load('tablet', 'function gesturePrefs()')
const core = context.core

let passed = 0
function check(name, fn) {
    fn()
    passed += 1
    console.log('ok ' + passed + ' - ' + name)
}

check('nine gesture inputs', () => assert.equal(core.items.length, 9))
check('eleven actions and Chinese label round-trip', () => {
    assert.equal(core.actions.length, 11)
    for (const [id, label] of core.actions) {
        assert.equal(core.actionLabel(id), label)
        assert.equal(core.actionIdByLabel(label), id)
    }
})
check('three inner-display scales and default fallback', () => {
    assert.deepEqual(Array.from(core.scales, item => item.percent), [200, 225, 250])
    const fallback = core.defaults()
    assert.equal(fallback.gesture.items.up, 'desktop')
    assert.equal(fallback.gesture.items.hold, 'shelf')
    assert.equal(fallback.gesture.items.switcher, 'switcher')
    assert.equal(fallback.gesture.enabled, true)
})
check('empty and invalid JSON fall back safely', () => {
    assert.equal(core.parse('{').status, 'invalid')
    assert.equal(core.parse('').status, 'empty')
    assert.equal(core.parse('[]').status, 'invalid')
    assert.deepEqual(JSON.parse(JSON.stringify(core.parse('{').state)), JSON.parse(JSON.stringify(core.defaults())))
})
check('nine inputs x eleven actions serialize and parse compatibly', () => {
    const doc = core.defaults()
    doc.autoMaximize = false
    doc.libraryTouch = false
    for (const [item] of core.items) {
        for (const [action] of core.actions) {
            doc.gesture.items[item] = action
            const encoded = core.serialize(core.document(doc, { extension: true }))
            const read = context.parseGestureState(encoded)
            assert.equal(read.items[item], action)
            assert.equal(read.autoMaximize, false)
            assert.equal(read.libraryTouch, false)
            assert.equal(core.parse(encoded).document.extension, true)
        }
    }
})
check('unknown mappings fall back and null/false disable', () => {
    const parsed = core.parse(JSON.stringify({
        autoMaximize: false,
        libraryTouch: false,
        gesture: { enabled: false, items: { up: 'unknown', down: null, left: false, tap: 'pinyin' } }
    })).state
    assert.equal(parsed.autoMaximize, false)
    assert.equal(parsed.libraryTouch, false)
    assert.equal(parsed.gesture.enabled, false)
    assert.equal(parsed.gesture.items.up, 'desktop')
    assert.equal(parsed.gesture.items.down, 'none')
    assert.equal(parsed.gesture.items.left, 'none')
    assert.equal(parsed.gesture.items.tap, 'pinyin')
})
// Run the real window controller with a small, in-memory Accessibility model.
const tablet = fs.readFileSync(path.join(root, 'tablet.js'), 'utf8')
const start = tablet.indexOf('var windowTools=')
const end = tablet.indexOf('function gridMetrics(', start)
assert.ok(start >= 0 && end > start)
function corner(bundleIdentifier = 'example.app') {
    const button = { AXEnabled: true }
    const win = {
        AXSubrole: 'AXStandardWindow', AXMain: true, AXFullScreen: false,
        AXModal: false, AXCloseButton: button
    }
    const app = { processIdentifier: 1, bundleIdentifier, AXFocusedWindow: win }
    const notices = []
    const presses = []
    const api = Object.assign(value => value, {
        CFEqual: Object.is,
        AXUIElementPerformAction(target) {
            presses.push(target)
            return 0
        },
        AXUIElementIsAttributeSettable(target, key, writable) {
            writable[0] = true
            return 0
        },
        AXUIElementSetAttributeValue(target, key, value) {
            target[key] = value
            return 0
        }
    })
    const env = {
        $: api, ObjC: { unwrap: value => value?.valueOf() }, Ref: () => [],
        keyboardID: 'keyboard', workspace: { frontmostApplication: app },
        sleeping: false, locked: () => false, timer: () => ({}),
        axApp: () => app,
        // AX booleans are non-null objects even when they wrap false.
        axRead: (target, key) => typeof target[key] === 'boolean' ? Object(target[key]) : target[key],
        navigation: { notice: text => notices.push(text) }
    }
    vm.runInNewContext(tablet.slice(start, end), env)
    env.windowTools.capture()
    return { app, win, button, presses, notices, env, tools: env.windowTools }
}

check('corner close rechecks the original window after leaving full screen', () => {
    for (const switched of [false, true]) {
        const { win, app, button, presses, tools } = corner()
        win.AXFullScreen = true
        button.AXEnabled = false
        assert.equal(tools.perform('close'), true)
        assert.equal(win.AXFullScreen, false)
        assert.equal(presses.length, 0)
        button.AXEnabled = true
        if (switched) app.AXFocusedWindow = { ...win }
        tools.closeAfterFull()
        assert.deepEqual(presses, switched ? [] : [button])
    }
})

check('corner close aborts when focus changes during AXEnabled read', () => {
    for (const fullScreen of [false, true]) {
        for (const switchApp of [false, true]) {
            const { app, win, button, env, presses, tools } = corner()
            if (fullScreen) {
                win.AXFullScreen = true
                button.AXEnabled = false
                assert.equal(tools.perform('close'), true)
                button.AXEnabled = true
            }
            const read = env.axRead
            env.axRead = (target, key) => {
                if (key === 'AXEnabled') {
                    if (switchApp) env.workspace.frontmostApplication = { processIdentifier: 2 }
                    else app.AXFocusedWindow = { ...win }
                }
                return read(target, key)
            }
            if (fullScreen) tools.closeAfterFull()
            else assert.equal(tools.perform('close'), false)
            assert.equal(presses.length, 0)
        }
    }
})

check('QQ 7.0.6 login window minimizes without pressing close', () => {
    const { win, app, presses, notices, tools, env } = corner('com.tencent.qq')
    app.bundleURL = { path: 'QQ.app' }
    win.AXTitle = 'QQ'
    env.windowRect = () => ({ width: 320, height: 460 })
    env.$.NSBundle = {
        bundleWithPath: () => ({
            isNil: () => false,
            objectForInfoDictionaryKey: () => '7.0.6'
        })
    }
    assert.equal(tools.perform('close'), true)
    assert.equal(win.AXMinimized, true)
    assert.equal(presses.length, 0)
    assert.deepEqual(notices, ['QQ 已最小化'])
})
console.log('Verified ' + passed + ' gesture test groups; 9 inputs x 11 actions = 99 mapping round-trips')
