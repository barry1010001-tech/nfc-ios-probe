import Foundation
import CoreNFC

enum ProbeError: LocalizedError {
    case readingUnavailable
    case noSession
    case notConnected
    case busy
    case cancelled
    var errorDescription: String? {
        switch self {
        case .readingUnavailable: return "NFCTagReaderSession.readingAvailable=false (设备或 entitlement 不满足)"
        case .noSession:          return "60s 内未检测到标签 / session 未建立"
        case .notConnected:       return "标签未连接 (session 可能已失效)"
        case .busy:               return "上一条命令尚未返回"
        case .cancelled:          return "已手动停止"
        }
    }
}

protocol ProbeDelegate: AnyObject {
    func probeLog(_ line: String)
    func probeDidConnect(_ info: String)
    func probeDidInvalidate(_ error: Error)
}

/// Thin Core NFC wrapper: one `NFCTagReaderSession`, one connected MiFare tag,
/// async/await bridge over the completionHandler API. All session callbacks
/// and continuation mutations happen on the same serial queue.
final class NfcProbeEngine: NSObject, NFCTagReaderSessionDelegate {

    weak var delegate: ProbeDelegate?
    private let queue = DispatchQueue(label: "com.nfc.probe.session", qos: .userInitiated)
    private var session: NFCTagReaderSession?
    private var tagEnum: NFCTag?
    private var miFare: NFCMiFareTag?
    private var active: CheckedContinuation<[UInt8], Error>?

    private(set) var sessionStartedAt: Date?
    private(set) var connectedAt: Date?
    private(set) var lastInvalidatedAt: Date?
    /// Set by the UI: after invalidation, immediately start a new session so we
    /// can measure the "cooldown period between sessions" Apple mentions.
    var autoRestart = false
    var autoRestartAlert = "保持贴紧，自动重连测试"

    var connected: Bool { miFare != nil }

    /// Between the last invalidation and now, in seconds (includes user re-tap time).
    func cooldownDesc() -> String {
        guard let l = lastInvalidatedAt else { return "n/a(首次)" }
        return String(format: "%.2fs", Date().timeIntervalSince(l))
    }

    func start(alert: String) {
        queue.async {
            if self.session != nil { self.session?.invalidate() }
            // NFCReaderSession.readingAvailable is the gate Apple documents for
            // "is NFC tag reading usable on this device". A missing TAG
            // entitlement usually shows up here or as an immediate invalidate.
            guard NFCTagReaderSession.readingAvailable else {
                self.log("❌ \(ProbeError.readingUnavailable.errorDescription!)")
                self.log("   → 检查 Signing & Capabilities 的 Near Field Communication Tag Reading、")
                self.log("     entitlements 中 com.apple.developer.nfc.readersession.formats 含 TAG，")
                self.log("     以及 Apple Developer Program 付费账号（免费账号拿不到受限能力）。")
                return
            }
            // init(pollingOption:delegate:queue:) is marked deprecated in favour of
            // init(configuration:...) but remains available; avoids relying on
            // configuration fields that differ across SDK versions.
            let s = NFCTagReaderSession(pollingOption: .iso14443, delegate: self, queue: self.queue)
            s.alertMessage = alert
            self.session = s
            self.sessionStartedAt = Date()
            self.log("session begin  |  距上次失效 \(self.cooldownDesc())")
            s.begin()
        }
    }

    func stop() {
        queue.async {
            self.cancelPending(ProbeError.cancelled)
            self.session?.invalidate()
        }
    }

    func restartPolling() {
        queue.async { self.session?.restartPolling() }
    }

    /// Send a fully-framed command (payload + CRC_A are built by Ntag.frame).
    /// The returned bytes are RAW: they may or may not carry the response CRC_A;
    /// the caller strips/validates it and records which behaviour iOS uses.
    func send(_ framed: [UInt8]) async throws -> [UInt8] {
        guard let t = miFare else { throw ProbeError.notConnected }
        return try await withCheckedThrowingContinuation { cont in
            queue.async {
                guard self.active == nil else { cont.resume(throwing: ProbeError.busy); return }
                self.active = cont
                t.sendMiFareCommand(commandPacket: Data(framed)) { resp, err in
                    self.queue.async {
                        let c = self.active
                        self.active = nil
                        if let err { c?.resume(throwing: err) }
                        else { c?.resume(returning: [UInt8](resp)) }
                    }
                }
            }
        }
    }

    private func cancelPending(_ e: Error) {
        queue.async {
            let c = self.active
            self.active = nil
            c?.resume(throwing: e)
        }
    }

    private func log(_ s: String) {
        DispatchQueue.main.async { self.delegate?.probeLog(s) }
    }

    // MARK: - NFCTagReaderSessionDelegate

    func tagReaderSessionDidBecomeActive(_ session: NFCTagReaderSession) {
        log("session active  |  ready=\(session.isReady)")
    }

    func tagReaderSession(_ session: NFCTagReaderSession, didInvalidateWithError error: Error) {
        let ns = error as NSError
        queue.async {
            self.lastInvalidatedAt = Date()
            let alive = self.connectedAt.map { Date().timeIntervalSince($0) }
            let aliveTxt = alive == nil ? "n/a" : String(format: "%.2fs", alive!)
            self.log("❌ session invalidate | domain=\(ns.domain) code=\(ns.code) | \(ns.localizedDescription)")
            self.log("   本次连接存活 \(aliveTxt)（didInvalidate 时刻口径，含命令失败后的等待）")
            self.log("   常见码对照: readerTransceiveErrorTagConnectionLost=连接丢失, sessionInvalidationErrorSessionTimeout=超时, sessionInvalidationErrorUserCanceled=用户取消")
            self.cancelPending(error)
            self.tagEnum = nil
            self.miFare = nil
            self.session = nil
            let restart = self.autoRestart
            DispatchQueue.main.async { self.delegate?.probeDidInvalidate(error) }
            if restart {
                self.queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self, self.session == nil else { return }
                    self.start(alert: self.autoRestartAlert)
                }
            }
        }
    }

    func tagReaderSession(_ session: NFCTagReaderSession, didDetect tags: [NFCTag]) {
        guard let first = tags.first else { return }
        guard case let NFCTag.miFare(t) = first else {
            log("⚠️ 非 MiFare 标签: \(first)；需要 ISO14443A / MIFARE Ultralight")
            session.invalidate()
            return
        }
        queue.async {
            self.tagEnum = first
            self.cancelPending(ProbeError.cancelled)   // a restartPolling() re-detect
            session.connect(to: first) { [weak self] err in
                guard let self else { return }
                self.queue.async {
                    if let err {
                        self.log("connect 失败: \((err as NSError).domain)/\((err as NSError).code) \(err.localizedDescription)")
                        return
                    }
                    self.miFare = t
                    self.connectedAt = Date()
                    let gap = Date().timeIntervalSince(self.lastInvalidatedAt ?? self.sessionStartedAt ?? Date())
                    self.log("✅ 已连接 | UID=\(Hex.str([UInt8](t.identifier))) family=\(String(describing: t.mifareFamily)) | 距上次失效 \(String(format: "%.2f", gap))s")
                    DispatchQueue.main.async {
                        self.delegate?.probeDidConnect(Hex.str([UInt8](t.identifier)))
                    }
                }
            }
        }
    }
}
