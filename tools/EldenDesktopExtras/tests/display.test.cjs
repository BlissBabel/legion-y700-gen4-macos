// SPDX-License-Identifier: BSD-2-Clause-Patent
'use strict'
const assert = require('node:assert/strict')
const fs = require('node:fs')
const path = require('node:path')
const { test } = require('node:test')
const vm = require('node:vm')

function source(name) {
    return fs.readFileSync(path.join(__dirname, '..', name + '.js'), 'utf8')
}

function environment() {
    const $ = value => value
    const ObjC = { import() {}, bindFunction() {}, registerSubclass() {}, unwrap: $, castRefToObject: $ }
    const host = { running: true, name: 'EldenCenter', mode: 0 }
    $.NSHomeDirectory = () => ''
    $.NSRunningApplication = {
        runningApplicationsWithBundleIdentifier: id => ({ count: Number(host.running && id === 'org.elden.' + host.name) })
    }
    $.NSUserDefaults = { standardUserDefaults: {
        persistentDomainForName: id => ({
            isNil: () => false,
            objectForKey: key => {
                assert.equal(id, 'org.elden.' + host.name)
                assert.equal(key, 'ExternalDisplayMode')
                return host.mode
            }
        })
    } }
    return vm.createContext({ $, ObjC, host, Ref: () => [] })
}

test('only the running display controller can block layout and HiDPI transactions', () => {
    const ctx = environment()
    vm.runInContext(source('Display') + '\n' + source('layout'), ctx)
    const state = { display: 2, panel: 1, mode: 'extend' }
    let begins = 0
    ctx.$.CGDisplayIsOnline = () => true
    ctx.$.CGBeginDisplayConfiguration = () => { begins++; return 0 }
    ctx.$.CGSConfigureDisplayMode = ctx.$.CGCompleteDisplayConfiguration = () => 0
    ctx.screens = () => state
    ctx.rememberedPanel = () => 0
    ctx.rgba = () => 0
    ctx.layoutItems = ctx.layoutModes.map(() => ({ button: {}, plate: {}, icon: {}, text: {} }))
    ctx.layoutStatus = {}
    ctx.hdSwitch = {}
    ctx.externalLine = {}
    ctx.hdLine = {}
    ctx.externalScreen = () => ({ pixels: 3840, lines: 2160 })
    ctx.matchingMode = () => 1
    for (const name of ['EldenCenter', 'EldenStatus']) {
        ctx.host.name = name
        for (const mode of [1, 2]) {
            ctx.host.mode = mode
            ctx.layoutTrial = { mode: 'only' }
            ctx.layoutRefresh()
            assert.equal(ctx.layoutTrial, null)
            assert.ok(ctx.layoutItems.every(item => !item.button.enabled))
            assert.equal(ctx.hdSwitch.enabled, false)
            assert.ok(ctx.layoutStatus.stringValue.includes(name))
            assert.throws(() => ctx.layoutChange(state, 'only'), /双屏/)
            assert.throws(() => ctx.setExternalMode(2, 1), /双屏/)
        }
    }
    assert.equal(begins, 0)
    ctx.host.running = false
    ctx.layoutRefresh()
    assert.ok(ctx.layoutItems.every(item => item.button.enabled))
    assert.equal(ctx.hdSwitch.enabled, true)
    ctx.host.running = true
    ctx.host.mode = 0
    ctx.setExternalMode(2, 1)
    assert.equal(begins, 1)
})

function runGuard({ connected, active, mirror, owner, confirmed, wanted }) {
    const ctx = environment()
    vm.runInContext(source('layout') + '\n' + source('guard'), ctx)
    ctx.host.mode = owner
    const changes = []
    let ticks = 0
    ctx.delay = () => assert.ok(++ticks < 5, 'guard did not finish')
    ctx.$.NSFileManager = { defaultManager: {
        fileExistsAtPath: file => confirmed && file.endsWith('keep-test'),
        removeItemAtPathError() {}
    } }
    ctx.$.CGDisplayIsActive = () => active
    ctx.$.CGDisplayIsOnline = () => connected
    ctx.$.CGDisplayIsInMirrorSet = () => mirror
    ctx.screens = () => ({ panel: 1, display: connected ? 2 : 0, mode: mirror ? 'mirror' : 'only' })
    ctx.layoutChange = (state, mode) => { changes.push(mode); active = true }
    ctx.$.CGRestorePermanentDisplayConfiguration = () => changes.push('permanent')
    ctx.run(['1', '2', wanted, 'test', 'null'])
    return changes
}

test('unplug wins over a simultaneous mirror confirmation', () => {
    for (const wanted of ['mirror', 'only']) {
        assert.deepEqual(runGuard({ connected: false, active: false, confirmed: true, wanted }), ['internal'])
    }
})

test('controller takeover preserves its mirror and revives a disabled panel', () => {
    const trial = { connected: true, active: false, owner: 2, wanted: 'only' }
    assert.deepEqual(runGuard({ ...trial, mirror: true }), [])
    assert.deepEqual(runGuard({ ...trial, confirmed: true }), ['internal'])
    assert.deepEqual(runGuard({ ...trial, active: true }), [])
})

function tablet() {
    const ctx = environment()
    const code = source('tablet')
    vm.runInContext(code.slice(code.indexOf('function toggleKeyboard()'), code.indexOf('function requestScale(')), ctx)
    ctx.locked = () => false
    ctx.visibleArea = () => true
    ctx.sleeping = false
    return ctx
}

test('keyboard menu launches EldenCenter before any panel exists', () => {
    const ctx = tablet()
    ctx.host.running = false
    let requested = false
    ctx.keyboard = show => { requested = show }
    ctx.toggleKeyboard()
    assert.equal(requested, true)
})

test('matching uses the live HiDPI list and the current refresh rate', () => {
    const ctx = tablet()
    const modes = [[1520, 952], [1351, 846], [1217, 762]].map(([w, h]) => ({ w, h, retina: true, hz: 120 }))
    ctx.describeMode = mode => mode
    ctx.$.NSMutableDictionary = { dictionary: { setObjectForKey() {} } }
    ctx.$.CGDisplayCopyAllDisplayModes = () => ({ count: modes.length, objectAtIndex: i => modes[i] })
    for (const wide of [true, false]) {
        if (!wide) for (const mode of modes) [mode.w, mode.h] = [mode.h, mode.w]
        ctx.presets.forEach((value, i) => assert.equal(ctx.findMode(1, modes[0], value), modes[i]))
        assert.equal(ctx.findMode(1, { ...modes[0], hz: 60 }, 225), null)
    }
})

function preview() {
    const ctx = tablet()
    const old = { w: 1520, h: 952, hz: 120, retina: true }
    const target = { ...old, w: 1351, h: 846 }
    ctx.preview = { id: 1, old, target, until: 0 }
    ctx.current = target
    ctx.titleLine = {}
    ctx.scaleButtons = [{}, {}, { enabled: false }]
    ctx.reportScale = () => {}
    ctx.displayID = () => 1
    ctx.describeMode = mode => mode
    ctx.$.CGDisplayCopyDisplayMode = () => ctx.current
    ctx.setMode = () => { throw Error('display asleep') }
    ctx.checkPreview()
    assert.equal(ctx.preview.old, old)
    assert.equal(ctx.scaleButtons[1].title, '重试还原')
    return ctx
}

test('failed timeout rollback retries after wake and unlock', () => {
    const ctx = preview()
    const old = ctx.preview.old
    ctx.setMode = (id, mode) => { ctx.current = mode }
    ctx.locked = () => true
    ctx.retryScaleRestore()
    assert.equal(ctx.current, ctx.preview.target)
    ctx.locked = () => false
    ctx.retryScaleRestore()
    assert.equal(ctx.current, old)
    assert.equal(ctx.preview, null)
    assert.ok(ctx.scaleButtons.every(button => button.enabled))
})

test('retry respects a different mode selected outside the preview', () => {
    const ctx = preview()
    ctx.current = { ...ctx.current, w: 1217, h: 762 }
    ctx.chooseScale({ tag: 1 })
    assert.equal(ctx.preview, null)
    assert.equal(ctx.current.w, 1217)
})
