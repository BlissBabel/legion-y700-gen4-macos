#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Exercise the policy and simulated hardware only. Never start the daemon.
set -eu
cd "$(dirname "$0")"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
grep -q '^// MARK: - Main Loop$' elden-refreshd.swift
sed '/^\/\/ MARK: - Main Loop$/,$d' elden-refreshd.swift > "$tmp/main.swift"
cat >> "$tmp/main.swift" <<'TEST'
func sample(_ cpu:Double=55, _ skin:Double=36, _ gpu:Double=50, _ state:Int=0) -> ThermalReading {
    var r=ThermalReading()
    r.cpuC=cpu; r.gpuC=gpu; r.skinC=skin; r.validState=true; r.thermalState=state
    return r
}
for p in [PowerPreset.eco,.balanced,.performance] {
    var c=PowerCurve()
    func run(_ s:ThermalReading,_ t:Double) -> ClockLimits { c.evaluate(p,s,low:false,now:t).0 }
    let w=p.thresholds[0], h=p.thresholds[1]
    let normal = p == .eco ? ClockLimits(2400000,2649600,734) : p.limits(0)
    assert(run(sample(),0)==normal)
    assert(run(sample(w.chip),1)==p.limits(1))
    assert(run(sample(50,h.skin),2) == (p == .performance ? PowerPreset.perfHotSkinLimits : p.limits(2)))
    assert(run(sample(),4) == p.limits(2))
    assert(run(sample(),13) == p.limits(2))
    assert(run(sample(50,h.skin-1),14) == (p == .performance ? PowerPreset.perfWarmSkinLimits : p.limits(2)))
    assert(run(sample(),15) == p.limits(2))
    assert(run(sample(),25) == p.limits(1))
    assert(run(sample(),26) == p.limits(1))
    assert(run(sample(),36) == normal)
    assert(run(sample(50,36,h.chip),37) == p.limits(2))
    assert(run(sample(50,36,50,2),38) == PowerPreset.eco.limits(2))
    assert(run(ThermalReading(),39) == PowerPreset.eco.limits(2))
    assert(run(sample(50,.nan),40) == PowerPreset.eco.limits(2))
    var lp=PowerCurve()
    assert(lp.evaluate(p,sample(),low:true,now:41).0==PowerPreset.eco.limits(0))
    if p == .performance {
        assert(lp.evaluate(.performance,sample(),low:false,now:42,displayOn:false).0 == ClockLimits(0,0,0,thermalProfile:0,allClusters:0))
    }
    print(p, "PASS thresholds, cooldown, GPU, pressure, sensor loss, low power")
}
do {
    let cold = sample(29.7,30,28.9)
    let saver = ClockLimits(2227200,2649600,660)
    let interactive = ClockLimits(2400000,2649600,734)
    var c = PowerCurve()
    var caps = Dictionary(uniqueKeysWithValues: zip(ClockLimits.sysctlKeys, [saver.cpu0,saver.cpu1,saver.gpu]))
    var writes = 0
    for i in 0...10 {
        let limits = c.evaluate(.eco,cold,low:false,now:Double(i*2),displayOn:true).0
        assert(limits == interactive)
        assert(limits.apply(read: { caps[$0] }, write: { key, value in
            caps[key] = value
            writes += 1
            return true
        }))
        assert(writes == 2)
    }
    assert(c.evaluate(.eco,cold,low:false,now:22,displayOn:false).0 == saver)
    assert(c.evaluate(.eco,cold,low:true,now:24).0 == saver)
    assert(c.evaluate(.eco,cold,low:false,now:26).0 == interactive)
    assert(c.evaluate(.eco,sample(64),low:false,now:28).0 == ClockLimits(1996800,2246400,525))
    assert(c.evaluate(.eco,cold,low:false,now:30).0 == PowerPreset.eco.limits(1))
    assert(c.evaluate(.eco,cold,low:false,now:40).0 == interactive)
    assert(c.evaluate(.balanced,cold,low:false,now:42).0 == ClockLimits(3072000,3801600,967))
    assert(lowPowerMode(hint:true, read:{ _ in fatalError() }))
    assert(lowPowerMode(hint:false, read:{ name in
        assert(name == "machdep.sm8750_policy_lpm")
        return 1
    }))
    assert(!lowPowerMode(hint:false, read:{ _ in 0 }))
    print("PASS input floors, sustained no-op, display transitions and LPM")
}
func recoverySample() -> ThermalReading {
    var r=sample(54,46.8,51)
    r.xoC=42
    r.rawState=0
    return r
}
let good=recoverySample()
for fault in 0...9 {
    var curve=PowerCurve()
    func step(_ r:ThermalReading,_ t:Double) -> Int {
        _=curve.evaluate(.performance,r,low:false,now:t)
        return curve.stage
    }
    assert(step(sample(87),0)==1)
    assert(step(good,2)==1 && step(good,4)==1)
    var next=good
    var now=6.0
    switch fault {
    case 0: next.rawState=nil
    case 1: next.rawState=1
    case 2: next.thermalState=1
    case 3: next.skinC=47.1
    case 4: next.cpuC=65
    case 5: next.gpuC=65
    case 6: next.xoC=0
    case 7: next.xoC=43.1
    case 8: now=24
    default: now=5
    }
    assert(step(next,now)==1)
    assert(step(good,now+2)==1)
    assert(step(good,now+4)==(fault<8 ? 1 : 0))
    assert(step(good,now+6)==0)
    assert(step(sample(52,48),now+7)==1)
    assert(step(sample(52,50),now+8)==2)
    for i in 5...9 { assert(step(good,now+Double(i*2))==2) }
    assert(step(good,now+20)==1)
}
for p in [PowerPreset.balanced,.eco,.performance] {
    var c=PowerCurve()
    var s=good
    s.skinC=min(44, p.thresholds[0].skin-1)
    _=c.evaluate(p,sample(p.thresholds[0].chip),low:false,now:0)
    for i in 1...3 { _=c.evaluate(p,s,low:false,now:Double(2*i)) }
    assert(c.stage==(p == .performance ? 0 : 1))
    assert(c.evaluate(p,s,low:true,now:8).0==PowerPreset.eco.limits(1))
}
print("PASS performance recovery, raw pressure, sensor checks, sample gaps and unchanged hot recovery")
// Clear a prior preset once and enable Savage kernel knobs (thermal_profile=1, all_clusters=1, CPU/GPU active floors & DCVS).
// Repeated warm/hot chip checks must not write any caps; skin 48 C -> GPU 900 MHz, 50 C -> 660 MHz floor.
do {
    let keys = [
        "kern.erhai_cpu.cap0_khz","kern.erhai_cpu.cap1_khz","machdep.sm8750_gpu_max_mhz",
        ClockLimits.thermalProfileKey,ClockLimits.allClustersKey,
        ClockLimits.min0Key,ClockLimits.min1Key,ClockLimits.downRateLimitKey,
        ClockLimits.gpuMinKey,ClockLimits.gpuBusyTargetKey,
    ]
    var caps = Dictionary(uniqueKeysWithValues: zip(keys,[Int32(3072000),3801600,967,0,0,0,0,1000,0,750]))
    var writes = 0
    var c = PowerCurve()
    let free = PowerPreset.performance.limits(0)
    let expected: [String: Int32] = [
        "kern.erhai_cpu.cap0_khz": 0, "kern.erhai_cpu.cap1_khz": 0, "machdep.sm8750_gpu_max_mhz": 0,
        ClockLimits.thermalProfileKey: 1, ClockLimits.allClustersKey: 1,
        ClockLimits.min0Key: 1785600, ClockLimits.min1Key: 2246400, ClockLimits.downRateLimitKey: 20000,
        ClockLimits.gpuMinKey: 525, ClockLimits.gpuBusyTargetKey: 550,
    ]
    for (i,s) in [sample(),sample(86),sample(97),sample(50,47),
                  sample(50,37,97),sample(95,47,60,1),sample()].enumerated() {
        let limits = c.evaluate(.performance,s,low:false,now:Double(i*3)).0
        assert(limits == free)
        assert(limits.apply(read:{caps[$0]},write:{ key,value in
            assert(value == expected[key])
            caps[key] = value
            writes += 1
            return true
        }))
        assert(writes == 10 && caps == expected)
    }
    assert(c.evaluate(.performance,sample(50,48),low:false,now:19).0 == PowerPreset.perfWarmSkinLimits)
    assert(PowerPreset.perfWarmSkinLimits.min0Khz == 1785600 && PowerPreset.perfWarmSkinLimits.min1Khz == 2246400)
    assert(PowerPreset.perfWarmSkinLimits.downRateLimitUs == 20000 && PowerPreset.perfWarmSkinLimits.gpuMinMhz == 525 && PowerPreset.perfWarmSkinLimits.gpuBusyTarget == 550)
    assert(c.evaluate(.performance,sample(50,50),low:false,now:20).0 == PowerPreset.perfHotSkinLimits)
    assert(PowerPreset.perfHotSkinLimits.min0Khz == 0 && PowerPreset.perfHotSkinLimits.min1Khz == 0 && PowerPreset.perfHotSkinLimits.gpuMinMhz == 0)
    assert(PowerPreset.perfHotSkinLimits.downRateLimitUs == 20000 && PowerPreset.perfHotSkinLimits.gpuBusyTarget == 550)
    for state in [2,3] {
        let ov = c.evaluate(.performance,sample(85,46,60,state),low:false,now:21).0
        assert(ov == PowerPreset.eco.limits(2) && ov.thermalProfile == 0 && ov.allClusters == 0 && ov.min0Khz == 0 && ov.gpuMinMhz == 0)
    }
    assert(c.evaluate(.performance,ThermalReading(),low:false,now:24).0 == PowerPreset.eco.limits(2))
    assert(c.evaluate(.performance,sample(),low:false,now:27).0 == free)
    assert(c.evaluate(.performance,sample(76),low:true,now:30).0 == PowerPreset.eco.limits(2))
    assert(c.evaluate(.balanced,sample(72),low:false,now:33).0 == ClockLimits(2745600,3283200,832))
    assert(c.evaluate(.performance,sample(86),low:false,now:36).0 == free)
    // Savage VRR ignores thermalState==1 until chassis/XO is genuinely hot.
    var vrr = ThermalVrrTracker()
    assert(vrr.update(sample(95,44,85,1), now: 10, savage: true) == .normal)
    assert(vrr.update(sample(95,48,85,1), now: 12, savage: true) == .warm)
    assert(vrr.update(sample(95,52,85,1), now: 14, savage: true) == .hot)
    print("PASS Savage releases stale caps once, thermal_profile=1 + all_clusters=1, 48/50C gpu_2 steps, Savage VRR & safety overrides")
}
let k = ["kern.erhai_cpu.cap0_khz","kern.erhai_cpu.cap1_khz","machdep.sm8750_gpu_max_mhz"]
let oldValues = Dictionary(uniqueKeysWithValues:k.map{($0,Int32(0))})
var values=oldValues
let testLimits=PowerPreset.balanced.limits(0)
assert(!testLimits.apply(read:{values[$0]},write:{ name, value in
    if name == k[2] { return false }
    values[name] = value
    return true
}))
assert(values==oldValues)
assert(testLimits.apply(read:{values[$0]},write:{values[$0]=$1;return true}))
assert(testLimits.apply(read:{values[$0]},write:{_,_ in fatalError()}))
assert(!testLimits.apply(read:{_ in nil},write:{_,_ in fatalError()}))
for text in ["{}",#"{"power_profile":"custom"}"#] {
    let cfg = try! JSONDecoder().decode(RefreshConfig.self,from:Data(text.utf8))
    assert(cfg.power_profile=="balanced")
}
// Daemon exit must restore CPU caps, Savage kernel knobs, and any captured initial GPU cap.
var exitValues = values
exitValues[ClockLimits.thermalProfileKey] = 1
exitValues[ClockLimits.allClustersKey] = 1
exitValues[ClockLimits.min0Key] = 1785600
exitValues[ClockLimits.min1Key] = 2246400
exitValues[ClockLimits.downRateLimitKey] = 20000
exitValues[ClockLimits.gpuMinKey] = 525
exitValues[ClockLimits.gpuBusyTargetKey] = 550
ClockLimits.restoreOnExit(initialCaps: oldValues, read: { exitValues[$0] }, write: { exitValues[$0] = $1; return true })
assert(exitValues[ClockLimits.thermalProfileKey] == 0 && exitValues[ClockLimits.allClustersKey] == 0)
assert(exitValues[ClockLimits.min0Key] == 0 && exitValues[ClockLimits.min1Key] == 0)
assert(exitValues[ClockLimits.downRateLimitKey] == 1000 && exitValues[ClockLimits.gpuMinKey] == 0 && exitValues[ClockLimits.gpuBusyTargetKey] == 750)
for optKey in [ClockLimits.thermalProfileKey, ClockLimits.allClustersKey, ClockLimits.min0Key, ClockLimits.min1Key,
               ClockLimits.downRateLimitKey, ClockLimits.gpuMinKey, ClockLimits.gpuBusyTargetKey] {
    exitValues.removeValue(forKey: optKey)
}
assert(exitValues == oldValues)
print("PASS simulated write rollback, no-op, absent knobs, config migration, exit restore")

// WifiLowLatencyController: leave untouched when off, dispatch 0 on enable, restore 1 on disable/exit, fail-safe when absent.
do {
    var psVal: Int32? = 1
    var psWrites = 0
    var ctrl = WifiLowLatencyController()
    ctrl.captureInitial(read: { _ in psVal })
    assert(ctrl.sync(enabled: false, read: { _ in psVal }, write: { _, v in psVal = v; psWrites += 1; return true }))
    assert(psVal == 1 && psWrites == 0 && !ctrl.managed)
    // Manual CLI override (0) is preserved while toggle stays off.
    psVal = 0
    assert(ctrl.sync(enabled: false, read: { _ in psVal }, write: { _, v in psVal = v; psWrites += 1; return true }))
    assert(psVal == 0 && psWrites == 0 && !ctrl.managed)
    // Enabling from power-save=1 dispatches 0 once; repeated sync is a no-op.
    psVal = 1
    assert(ctrl.sync(enabled: true, read: { _ in psVal }, write: { _, v in psVal = v; psWrites += 1; return true }))
    assert(psVal == 0 && psWrites == 1 && ctrl.managed && ctrl.dispatched && ctrl.lastSyncSucceeded)
    assert(ctrl.sync(enabled: true, read: { _ in psVal }, write: { _, v in psVal = v; psWrites += 1; return true }))
    assert(psVal == 0 && psWrites == 1 && ctrl.managed && ctrl.dispatched && ctrl.lastSyncSucceeded)
    // Write failure reports dispatched=false and lastSyncSucceeded=false, then recovers cleanly on retry.
    var failCtrl = WifiLowLatencyController()
    var failPs: Int32? = 1
    assert(!failCtrl.sync(enabled: true, read: { _ in failPs }, write: { _, _ in false }))
    assert(!failCtrl.dispatched && !failCtrl.lastSyncSucceeded && !failCtrl.managed)
    assert(failCtrl.sync(enabled: true, read: { _ in failPs }, write: { _, v in failPs = v; return true }))
    assert(failPs == 0 && failCtrl.dispatched && failCtrl.lastSyncSucceeded && failCtrl.managed)
    // Disabling restores 1 once and releases management.
    assert(ctrl.sync(enabled: false, read: { _ in psVal }, write: { _, v in psVal = v; psWrites += 1; return true }))
    assert(psVal == 1 && psWrites == 2 && !ctrl.managed && !ctrl.dispatched && ctrl.lastSyncSucceeded)
    // Re-enabling then daemon exit restores initialValue (1) and invalidates published state file.
    assert(ctrl.sync(enabled: true, read: { _ in psVal }, write: { _, v in psVal = v; psWrites += 1; return true }))
    assert(psVal == 0 && ctrl.managed && ctrl.dispatched)
    ctrl.restoreOnExit(read: { _ in psVal }, write: { _, v in psVal = v; psWrites += 1; return true })
    assert(psVal == 1 && !ctrl.managed && !ctrl.dispatched && ctrl.lastSyncSucceeded)
    let tmpState = NSTemporaryDirectory() + "elden-refresh-state-\(getpid()).json"
    FileManager.default.createFile(atPath: tmpState, contents: Data("{}".utf8))
    FileManager.default.createFile(atPath: tmpState + ".tmp", contents: Data("{}".utf8))
    assert(FileManager.default.fileExists(atPath: tmpState))
    removeState(at: tmpState)
    assert(!FileManager.default.fileExists(atPath: tmpState))
    assert(!FileManager.default.fileExists(atPath: tmpState + ".tmp"))
    // Failed restoreOnExit reports lastSyncSucceeded=false while preserving observed dispatched state.
    var restoreFailCtrl = WifiLowLatencyController()
    var rfPs: Int32? = 1
    restoreFailCtrl.captureInitial(read: { _ in rfPs })
    assert(restoreFailCtrl.sync(enabled: true, read: { _ in rfPs }, write: { _, v in rfPs = v; return true }))
    restoreFailCtrl.restoreOnExit(read: { _ in rfPs }, write: { _, _ in false })
    assert(rfPs == 0 && !restoreFailCtrl.managed && restoreFailCtrl.dispatched && !restoreFailCtrl.lastSyncSucceeded)
    // Transient nil read on exit still attempts write of captured initial value and reports write outcome.
    var nilReadOkCtrl = WifiLowLatencyController()
    var nrOkPs: Int32? = 1
    var nrOkWrites = 0
    nilReadOkCtrl.captureInitial(read: { _ in nrOkPs })
    assert(nilReadOkCtrl.sync(enabled: true, read: { _ in nrOkPs }, write: { _, v in nrOkPs = v; return true }))
    nilReadOkCtrl.restoreOnExit(read: { _ in nil }, write: { _, v in nrOkPs = v; nrOkWrites += 1; return true })
    assert(nrOkWrites == 1 && nrOkPs == 1 && !nilReadOkCtrl.managed && !nilReadOkCtrl.dispatched && nilReadOkCtrl.lastSyncSucceeded)
    var nilReadFailCtrl = WifiLowLatencyController()
    var nrFailPs: Int32? = 1
    var nrFailWrites = 0
    nilReadFailCtrl.captureInitial(read: { _ in nrFailPs })
    assert(nilReadFailCtrl.sync(enabled: true, read: { _ in nrFailPs }, write: { _, v in nrFailPs = v; return true }))
    nilReadFailCtrl.restoreOnExit(read: { _ in nil }, write: { _, _ in nrFailWrites += 1; return false })
    assert(nrFailWrites == 1 && nrFailPs == 0 && !nilReadFailCtrl.managed && nilReadFailCtrl.dispatched && !nilReadFailCtrl.lastSyncSucceeded)
    // Absent kernel sysctl returns false without writing and surfaces failure state.
    var absentCtrl = WifiLowLatencyController()
    assert(!absentCtrl.sync(enabled: true, read: { _ in nil }, write: { _, _ in fatalError() }))
    assert(!absentCtrl.lastSyncSucceeded && !absentCtrl.dispatched)
    let cfgDefault = try! JSONDecoder().decode(RefreshConfig.self, from: Data("{}".utf8))
    assert(cfgDefault.wifi_low_latency == false)
    let cfgEnabled = try! JSONDecoder().decode(RefreshConfig.self, from: Data(#"{"wifi_low_latency":true}"#.utf8))
    assert(cfgEnabled.wifi_low_latency == true)
    print("PASS WifiLowLatencyController enable/disable/manual-preserve/exit-restore/config-decode")
}
TEST
swiftc "$tmp/main.swift" -o "$tmp/profiles"
"$tmp/profiles"
