import UIKit
import CoreNFC
import Darwin

/// Core NFC 实机探测台
///
/// 目的：
///  A) 复现/量化 Apple 工程师所述「连接后 ~20s 硬限制」；
///  B) 用与 Android v3.7 `NtagI2C.probeSignal()` 完全同口径的指标测 iPhone 场强；
///  C/D) 用 NS_REG 会话寄存器判断 iPhone 的场能否带动板上的 MCU（不只是 NTAG）。
///
/// 所有命令字节与已跑通的 v3.7 一致，仅额外附加 iOS 要求的 CRC_A。
/// 结果以 CSV 导出，列：
///   seq,ts_ms,phase,distance_mm,cmd,rtt_ms,ok,err_code,err_desc,resp_hex,nc_reg,ns_reg,note
final class ViewController: UIViewController, ProbeDelegate {

    private let engine = NfcProbeEngine()
    private let statusLabel = UILabel()
    private let summaryLabel = UILabel()
    private let logView = UITextView()
    private let distSeg = UISegmentedControl(items: ["0mm", "2mm", "5mm", "10mm"])
    private let restartBtn = UIButton(type: .system)

    private var t0 = Date()
    private var seq = 0
    private var rows: [String] = []
    private var phase = "IDLE"
    private var stopFlag = false
    private var runTask: Task<Void, Never>?
    private var didReportCrc = false
    private var didReportVersion = false
    private var lastNc = -1, lastNs = -1
    private var lastResult = ""

    private var distanceMm: Int { [0, 2, 5, 10][max(0, min(3, distSeg.selectedSegmentIndex))] }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "NFC 探测台"
        view.backgroundColor = .systemBackground
        engine.delegate = self
        distSeg.selectedSegmentIndex = 0
        buildUi()
        refreshStatus()
        log("机型=\(machineName())  iOS=\(UIDevice.current.systemVersion)")
        log("Core NFC readingAvailable=\(NFCTagReaderSession.readingAvailable)")
        log("命令集对齐 v3.7: GET_VERSION 60h / READ 30h ECh / FAST_WRITE A6 F0 FF +64B")
        log("选距离档位后依次跑 A/B/C/D；CSV 可导出后用 Excel 画成功率-距离曲线")
    }

    private func machineName() -> String {
        var s = utsname()
        uname(&s)
        let m = withUnsafePointer(to: &s.machine) { $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) } }
        return m
    }

    // MARK: - UI

    private func buildUi() {
        statusLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        statusLabel.numberOfLines = 0
        statusLabel.textColor = .secondaryLabel

        summaryLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        summaryLabel.numberOfLines = 0
        summaryLabel.textColor = .label

        logView.isEditable = false
        logView.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        logView.backgroundColor = .secondarySystemBackground
        logView.layer.cornerRadius = 8
        logView.text = ""
        logView.heightAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true

        let grid = UIStackView()
        grid.axis = .vertical
        grid.spacing = 6
        func row(_ items: [UIView]) {
            let r = UIStackView(arrangedSubviews: items)
            r.axis = .horizontal
            r.distribution = .fillEqually
            r.spacing = 6
            grid.addArrangedSubview(r)
        }
        row([button("A 20s存活", #selector(testAAction)),
             button("B 场强探针", #selector(testBAction)),
             button("C 单块带载", #selector(testCAction))])
        row([button("D 20块持续", #selector(testDAction)),
             button("停止", #selector(stopAction)),
             button("清空", #selector(clearAction))])
        row([button("导出 CSV", #selector(exportAction(_:))),
             button("复制日志", #selector(copyAction)),
             restartBtn])
        restartBtn.setTitle("自动重连: 关", for: .normal)
        restartBtn.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        restartBtn.backgroundColor = .secondarySystemFill
        restartBtn.layer.cornerRadius = 8
        restartBtn.addTarget(self, action: #selector(toggleRestart), for: .touchUpInside)
        restartBtn.heightAnchor.constraint(equalToConstant: 36).isActive = true

        let cap = UILabel()
        cap.text = "距离垫片（用纸片垫在手机与天线之间）"
        cap.font = .systemFont(ofSize: 11)
        cap.textColor = .secondaryLabel

        let stack = UIStackView(arrangedSubviews: [statusLabel, summaryLabel, cap, distSeg, grid, logView])
        stack.axis = .vertical
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
            stack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8)
        ])
    }

    private func button(_ title: String, _ sel: Selector) -> UIButton {
        let b = UIButton(type: .system)
        b.setTitle(title, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        b.backgroundColor = .secondarySystemFill
        b.layer.cornerRadius = 8
        b.addTarget(self, action: sel, for: .touchUpInside)
        b.heightAnchor.constraint(equalToConstant: 36).isActive = true
        return b
    }

    private func refreshStatus() {
        statusLabel.text = "phase=\(phase)  dist=\(distanceMm)mm  connected=\(engine.connected)"
            + "  距上次失效=\(engine.cooldownDesc())  rows=\(seq)"
        summaryLabel.text = lastResult.isEmpty ? "尚无测量结果" : lastResult
    }

    // MARK: - logging / CSV

    private func log(_ s: String) {
        DispatchQueue.main.async {
            let stamp = String(format: "%7.2fs", Date().timeIntervalSince(self.t0))
            let text = (self.logView.text ?? "") + "[\(stamp)] \(s)\n"
            // keep the visible log bounded; the CSV keeps everything
            if text.count > 60000 { self.logView.text = String(text.suffix(50000)) }
            else { self.logView.text = text }
            self.logView.scrollRangeToVisible(NSMakeRange((self.logView.text as NSString).length, 0))
            self.refreshStatus()
        }
    }

    private func csv(_ s: String) -> String {
        s.replacingOccurrences(of: ",", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    private func record(_ cmdLabel: String, _ rtt: Double, _ ok: Bool,
                        _ err: String, _ resp: String, _ nc: Int, _ ns: Int, _ note: String) {
        seq += 1
        let ts = Date().timeIntervalSince(t0) * 1000
        rows.append("\(seq),\(String(format: "%.1f", ts)),\(phase),\(distanceMm),\(csv(cmdLabel)),"
            + "\(String(format: "%.2f", rtt)),\(ok ? 1 : 0),\(csv(err)),\(csv(resp)),\(nc),\(ns),\(csv(note))")
    }

    private struct CmdResult {
        let body: [UInt8]?
        let rtt: Double
        let ok: Bool
        let err: String
        let respHex: String
    }

    /// Send one framed command, time it, strip/validate the response CRC_A and
    /// emit exactly one CSV row. Never throws: failures are data, not crashes.
    private func cmd(_ framed: [UInt8], label: String) async -> CmdResult {
        let t = Date()
        do {
            let raw = try await engine.send(framed)
            let rtt = Date().timeIntervalSince(t) * 1000
            let withCrc = CrcA.validate(raw)
            let body = withCrc ? Array(raw.dropLast(2)) : raw
            if !didReportCrc {
                didReportCrc = true
                log("📌 iOS 响应帧\(withCrc ? "含" : "不含") CRC_A（raw=\(raw.count)B body=\(body.count)B）—— 移植 NtagI2C 解析层必须按此处理")
            }
            var nc = -1, ns = -1
            if label.contains("ECh"), let b = body, let s = Ntag.parseSession(b) {
                nc = s.nc; ns = s.ns; lastNc = s.nc; lastNs = s.ns
            }
            record(label, rtt, true, "", Hex.str(body), nc, ns,
                   withCrc ? "resp含CRC_A" : "resp不含CRC_A")
            return CmdResult(body: body, rtt: rtt, ok: true, err: "", respHex: Hex.str(body))
        } catch {
            let e = error as NSError
            let rtt = Date().timeIntervalSince(t) * 1000
            let desc = "\(e.domain)/\(e.code): \(e.localizedDescription)"
            record(label, rtt, false, desc, "", lastNc, lastNs, "命令失败")
            return CmdResult(body: nil, rtt: rtt, ok: false, err: desc, respHex: "")
        }
    }

    private func readSession(_ label: String = "READ(ECh)") async -> Ntag.SessionRegs? {
        let r = await cmd(Ntag.read16(Ntag.SESSION_PAGE), label: label)
        guard let b = r.body, let s = Ntag.parseSession(b) else { return nil }
        return s
    }

    private func sectorSelect0() async {
        _ = await cmd(Ntag.selPass1(), label: "SECTOR_SELECT(C2 FF)")
        _ = await cmd(Ntag.selPass2(0), label: "SECTOR_SELECT(PASS2 s0)")
        log("sector=0（plus 的会话寄存器在 sector0 页 ECh；C2 的 passive ACK 抛异常属正常）")
    }

    private func ensureSession(_ alert: String) async throws {
        if engine.connected { return }
        engine.start(alert: alert)
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            if engine.connected { return }
            if stopFlag { throw ProbeError.cancelled }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw ProbeError.noSession
    }

    /// v3.7 NtagI2C.probeSignal() 同口径强度分：100*p*(0.72+0.28*lat), lat=clamp(1-(rtt-2)/30)
    private func strength(p: Double, rtt: Double) -> Int {
        let lat = max(0.0, min(1.0, 1.0 - (rtt - 2.0) / 30.0))
        return Int(round(100.0 * p * (0.72 + 0.28 * lat)))
    }

    private func gatePtReady(_ waitMs: Int) async -> Bool {
        let end = Date().addingTimeInterval(Double(waitMs) / 1000.0)
        while Date() < end {
            if stopFlag { return false }
            if let s = await readSession("GATE READ(ECh)"), s.ptWritePossible { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return false
    }

    // MARK: - Test A: 20 s connection survival

    private func testA() async {
        phase = "A_20S"
        log("=== A / 20s 连接存活 ===")
        log("保持手机紧贴天线不动；每 250ms 发一次 READ(ECh)（只读、不写 SRAM、不切 sector）")
        stopFlag = false
        do { try await ensureSession("保持贴紧，测连接存活时长") }
        catch { log("放弃: \(error.localizedDescription)"); return }
        await sectorSelect0()
        let start = Date()
        var lastOk = start
        var firstFail: Date?
        var fails = 0
        while !stopFlag && Date().timeIntervalSince(start) < 95 {
            let r = await cmd(Ntag.read16(Ntag.SESSION_PAGE), label: "A READ(ECh)")
            if r.ok { lastOk = Date() }
            else {
                fails += 1
                if firstFail == nil { firstFail = Date(); log("⚠️ 首个命令失败 @ \(String(format: "%.2f", firstFail!.timeIntervalSince(start)))s  \(r.err)") }
                if !engine.connected && fails >= 2 { break }
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        let alive = lastOk.timeIntervalSince(start)
        let total = Date().timeIntervalSince(start)
        let ff = firstFail == nil ? "无" : String(format: "%.2fs", firstFail!.timeIntervalSince(start))
        let verdict = alive >= 40 ? "✅ 够覆盖 40-75s 刷图窗口" : "❌ 不够覆盖 40-75s 刷图窗口（v3.7 实机耗时口径）"
        log(">>> A 结果: 最后成功 @ \(String(format: "%.2f", alive))s / 总时长 \(String(format: "%.2f", total))s / 首个失败 \(ff) / 失败数 \(fails)")
        log(">>> 判据: \(verdict)")
        lastResult = "A 连接存活 \(String(format: "%.1f", alive))s（首个失败 \(ff)）→ \(verdict)"
        refreshStatus()
    }

    // MARK: - Test B: field strength, same metric as v3.7

    private func testB() async {
        phase = "B_FIELD"
        log("=== B / 场强探针（v3.7 probeSignal 同口径）===")
        stopFlag = false
        do { try await ensureSession("保持贴紧，测场强（60 次 GET_VERSION）") }
        catch { log("放弃: \(error.localizedDescription)"); return }
        let rounds = 60
        var ok = 0, n = 0
        var sum = 0.0
        for _ in 0..<rounds {
            if stopFlag { break }
            let r = await cmd(Ntag.getVersion(), label: "GET_VERSION(60h)")
            if r.ok, let b = r.body, b.count >= 8 {
                ok += 1; n += 1; sum += r.rtt
                if !didReportVersion {
                    didReportVersion = true
                    log("📌 \(Ntag.describeVersion(b))")
                }
            }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        let p = Double(ok) / Double(rounds)
        let rtt = n == 0 ? 99.0 : sum / Double(n)
        let s = strength(p: p, rtt: rtt)
        let pass = s >= 80 && p >= 0.95
        log(">>> B 结果: 成功 \(ok)/\(rounds)=\(String(format: "%.3f", p)) 平均RTT \(String(format: "%.2f", rtt))ms 强度分 \(s)")
        log(">>> 判据: 强度>=80 且成功率>=0.95 → \(pass ? "✅ 刷图位置合格" : "❌ 刷图位置不合格")")
        log("    对照：安卓机在同一位置跑「我的NFC」检测，得到的是同一个公式的分数")
        lastResult = "B 强度分 \(s)（成功 \(String(format: "%.0f", p*100))% / RTT \(String(format: "%.1f", rtt))ms）→ \(pass ? "合格" : "不合格")"
        refreshStatus()
    }

    // MARK: - Test C: can the iPhone field power the MCU? (single block)

    private func testC() async {
        phase = "C_LOAD1"
        log("=== C / 单块带载（NS_REG 判据）===")
        log("⚠️ 会往板子 SRAM 写 1 个 64B 测试块；测完请断电重启板子复位状态机")
        stopFlag = false
        do { try await ensureSession("保持贴紧，单块带载测试") }
        catch { log("放弃: \(error.localizedDescription)"); return }
        await sectorSelect0()
        let base = await readSession()
        log("基线 \(base?.desc ?? "读取失败")")
        let block: [UInt8] = (0..<64).map { UInt8($0) }
        let w = await cmd(Ntag.fastWrite(block), label: "FAST_WRITE(A6,69B)")
        log("📌 4-bit ACK 行为: resp=\(w.respHex.isEmpty ? "(空)" : w.respHex) err=\(w.err.isEmpty ? "(无异常)" : w.err)")
        log("   按 v3.7 已知结论：Android 会因 4-bit ACK 抛 IOException 但标签已执行 → 不重试，只看 NS_REG 轨迹")
        var sawI2cReady = false, returnedRfLocked = false, baseNs = base?.ns ?? -1
        for i in 0..<25 {
            if stopFlag { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
            guard let s = await readSession("C READ(ECh)") else { continue }
            if s.ns != baseNs { sawI2cReady = true }
            if sawI2cReady && s.rfLocked && s.ns != baseNs { returnedRfLocked = true }
            if sawI2cReady && s.ns == baseNs { returnedRfLocked = true }
            log("  [\(i)] \(s.desc)")
        }
        let verdict: String
        if sawI2cReady && returnedRfLocked { verdict = "✅ NS_REG 出现变化并回落 → iPhone 场带动了 MCU 读走 SRAM" }
        else if sawI2cReady { verdict = "⚠️ NS_REG 变化但未回落，MCU 可能未起或太慢" }
        else { verdict = "❌ NS_REG 全程无变化：只点亮了 NTAG，MCU/升压未被带动" }
        log(">>> C 结果: \(verdict)")
        lastResult = "C 带载: \(verdict)"
        refreshStatus()
    }

    // MARK: - Test D: sustained 20-block stream with the v3.7 arbiter gate

    private func testD() async {
        phase = "D_STREAM"
        log("=== D / 20 块持续带载（含 gatePtReady 门控）===")
        log("⚠️ 会往板子 SRAM 连写 20 个 64B 块；测完请断电重启板子")
        stopFlag = false
        do { try await ensureSession("保持贴紧，20 块持续带载测试") }
        catch { log("放弃: \(error.localizedDescription)"); return }
        await sectorSelect0()
        let start = Date()
        var written = 0, gateTimeouts = 0, errs = 0
        for i in 0..<20 {
            if stopFlag || !engine.connected { break }
            if !(await gatePtReady(400)) {
                gateTimeouts += 1
                log("GATE 超时 @块\(i)（NS_REG 未给出 RF_LOCKED）")
                break
            }
            let block: [UInt8] = (0..<64).map { UInt8(($0 + i) & 0xFF) }
            let w = await cmd(Ntag.fastWrite(block), label: "D FAST_WRITE#\(i)")
            if !w.ok { errs += 1 }
            written += 1
            try? await Task.sleep(nanoseconds: 6_000_000)  // SW3648 块间隔
        }
        let dt = Date().timeIntervalSince(start)
        log(">>> D 结果: 发块 \(written)/20 用时 \(String(format: "%.2f", dt))s ACK异常 \(errs) GATE超时 \(gateTimeouts) 连接\(engine.connected ? "仍在" : "已断")")
        log("    推算完整 452 块约需 \(String(format: "%.0f", dt / max(1, Double(written)) * 452))s，对照 A 的连接存活时长即可判断能否刷完整图")
        lastResult = "D 发块 \(written)/20，\(String(format: "%.1f", dt))s，异常 \(errs)，连接\(engine.connected ? "在" : "断")"
        refreshStatus()
    }

    // MARK: - actions

    @objc private func testAAction() { run { await self.testA() } }
    @objc private func testBAction() { run { await self.testB() } }
    @objc private func testCAction() { run { await self.testC() } }
    @objc private func testDAction() { run { await self.testD() } }

    private func run(_ body: @escaping () async -> Void) {
        guard runTask == nil || runTask!.isCancelled else { log("已有测试在跑，先点「停止」"); return }
        stopFlag = false
        runTask = Task { await body(); await MainActor.run { self.runTask = nil } }
    }

    @objc private func stopAction() {
        stopFlag = true
        runTask?.cancel()
        runTask = nil
        engine.autoRestart = false
        restartBtn.setTitle("自动重连: 关", for: .normal)
        engine.stop()
        log("⏹ 已停止")
    }

    @objc private func clearAction() {
        rows.removeAll(); seq = 0; t0 = Date()
        logView.text = ""
        lastResult = ""
        didReportCrc = false; didReportVersion = false
        log("日志与 CSV 已清空")
    }

    @objc private func toggleRestart() {
        engine.autoRestart.toggle()
        restartBtn.setTitle("自动重连: \(engine.autoRestart ? "开" : "关")", for: .normal)
        log("自动重连 \(engine.autoRestart ? "开" : "关")：session 失效后 0.25s 自动新建，用于测 cooldown")
    }

    @objc private func copyAction() {
        UIPasteboard.general.string = logView.text
        log("日志已复制到剪贴板")
    }

    @objc private func exportAction(_ sender: UIButton) {
        let head = "seq,ts_ms,phase,distance_mm,cmd,rtt_ms,ok,err_code,err_desc,resp_hex,nc_reg,ns_reg,note\n"
        let body = head + rows.joined(separator: "\n") + "\n"
        let name = "nfc_probe_\(Int(Date().timeIntervalSince1970)).csv"
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(name)
        do {
            try body.write(to: url, atomically: true, encoding: .utf8)
            log("CSV 已写出: \(name)（\(rows.count) 行）")
            let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            vc.popoverPresentationController?.sourceView = sender
            present(vc, animated: true)
        } catch { log("导出失败: \(error)") }
    }

    // MARK: - ProbeDelegate

    func probeLog(_ line: String) { log(line) }

    func probeDidConnect(_ info: String) {
        log("didConnect UID=\(info)")
        refreshStatus()
    }

    func probeDidInvalidate(_ error: Error) {
        let e = error as NSError
        log("didInvalidate  domain=\(e.domain) code=\(e.code) | 距上次失效 \(engine.cooldownDesc())")
        refreshStatus()
    }
}
