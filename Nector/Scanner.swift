import SwiftUI
import Combine
import AudioToolbox
import UIKit

struct LogLine: Identifiable {
    enum Kind { case normal, muted, buy, sell, danger }
    let id = UUID()
    let text: String
    let kind: Kind
    var big = false
}

struct PairSignal { let inst: Instrument; let direction: String; let from: String }

// One of these runs behind each trading tab (Olymp Trade, MetaTrader 5): scan, GET READY, ENTER NOW.
// A signal opens its pair on BOTH sites. Buy/Sell is only pressed for you when Auto-trade is switched ON (off by default, demo account only unless allowed in Profile).
@MainActor
final class ScanModel: ObservableObject {
    static let pairSignal = PassthroughSubject<PairSignal, Never>()
    static let defaultWatch = ["EURUSD", "GBPUSD", "USDJPY", "AUDUSD", "USDCAD", "BTCUSD", "ETHUSD", "XAUUSD"]

    let platform: Platform
    let web: WebModel
    let store: Store
    @Published var log: [LogLine] = []
    @Published var status = ""
    @Published var auto = false
    @Published var signalsOnly = false
    @Published var setupPair = true
    @Published var autoTrade = false
    private var tradesToday: [Date] = []
    @Published var planActive = false
    @Published var chatBusy = false
    @Published var watch: [String]

    private var planName = "", planDirection = ""
    private var planItem: Instrument?
    private var entryAt = Date()
    private var busy = false
    private var next = 0
    private var lastScanKey = -1
    private var cooldown: [String: Date] = [:]
    private var recent: [String] = []
    private var foundIn = 0.0
    private var aiResult: (verdict: String, conf: Int, reason: String)?
    private var planToken = 0
    private var setupToken = 0
    private let chat = ChatSession()
    private var timer: Timer?
    private var bag = Set<AnyCancellable>()
    private var started = false

    init(platform: Platform, store: Store) {
        self.platform = platform
        self.store = store
        self.web = WebModel(url: URL(string: platform.url), store: platform.storeID, desktop: true)
        if let saved = UserDefaults.standard.array(forKey: "nector.watch" + platform.tag) as? [String] { watch = saved } else { watch = ScanModel.defaultWatch }
        say("Nector bot", .muted)
        say("Sign in on the \(platform.name) page above (you type your details on \(platform.name)'s own page; Nector never sees them). When a signal arrives the pair opens by itself. Auto-trade is off until you switch it on.", .normal)
        ScanModel.pairSignal.sink { [weak self] s in self?.onPairSignal(s) }.store(in: &bag)
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    var autoHere: Bool { Config.autoScanOnOpen && Config.autoScanPlatform == (platform == .olymp ? "olymp" : "mt5") }

    func say(_ text: String, _ kind: LogLine.Kind = .normal, big: Bool = false) {
        log.append(LogLine(text: text, kind: kind, big: big))
        if log.count > 200 { log.removeFirst(log.count - 200) }
    }

    private func remember(_ line: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        recent.append(f.string(from: Date()) + "  [\(platform.short)] " + line)
        while recent.count > 10 { recent.removeFirst() }
    }

    // When the app opens: Signals only + Auto ON, so signals keep coming without pressing anything.
    func autoStartIfNeeded() {
        if started { return }
        started = true
        guard autoHere else { return }
        signalsOnly = true
        if SignalEngine.loadKey().isEmpty { say("Save your Twelve Data key in the Signals tab (type  key YOUR_KEY), then press Auto.", .muted); return }
        setAuto(true)
        say("Auto-scan started when Nector opened. Sign in to \(platform.name) and keep it open.", .muted)
    }

    func setWatch(_ ids: [String]) {
        watch = ids; next = 0
        UserDefaults.standard.set(ids, forKey: "nector.watch" + platform.tag)
        say("Scan list: " + (ids.isEmpty ? "no pairs ticked" : ids.joined(separator: ", ")), .normal)
    }

    func autoButton() {
        if planActive { cancelPlan(); setAuto(false) } else { setAuto(!auto) }
    }

    func setAuto(_ on: Bool) {
        auto = on
        status = on ? "Scanning pairs..." : "Auto stopped."
        if on {
            let c = Calendar.current.dateComponents([.hour, .minute], from: Date())
            lastScanKey = (c.hour ?? 0) * 60 + (c.minute ?? 0)
            Task { await scanBatch() }
        }
    }

    private func tick() {
        if planActive { Task { await countDown() }; return }
        if auto { fastTick() }
    }

    // One fast scan a couple of seconds after every new minute starts, so every candle is freshly closed.
    private func fastTick() {
        if busy { return }
        let c = Calendar.current.dateComponents([.hour, .minute, .second], from: Date())
        let key = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        if (c.second ?? 0) < 2 || key == lastScanKey {
            if key == lastScanKey { status = "Scanning again at " + clock(Date().addingTimeInterval(60), seconds: false) + ":02" }
            return
        }
        lastScanKey = key
        Task { await scanBatch() }
    }

    private func clock(_ d: Date, seconds: Bool) -> String {
        let f = DateFormatter(); f.dateFormat = seconds ? "HH:mm:ss" : "HH:mm"; return f.string(from: d)
    }

    private func batchSize() -> Int {
        let v = UserDefaults.standard.integer(forKey: "nector.batch")
        return v >= 1 && v <= 50 ? v : 6
    }

    private func scanBatch() async {
        if busy { return }
        if SignalEngine.loadKey().isEmpty { setAuto(false); say("Save your Twelve Data key in the Signals tab first.", .danger); return }
        if watch.isEmpty { setAuto(false); say("No pairs are ticked. Press Pairs and tick the ones you can trade in \(platform.name).", .danger); return }
        var batch: [Instrument] = []
        let want = min(batchSize(), watch.count)
        for k in 0..<watch.count where batch.count < want {
            let id = watch[(next + k) % watch.count]
            if let it = Markets.all.first(where: { $0.id == id }), SignalEngine.supported(it), !batch.contains(it) { batch.append(it) }
        }
        next += max(1, want)
        if batch.isEmpty { return }

        busy = true
        defer { busy = false }
        let t0 = Date()
        status = "Scanning \(batch.count) pairs..."
        let results = await SignalEngine.analyzeBatch(batch)
        if !auto { return }

        var found: [SignalResult] = []
        var firstError: String?
        for r in results {
            if let e = r.error { if firstError == nil { firstError = r.symbol + ": " + e }; continue }
            if let until = cooldown[r.symbol], Date() < until { continue }
            if !r.stale && r.direction != "WAIT" { found.append(r) }
        }
        if let e = firstError, found.isEmpty {
            say(e, .muted)
            if e.contains("API credits") { setAuto(false) }
        }
        found.sort { x, y in x.grade != y.grade ? x.grade < y.grade : x.strength > y.strength }
        if found.isEmpty { status = "No signal in \(results.count) pairs. Next scan at " + clock(Date().addingTimeInterval(60), seconds: false) + ":02"; return }

        var tried = 0
        for var res in found {
            if tried >= 2 { break }
            tried += 1
            let higher: String
            if SignalEngine.fast { higher = res.direction } else if let i = res.inst { higher = await SignalEngine.higherTrend(i) } else { higher = "WAIT" }
            if !auto { return }
            if higher != res.direction {
                if !signalsOnly { say("\(res.symbol): skipped \(res.direction) because the 5-minute trend does not agree.", .muted) }
                continue
            }
            if !SignalEngine.fast { res.reasons.append("+1  5-minute trend agrees (\(higher))") }
            res.reasons.append("    Grade \(res.grade)" + (res.grade == "A" ? " (all checks agree)" : " (one non-core check missing)"))
            cooldown[res.symbol] = Date().addingTimeInterval(SignalEngine.fast ? 60 : 300)
            foundIn = Date().timeIntervalSince(t0)
            prepare(res.symbol, res, res.inst)
            return
        }
        status = "Signals found but the 5-minute trend disagreed. Next scan at " + clock(Date().addingTimeInterval(60), seconds: false) + ":02"
    }

    // ---------- get ready, then confirm ----------
    private func prepare(_ name: String, _ signal: SignalResult, _ item: Instrument?) {
        auto = false
        planName = name; planDirection = signal.direction; planItem = item
        let later = Date().addingTimeInterval(SignalEngine.fast ? 12 : 40)
        var c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: later)
        c.second = 0
        entryAt = (Calendar.current.date(from: c) ?? later).addingTimeInterval(60)
        planActive = true
        planToken += 1
        let token = planToken
        aiResult = nil
        if Prefs.aiReview {          // runs while we wait for the entry time, so it never delays the trade
            let summary = ChatSession.describe(signal), dir = signal.direction, plat = platform.name
            Task { [weak self] in
                let r = await ChatSession.review(summary, direction: dir, platform: plat)
                guard let self = self, token == self.planToken, let r = r else { return }
                self.aiResult = r
                self.say("AI review: \(r.verdict) (\(r.conf)%) \(r.reason)", r.verdict == "SKIP" ? .danger : .muted)
            }
        }
        if autoTrade && platform == .olymp, let it = item {
            Task { [weak self] in _ = await self?.ensureReady(it) }   // opens the trading screen and the pair during the wait
        }
        ping()
        let kind: LogLine.Kind = planDirection == "BUY" ? .buy : .sell
        let grade = signal.grade.isEmpty ? "" : " [\(signal.grade)]"
        if !signalsOnly { for l in signal.reasons { say("   " + l, .normal) } }
        say("GET READY (\(platform.name)): \(planName)  \(planDirection)\(grade) at " + clock(entryAt, seconds: false), kind, big: true)
        if !signalsOnly { say("Check the pair is open and set your amount. Do NOT trade yet. At entry time the signal is read again from fresh Twelve Data prices and only then confirmed.", .normal) }
        remember("GET READY \(planName) \(planDirection)\(signal.grade.isEmpty ? "" : " grade " + signal.grade) for " + clock(entryAt, seconds: false))
        notify("GET READY: \(planName) \(planDirection)\(grade) at " + clock(entryAt, seconds: false) +
               (foundIn > 0 ? " (found in \(Int(foundIn))s)" : "") + ". Do not trade yet. A second message will say ENTER NOW or CANCELLED.")
        if let it = item { ScanModel.pairSignal.send(PairSignal(inst: it, direction: signal.direction, from: platform.short)) }   // both sites open the pair, nobody trades
    }

    private func cancelPlan() { planActive = false; planName = "" }

    private func countDown() async {
        guard planActive else { return }
        let left = Int(ceil(entryAt.timeIntervalSinceNow))
        if left > 3 { status = "Get ready: \(planName) \(planDirection) in \(left)s"; return }   // final check starts 3s early, then waits for the exact entry second
        planActive = false          // stops further ticks while the check runs
        let name = planName, wanted = planDirection
        guard let item = planItem else { cancelPlan(); return }
        let data = await SignalEngine.analyze(item)
        var holds = data.error == nil && !data.stale && data.direction == wanted
        var detail = "   Twelve Data: " + describe(data)
        var aiNote = ""
        if Prefs.aiReview, let rv = aiResult {
            if holds && rv.verdict == "SKIP" && rv.conf >= 55 {
                holds = false
                detail += "\n   AI review: SKIP (\(rv.conf)%) " + rv.reason
            } else if holds {
                aiNote = "\n   AI review: \(rv.verdict) (\(rv.conf)%) \(rv.reason)"
            }
        }
        if holds {                    // wait for the exact start of the new candle, so the trade is on time
            let w = entryAt.timeIntervalSinceNow
            if w > 0 { try? await Task.sleep(nanoseconds: UInt64(w * 1_000_000_000)) }
        }
        notify(holds ? "ENTER NOW: \(name) \(wanted) " + clock(Date(), seconds: true) + aiNote : "CANCELLED: \(name) \(wanted). Do not trade.\n" + detail.trimmingCharacters(in: .whitespaces))
        ping()
        if !signalsOnly || !holds { say(detail, .muted) }
        remember((holds ? "ENTER NOW " : "CANCELLED ") + "\(name) \(wanted)  | " + detail.trimmingCharacters(in: .whitespaces))
        planName = ""
        if !holds {
            status = "CANCELLED (\(platform.name)): \(name)"
            say("CANCELLED (\(platform.name)): \(name) no longer shows \(wanted). Do not trade.", .danger, big: true)
            resumeScan()
            return
        }
        logSignal(name, wanted)
        status = "ENTER NOW (\(platform.name)): \(name) \(wanted)"
        say("ENTER NOW (\(platform.name)): \(name)  \(wanted)  " + clock(Date(), seconds: true), wanted == "BUY" ? .buy : .sell, big: true)
        if autoTrade { await placeTrade(name, wanted, item) }
        resumeScan()
    }

    // ---------- auto-trade (only when switched ON) ----------
    func toggleAutoTrade() {
        autoTrade.toggle()
        if autoTrade {
            say("AUTO-TRADE ON (\(platform.name)). Confirmed signals press BUY/SELL for you, on " + (Prefs.allowReal ? "demo and real accounts" : "a DEMO account only") + ", " + (Prefs.maxAutoPerDay == 0 ? "with no daily limit" : "up to \(Prefs.maxAutoPerDay) trades a day") + ". The amount and time are whatever you set on the site. Tap again to stop.", .danger, big: true)
        } else {
            say("Auto-trade OFF.", .muted)
        }
    }

    private func placeTrade(_ name: String, _ dir: String, _ item: Instrument) async {
        let cal = Calendar.current
        tradesToday = tradesToday.filter { cal.isDateInToday($0) }
        let cap = Prefs.maxAutoPerDay          // 0 = no limit
        if cap > 0 && tradesToday.count >= cap {
            say("Auto-trade skipped: daily limit of \(cap) reached.", .danger, big: true)
            notify("AUTO-TRADE SKIPPED: daily limit of \(cap) reached.")
            return
        }
        if platform == .olymp {
            var w = 0
            while readying && w < 40 { try? await Task.sleep(nanoseconds: 500_000_000); w += 1 }
            _ = await ensureReady(item)
        }
        let acct = await web.run("(function(){var t=(document.body.innerText||'').toUpperCase();var demo=/DEMO|PRACTICE/.test(t);var real=/REAL ACCOUNT|LIVE ACCOUNT|REAL BALANCE/.test(t);return demo&&!real?'demo':(real?'real':'unknown');})()") ?? "unknown"
        if acct != "demo" && !Prefs.allowReal {
            say("Auto-trade skipped: could not confirm a DEMO account on this page. Switch to the demo account, or allow real accounts in Profile.", .danger, big: true)
            notify("AUTO-TRADE SKIPPED: \(name) \(dir). Could not confirm a demo account.")
            return
        }
        let want = SignalEngine.symbol(item).replacingOccurrences(of: "/", with: "")
        let region = platform == .olymp ? "r.top<190&&r.left<650" : "true"
        let match = platform == .olymp ? "n===want" : "n.indexOf(want)===0"
        let open = await web.run("(function(){" + ScanModel.jsCommon + "var want='\(want)';var t=leaves().filter(function(e){var r=e.getBoundingClientRect();return " + region + ";});for(var i=0;i<t.length;i++){var n=norm(t[i].textContent);if(" + match + ")return 'ok';}return 'no';})()")
        if open?.contains("ok") != true {
            say("Auto-trade skipped: \(name) does not look open in \(platform.name). Nothing traded.", .danger, big: true)
            notify("AUTO-TRADE SKIPPED: \(name) is not open on \(platform.name).")
            return
        }
        let pat = dir == "BUY" ? "^(BUY|UP|HIGHER)( BY MARKET)?$" : "^(SELL|DOWN|LOWER)( BY MARKET)?$"
        let r = await web.run("(function(){" + ScanModel.jsCommon + "var re=/\(pat)/;var c=leaves().filter(function(e){return re.test((e.textContent||'').trim().toUpperCase());});var u=[];c.forEach(function(e){var x=e.closest('button,[role=button]')||e;if(u.indexOf(x)<0)u.push(x);});var info=u.map(function(x){var r=x.getBoundingClientRect();var h=document.elementFromPoint(r.left+r.width/2,r.top+r.height/2);return {x:x,r:r,a:r.width*r.height,top:!!(h&&(x===h||x.contains(h)))};});var tp=info.filter(function(o){return o.top;});if(tp.length)info=tp;if(!info.length)return 'none';info.sort(function(a,b){if(Math.abs(b.a-a.a)>4)return b.a-a.a;return b.r.top-a.r.top;});var best=info[0],r=best.r;var h=document.elementFromPoint(r.left+r.width/2,r.top+r.height/2);var target=(h&&best.x.contains(h))?h:best.x;press(target,1);return 'clicked'+(info.length>1?' (chose 1 of '+info.length+')':'');})()") ?? "none"
        switch r {
        case let a where a.hasPrefix("clicked"):
            tradesToday.append(Date())
            say("AUTO-TRADE (\(platform.name)): pressed \(dir) on \(name) (\(tradesToday.count) today). Check the platform and press Won or Lost when it ends.", dir == "BUY" ? .buy : .sell, big: true)
            notify("AUTO-TRADE: pressed \(dir) on \(name) (\(acct) account).")
        default:
            say("Auto-trade skipped: could not find the \(dir) button in \(platform.name). Nothing traded.", .danger, big: true)
        }
    }

    private func describe(_ r: SignalResult) -> String {
        if let e = r.error { return e }
        if r.stale { return "data is old (market closed or delayed)" }
        return "\(r.direction) (score \(r.score)" + (r.grade.isEmpty ? "" : ", grade \(r.grade)") + ")"
    }

    private func resumeScan() { if signalsOnly && !auto && !planActive { setAuto(true) } }

    private func ping() {
        AudioServicesPlaySystemSound(1007)
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    private func notify(_ text: String) {
        Task {
            if let problem = await Telegram.send("[\(platform.name.uppercased())]\n" + text) { say(problem, .danger) }
        }
    }

    // ---------- history ----------
    private func logSignal(_ source: String, _ direction: String) {
        guard direction == "BUY" || direction == "SELL" else { return }
        store.addTrade(source: platform.short + " " + source, direction: direction)
        say("Saved. When the trade ends press Won or Lost.", .muted)
    }

    func mark(_ outcome: String) {
        if !store.markLatest(outcome) { say("There is no new signal to mark.", .muted); return }
        let c = store.counts
        let rate = c.won + c.lost == 0 ? "-" : String(format: "%.1f", 100.0 * Double(c.won) / Double(c.won + c.lost))
        say("\(outcome). Total: \(c.won) won, \(c.lost) lost (\(rate)% wins), \(c.open) never marked.\nAt an 85% payout you need more than 54.1% just to break even" +
            (c.won + c.lost < 100 ? ", and under 100 results tells you very little." : "."), .normal)
    }


    // ---------- make auto-trade work from any screen (home, wrong pair, other page) ----------
    private var readying = false

    private func tradeControlsVisible() async -> Bool {
        let r = await web.run("(function(){" + ScanModel.jsCommon + "var f=function(re){return leaves().some(function(e){return re.test((e.textContent||'').trim().toUpperCase());});};return (f(/^(BUY|UP|HIGHER)( BY MARKET)?$/)&&f(/^(SELL|DOWN|LOWER)( BY MARKET)?$/))?'yes':'no';})()")
        return r == "yes"
    }

    // Opens the pair in Olymp Trade. True when the pair is confirmed open.
    private func openOlympPair(_ name: String) async -> Bool {
        let want = name.replacingOccurrences(of: "/", with: "")
        let common = ScanModel.jsCommon
        var r = await web.run("(function(){" + common + "var want='\(want)';var top=leaves().filter(function(e){var r=e.getBoundingClientRect();return r.top<190&&r.left<650;});for(var i=0;i<top.length;i++){if(norm(top[i].textContent)===want)return 'already';}var c=top.filter(function(e){var n=norm(e.textContent);return /^[A-Z]{6}(OTC)?$/.test(n)||/^[A-Z]{3,12}$/.test(n)&&n.length>=5&&!BAD.test(e.textContent.toUpperCase());}).sort(function(a,b){return a.getBoundingClientRect().width*a.getBoundingClientRect().height-b.getBoundingClientRect().width*b.getBoundingClientRect().height;});if(!c.length)return 'noselector';press(c[0],1);return 'opened';})()")
        if r?.contains("already") == true { return true }
        if r == nil || r!.contains("noselector") { return false }
        try? await Task.sleep(nanoseconds: 600_000_000)
        _ = await web.run("(function(){" + common + "var i=Array.prototype.filter.call(document.querySelectorAll('input'),vis)[0];if(!i)return 'noinput';i.focus();var set=Object.getOwnPropertyDescriptor(HTMLInputElement.prototype,'value').set;set.call(i,'\(name)');i.dispatchEvent(new Event('input',{bubbles:true}));return 'typed';})()")
        try? await Task.sleep(nanoseconds: 800_000_000)
        _ = await web.run("(function(){" + common + "var want='\(want)';var c=leaves().filter(function(e){var r=e.getBoundingClientRect();var n=norm(e.textContent);return r.top>90&&n.indexOf(want)===0&&n.indexOf('OTC')<0&&!BAD.test((e.textContent||'').toUpperCase());}).sort(function(a,b){return a.getBoundingClientRect().top-b.getBoundingClientRect().top;});if(!c.length)return 'notfound';press(c[0],1);return 'picked';})()")
        try? await Task.sleep(nanoseconds: 900_000_000)
        r = await web.run("(function(){" + common + "var want='\(want)';var t=leaves().filter(function(e){var r=e.getBoundingClientRect();return r.top<190&&r.left<650;});for(var i=0;i<t.length;i++){if(norm(t[i].textContent)===want)return 'ok';}return 'unsure';})()")
        return r?.contains("ok") == true
    }

    // Goes back to the trading screen if the page is somewhere else, then opens the signal's pair.
    private func ensureReady(_ item: Instrument) async -> Bool {
        guard platform == .olymp else { return true }
        if readying { return false }
        readying = true
        defer { readying = false }
        if !(await tradeControlsVisible()) {
            say("Not on the trading screen. Returning to the Olymp Trade platform...", .muted)
            web.goHome()
            var ok = false
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if await tradeControlsVisible() { ok = true; break }
            }
            if !ok { say("Could not reach the trading screen. Sign in to Olymp Trade and keep that tab open.", .danger); return false }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
        let name = SignalEngine.symbol(item)
        if await openOlympPair(name) { return true }
        say("Could not open \(name) in Olymp Trade by itself.", .danger)
        return false
    }

    // ---------- pair set-up: opens the pair, never trades ----------
    private func onPairSignal(_ s: PairSignal) {
        if !setupPair { return }
        if autoTrade && platform == .olymp && s.from == platform.short { return }   // auto-trade opens it itself
        Task { await setUpPair(s.inst, s.direction, s.from) }
    }

    private static let jsCommon = #"""
    var norm=function(t){return (t||'').toUpperCase().replace(/[^A-Z0-9]/g,'');};
    var BAD=/(^|[^A-Z])(BUY|SELL|UP|DOWN|HIGHER|LOWER|INVEST|TRADE|CONFIRM|DEPOSIT|WITHDRAW|PLACE|ORDER|CLOSE)([^A-Z]|$)/;
    var vis=function(e){var r=e.getBoundingClientRect();return r.width>4&&r.height>4&&r.bottom>0&&r.right>0&&r.top<window.innerHeight;};
    var press=function(e,n){var t=['pointerdown','mousedown','pointerup','mouseup','click'];if(n===2)t.push('dblclick');t.forEach(function(k){e.dispatchEvent(new MouseEvent(k,{bubbles:true,cancelable:true,view:window}));});};
    var leaves=function(){return Array.prototype.filter.call(document.querySelectorAll('body *'),function(e){return e.children.length<=2&&vis(e)&&(e.textContent||'').length<70;});};
    """#

    private func setUpPair(_ inst: Instrument, _ direction: String, _ from: String) async {
        setupToken += 1
        let token = setupToken
        let name = SignalEngine.symbol(inst)
        let want = name.replacingOccurrences(of: "/", with: "")
        let label = from == platform.short ? "" : " (signal from \(from))"
        let common = ScanModel.jsCommon
        if platform == .olymp {
            var r = await web.run("(function(){" + common + "var want='\(want)';var top=leaves().filter(function(e){var r=e.getBoundingClientRect();return r.top<190&&r.left<650;});for(var i=0;i<top.length;i++){if(norm(top[i].textContent)===want)return 'already';}var c=top.filter(function(e){var n=norm(e.textContent);return /^[A-Z]{6}(OTC)?$/.test(n)||/^[A-Z]{3,12}$/.test(n)&&n.length>=5&&!BAD.test(e.textContent.toUpperCase());}).sort(function(a,b){return a.getBoundingClientRect().width*a.getBoundingClientRect().height-b.getBoundingClientRect().width*b.getBoundingClientRect().height;});if(!c.length)return 'noselector';press(c[0],1);return 'opened';})()")
            if token != setupToken { return }
            if r?.contains("already") == true { say("Pair already open in \(platform.name): \(name)\(label). Nothing traded.", .muted); return }
            if r == nil || r!.contains("noselector") { say("Could not find the asset button in \(platform.name). Open \(name) yourself\(label).", .muted); return }
            try? await Task.sleep(nanoseconds: 600_000_000)
            if token != setupToken { return }
            _ = await web.run("(function(){" + common + "var i=Array.prototype.filter.call(document.querySelectorAll('input'),vis)[0];if(!i)return 'noinput';i.focus();var set=Object.getOwnPropertyDescriptor(HTMLInputElement.prototype,'value').set;set.call(i,'\(name)');i.dispatchEvent(new Event('input',{bubbles:true}));return 'typed';})()")
            try? await Task.sleep(nanoseconds: 800_000_000)
            if token != setupToken { return }
            _ = await web.run("(function(){" + common + "var want='\(want)';var c=leaves().filter(function(e){var r=e.getBoundingClientRect();var n=norm(e.textContent);return r.top>90&&n.indexOf(want)===0&&n.indexOf('OTC')<0&&!BAD.test((e.textContent||'').toUpperCase());}).sort(function(a,b){return a.getBoundingClientRect().top-b.getBoundingClientRect().top;});if(!c.length)return 'notfound';press(c[0],1);return 'picked';})()")
            try? await Task.sleep(nanoseconds: 900_000_000)
            if token != setupToken { return }
            r = await web.run("(function(){" + common + "var want='\(want)';var t=leaves().filter(function(e){var r=e.getBoundingClientRect();return r.top<190&&r.left<650;});for(var i=0;i<t.length;i++){if(norm(t[i].textContent)===want)return 'ok';}return 'unsure';})()")
            if r?.contains("ok") == true { say("Pair set up in \(platform.name): \(name) \(direction)\(label). Nothing traded: you press the button.", .buy) }
            else { say("Tried to open \(name) in \(platform.name)\(label), but could not confirm it. Check the pair before you trade.", .muted) }
        } else {
            let r = await web.run("(function(){" + common + "var want='\(want)';var c=leaves().filter(function(e){var n=norm(e.textContent);return n.indexOf(want)===0&&n.length<=want.length+8&&!BAD.test((e.textContent||'').toUpperCase());}).sort(function(a,b){return a.getBoundingClientRect().left-b.getBoundingClientRect().left;});if(!c.length)return 'notfound';press(c[0],2);return 'picked';})()")
            if token != setupToken { return }
            if r?.contains("picked") == true { say("Pair set up in \(platform.name): \(name) \(direction)\(label) selected and its order window opened. Nothing traded: you press the button.", .buy) }
            else { say("\(name) was not found in the \(platform.name) Market Watch\(label). Add it there, or open it yourself.", .muted) }
        }
    }

    // ---------- chat with the bot from this tab ----------
    func ask(_ text: String) async {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return }
        let lower = t.lowercased()
        say("You", .muted)
        if lower == "keys" || lower.hasPrefix("key ") || lower.hasPrefix("key:") || lower.hasPrefix("removekey ") {
            let adding = lower.hasPrefix("key ") || lower.hasPrefix("key:")
            say(adding ? "key ********" : t)
            if adding { _ = SignalEngine.addKeys(String(t.dropFirst(4))) }
            else if lower.hasPrefix("removekey "), !(Int(t.dropFirst(10).trimmingCharacters(in: .whitespaces)).map { SignalEngine.removeKey($0) } ?? false) {
                say("Type  keys  to see the numbers, then for example  removekey 2", .danger)
            }
            say(SignalEngine.describeKeys())
            return
        }
        if lower == "ai" || lower == "ai on" || lower == "ai off" {
            if lower == "ai on" { Prefs.aiReview = true } else if lower == "ai off" { Prefs.aiReview = false }
            say("AI review is " + (Prefs.aiReview ? "ON" : "OFF") + ". When ON, the AI double-checks each signal while you wait for the entry time and cancels it if it clearly disagrees. Type  ai on  or  ai off.", .normal)
            return
        }
        say(t)
        if chatBusy { say("One moment, I'm still answering your last message.", .muted); return }
        chatBusy = true
        defer { chatBusy = false }
        var live = "App state: scan " + (auto ? "ON" : "off") + " (scanning pairs: " + watch.joined(separator: ", ") + "), Signals only " + (signalsOnly ? "ON" : "off") + ".\n"
        if planActive { live += "Waiting signal: \(planName) \(planDirection) at " + clock(entryAt, seconds: false) + ".\n" }
        if !recent.isEmpty { live += "Recent events:\n" + recent.joined(separator: "\n") + "\n" }
        let key = SignalEngine.loadKey()
        var named = SignalEngine.findPairs(t)
        if !named.isEmpty && !key.isEmpty {
            if named.count > 3 { named = Array(named.prefix(3)) }
            for i in named { live += ChatSession.describe(await SignalEngine.analyze(i)) }
        }
        say("Nector bot", .muted)
        let reply = await chat.ask(t, live: live)
        if let e = reply.error { say(e, .danger) } else if let r = reply.text { say(r) }
    }
}
