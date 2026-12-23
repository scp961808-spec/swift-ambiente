#if canImport(AVFoundation)
import Foundation
import AVFoundation
import SwiftAmbientCore

public enum MicrophoneStatus: String {
    case stopped = "Detenido"
    case requestingPermission = "Solicitando permiso"
    case denied = "Permiso denegado"
    case starting = "Iniciando"
    case running = "Activo (micrófono)"
    case noSamples = "Activo (sin muestras DSP)"
    case interrupted = "Interrumpido"
    case failed = "Error de captura"
}

/// Exclusive microphone-only AVAudioEngine capture manager (v1.0.2).
/// - Serialized lifecycle on `audioControlQueue` via `AudioCaptureStateMachine`.
/// - Prevents self-triggered route-change restart loops.
/// - Cancels stale permission callbacks if `stop()` was called while awaiting permission.
/// - Explicitly prefers the built-in microphone (`AVAudioSession.Port.builtInMic`).
/// - Verifies that audio samples actually reach the DSP pipeline.
public final class MicrophoneCaptureManager {
    public var onFeatures: ((AudioFrameFeatures) -> Void)?
    public var onDroppedFrame: (() -> Void)?
    public var onStatusChange: ((MicrophoneStatus, String) -> Void)?

    private let engine = AVAudioEngine()
    private let audioControlQueue = DispatchQueue(label: "com.swiftambientpro.ipad.audioControl", qos: .userInitiated)
    private let dspQueue = DispatchQueue(label: "com.swiftambientpro.ipad.dsp", qos: .userInteractive)
    private let lifecycle = AudioCaptureStateMachine(selfReconfigureCooldownMs: 650)
    private let journal: EventJournal
    private let dsp: DspPipeline
    private let fftSize: Int
    private let maxSlots: Int

    // Pre-allocated reusable frame pool
    private let poolLock = NSLock()
    private var slotBuffers: [[Float]]
    private var freeSlots: [Int]
    private var pendingSlots: [(index: Int, count: Int, timestampMs: Int64, generation: Int64)] = []
    private var activeGeneration: Int64 = 0
    private var samplesDeliveredForGeneration: Int64 = 0
    private var wasRunningBeforeInterruption = false
    private var sampleWatchdogTimer: DispatchSourceTimer?
    public private(set) var droppedFramesCount: Int64 = 0
    public private(set) var activeInputDescription: String = "—"

    private var latencySamples: [Double] = []
    private let latencyLock = NSLock()

    public init(journal: EventJournal, fftSize: Int = 1024, maxPendingSlots: Int = 2) {
        self.journal = journal
        self.fftSize = (fftSize == 2048) ? 2048 : 1024
        self.maxSlots = max(2, min(4, maxPendingSlots))
        self.dsp = DspPipeline(sampleRate: 44_100, fftSize: self.fftSize, highPassForCarMic: true)
        self.slotBuffers = (0..<self.maxSlots).map { _ in [Float](repeating: 0, count: (fftSize == 2048) ? 2048 : 1024) }
        self.freeSlots = Array(0..<self.maxSlots)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        sampleWatchdogTimer?.cancel()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    public func configure(inputGain: Double, noiseGateMultiplier: Double) {
        dspQueue.async {
            self.dsp.configure(inputGain: inputGain, noiseGateMultiplier: noiseGateMultiplier)
        }
    }

    public func start() {
        audioControlQueue.async { [weak self] in
            guard let self = self else { return }
            guard let permGen = self.lifecycle.requestStart() else {
                self.journal.log(
                    component: "AUDIO",
                    severity: .info,
                    code: "MIC_START_IGNORED_DUPLICATE",
                    message: "Inicio ignorado porque la captura ya está en estado \(self.lifecycle.state.rawValue)"
                )
                return
            }

            self.updateStatus(.requestingPermission, detail: "Verificando permiso de micrófono")
            let session = AVAudioSession.sharedInstance()
            session.requestRecordPermission { [weak self] granted in
                guard let self = self else { return }
                self.audioControlQueue.async {
                    guard self.lifecycle.beginStarting(permissionGeneration: permGen, granted: granted, nowMs: Self.nowMs()) else {
                        if !granted && self.lifecycle.startIntentGeneration == permGen {
                            self.updateStatus(.denied, detail: "Activa el permiso de micrófono en Ajustes de iPadOS")
                            self.journal.log(component: "AUDIO", severity: .warn, code: "MIC_PERMISSION_DENIED", message: "Permiso de micrófono denegado")
                        } else {
                            self.journal.log(component: "AUDIO", severity: .info, code: "MIC_STALE_PERMISSION_IGNORED", message: "Callback de permiso tardío ignorado tras stop()")
                        }
                        return
                    }
                    self.beginEngineCaptureOnControlQueue()
                }
            }
        }
    }

    public func stop() {
        audioControlQueue.async { [weak self] in
            self?.stopOnControlQueue(reason: "solicitud_stop")
        }
    }

    public func latencySnapshot() -> LatencyStats {
        latencyLock.lock(); defer { latencyLock.unlock() }
        let sorted = latencySamples.sorted()
        guard !sorted.isEmpty else {
            return LatencyStats(sampleCount: 0, p50Ms: 0, p95Ms: 0, p99Ms: 0, unit: "ms", note: "Sin muestras DSP todavía")
        }
        func pct(_ p: Double) -> Double {
            sorted[max(0, min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded())))]
        }
        return LatencyStats(
            sampleCount: sorted.count,
            p50Ms: pct(0.50),
            p95Ms: pct(0.95),
            p99Ms: pct(0.99),
            unit: "ms",
            note: "Latencia FFT + bandas por frame en Accelerate/vDSP (\(fftSize) pts)"
        )
    }

    private func stopOnControlQueue(reason: String) {
        sampleWatchdogTimer?.cancel(); sampleWatchdogTimer = nil
        let needsTeardown = lifecycle.requestStop(nowMs: Self.nowMs())

        poolLock.lock()
        activeGeneration += 1
        samplesDeliveredForGeneration = 0
        for item in pendingSlots { freeSlots.append(item.index) }
        pendingSlots.removeAll()
        poolLock.unlock()

        if needsTeardown {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            lifecycle.markTeardownComplete(nowMs: Self.nowMs())
            journal.log(
                component: "AUDIO",
                severity: .info,
                code: "MIC_STOP",
                message: "Captura detenida y cola cancelada",
                fields: ["reason": reason]
            )
        }
        activeInputDescription = "—"
        updateStatus(.stopped, detail: "Micrófono inactivo")
    }

    private func beginEngineCaptureOnControlQueue() {
        updateStatus(.starting, detail: "Configurando micrófono integrado...")
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.record, mode: .measurement, options: [.mixWithOthers])
            try session.setActive(true)
            if let builtInMic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                try? session.setPreferredInput(builtInMic)
            }
        } catch {
            lifecycle.markStartFailed(nowMs: Self.nowMs())
            updateStatus(.failed, detail: "No se pudo configurar AVAudioSession")
            journal.log(component: "AUDIO", severity: .error, code: "AUDIO_SESSION_ERROR", message: error.localizedDescription)
            return
        }

        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else {
            lifecycle.markStartFailed(nowMs: Self.nowMs())
            updateStatus(.failed, detail: "Frecuencia de muestreo inválida")
            journal.log(component: "AUDIO", severity: .error, code: "AUDIO_INVALID_SAMPLE_RATE", message: "outputFormat sampleRate <= 0")
            return
        }

        poolLock.lock()
        activeGeneration += 1
        let gen = activeGeneration
        samplesDeliveredForGeneration = 0
        for item in pendingSlots { freeSlots.append(item.index) }
        pendingSlots.removeAll()
        poolLock.unlock()

        dspQueue.async {
            self.dsp.configure(sampleRate: format.sampleRate, highPassForCarMic: true)
            self.dsp.resetAnalysis()
        }

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: AVAudioFrameCount(fftSize), format: format) { [weak self] buffer, _ in
            self?.handleTapBuffer(buffer, generation: gen)
        }

        do {
            try engine.start()
            let signature = currentRouteSignature(session: session, sampleRate: Int(format.sampleRate))
            activeInputDescription = "\(signature.inputPortType) (\(signature.sampleRate) Hz)"
            lifecycle.markRunning(signature: signature, nowMs: Self.nowMs())
            updateStatus(.running, detail: "Esperando muestras DSP en \(activeInputDescription)...")
            journal.log(
                component: "AUDIO",
                severity: .info,
                code: "MIC_START",
                message: "AVAudioEngine iniciado",
                fields: [
                    "sampleRate": "\(signature.sampleRate)",
                    "fftSize": "\(fftSize)",
                    "inputPort": signature.inputPortType,
                    "generation": "\(gen)"
                ]
            )
            armSampleWatchdogOnControlQueue(generation: gen, sampleRate: signature.sampleRate)
        } catch {
            lifecycle.markStartFailed(nowMs: Self.nowMs())
            updateStatus(.failed, detail: "Error iniciando AVAudioEngine")
            journal.log(component: "AUDIO", severity: .error, code: "AUDIO_ENGINE_ERROR", message: error.localizedDescription)
        }
    }

    private func armSampleWatchdogOnControlQueue(generation: Int64, sampleRate: Int) {
        sampleWatchdogTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: audioControlQueue)
        timer.schedule(deadline: .now() + .milliseconds(2_500))
        timer.setEventHandler { [weak self] in
            guard let self = self, self.lifecycle.state == .running else { return }
            self.poolLock.lock()
            let sameGen = (self.activeGeneration == generation)
            let delivered = self.samplesDeliveredForGeneration
            self.poolLock.unlock()
            if sameGen && delivered == 0 {
                self.updateStatus(.noSamples, detail: "Sin muestras DSP tras 2.5 s (\(sampleRate) Hz)")
                self.journal.log(
                    component: "AUDIO",
                    severity: .warn,
                    code: "MIC_NO_SAMPLES_WARNING",
                    message: "No llegaron muestras al DSP tras 2.5 s de iniciar captura",
                    fields: ["inputPort": self.activeInputDescription, "sampleRate": "\(sampleRate)"]
                )
            }
        }
        sampleWatchdogTimer = timer
        timer.resume()
    }

    private func handleTapBuffer(_ buffer: AVAudioPCMBuffer, generation: Int64) {
        guard let channelData = buffer.floatChannelData?[0] else { return }
        let count = min(Int(buffer.frameLength), fftSize)
        guard count > 0 else { return }
        let nowMs = Self.nowMs()

        poolLock.lock()
        guard generation == activeGeneration else {
            poolLock.unlock()
            return
        }
        guard let slotIdx = freeSlots.popLast() else {
            droppedFramesCount += 1
            poolLock.unlock()
            onDroppedFrame?()
            return
        }
        slotBuffers[slotIdx].withUnsafeMutableBufferPointer { dst in
            dst.baseAddress!.assign(from: channelData, count: count)
        }
        pendingSlots.append((slotIdx, count, nowMs, generation))
        poolLock.unlock()

        dspQueue.async { [weak self] in
            self?.drainNextPendingSlot()
        }
    }

    private func drainNextPendingSlot() {
        poolLock.lock()
        guard let item = pendingSlots.first else {
            poolLock.unlock()
            return
        }
        pendingSlots.removeFirst()
        guard item.generation == activeGeneration else {
            freeSlots.append(item.index)
            poolLock.unlock()
            return
        }
        let samples = slotBuffers[item.index]
        poolLock.unlock()

        let features = dsp.process(samples: samples, count: item.count, timestampMs: item.timestampMs, captureGeneration: item.generation)

        poolLock.lock()
        freeSlots.append(item.index)
        let stillValid = (item.generation == activeGeneration)
        var isFirstSample = false
        if stillValid {
            samplesDeliveredForGeneration += 1
            isFirstSample = (samplesDeliveredForGeneration == 1)
        }
        poolLock.unlock()

        guard stillValid else { return }
        latencyLock.lock()
        latencySamples.append(features.processingLatencyMs)
        if latencySamples.count > 200 { latencySamples.removeFirst() }
        latencyLock.unlock()

        if isFirstSample {
            journal.log(
                component: "AUDIO",
                severity: .info,
                code: "MIC_FIRST_SAMPLE",
                message: "Primera muestra procesada por DSP",
                fields: ["inputPort": activeInputDescription, "latencyMs": String(format: "%.2f", features.processingLatencyMs)]
            )
            updateStatus(.running, detail: "Analizando en \(activeInputDescription) (\(fftSize) pts, sin grabación)")
        }

        onFeatures?(features)
    }

    @objc private func handleInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }

        audioControlQueue.async { [weak self] in
            guard let self = self else { return }
            switch type {
            case .began:
                self.wasRunningBeforeInterruption = (self.lifecycle.state == .running || self.lifecycle.state == .starting)
                self.stopOnControlQueue(reason: "interrupcion_audio")
                self.updateStatus(.interrupted, detail: "Sesión de audio interrumpida")
                self.journal.log(component: "AUDIO", severity: .warn, code: "AUDIO_INTERRUPTED", message: "Interrupción iniciada")
            case .ended:
                let optsRaw = (info[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
                let opts = AVAudioSession.InterruptionOptions(rawValue: optsRaw)
                if self.wasRunningBeforeInterruption && opts.contains(.shouldResume) {
                    self.wasRunningBeforeInterruption = false
                    self.journal.log(component: "AUDIO", severity: .info, code: "AUDIO_RESUMED", message: "Reanudando captura tras interrupción")
                    self.start()
                }
            @unknown default:
                break
            }
        }
    }

    @objc private func handleRouteChange(_ notification: Notification) {
        let info = notification.userInfo
        let reasonRaw = (info?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
        let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw)
        let kind = Self.mapRouteChangeReason(reason)

        audioControlQueue.async { [weak self] in
            guard let self = self else { return }
            let session = AVAudioSession.sharedInstance()
            let sampleRate = Int(self.engine.inputNode.outputFormat(forBus: 0).sampleRate)
            let newSig = sampleRate > 0 ? self.currentRouteSignature(session: session, sampleRate: sampleRate) : nil
            let decision = self.lifecycle.evaluateRouteChange(kind: kind, newSignature: newSig, nowMs: Self.nowMs())

            self.journal.log(
                component: "AUDIO",
                severity: .info,
                code: decision.shouldRestart ? "AUDIO_ROUTE_CHANGE_RESTART" : "AUDIO_ROUTE_CHANGE_IGNORED",
                message: decision.shouldRestart ? "Reiniciando captura por cambio de ruta real" : "Cambio de ruta ignorado",
                fields: [
                    "reason": kind.rawValue,
                    "decision": decision.reason,
                    "newPort": newSig?.inputPortType ?? "none",
                    "newRate": "\(newSig?.sampleRate ?? 0)"
                ]
            )

            guard decision.shouldRestart else { return }
            self.stopOnControlQueue(reason: "route_change_\(kind.rawValue)")
            if self.lifecycle.requestStart() != nil {
                _ = self.lifecycle.beginStarting(permissionGeneration: self.lifecycle.startIntentGeneration, granted: true, nowMs: Self.nowMs())
                self.beginEngineCaptureOnControlQueue()
            }
        }
    }

    private func currentRouteSignature(session: AVAudioSession, sampleRate: Int) -> AudioRouteSignature {
        if let input = session.currentRoute.inputs.first {
            return AudioRouteSignature(
                inputPortType: input.portType.rawValue,
                inputPortUID: input.uid,
                sampleRate: sampleRate
            )
        }
        return AudioRouteSignature(inputPortType: "none", inputPortUID: "none", sampleRate: sampleRate)
    }

    private static func mapRouteChangeReason(_ reason: AVAudioSession.RouteChangeReason?) -> AudioRouteChangeKind {
        guard let reason = reason else { return .unknown }
        switch reason {
        case .newDeviceAvailable: return .newDeviceAvailable
        case .oldDeviceUnavailable: return .oldDeviceUnavailable
        case .categoryChange: return .categoryChange
        case .override: return .override
        case .wakeFromSleep: return .wakeFromSleep
        case .noSuitableRouteForCategory: return .noSuitableRouteForCategory
        case .routeConfigurationChange: return .routeConfigurationChange
        case .unknown: return .unknown
        @unknown default: return .unknown
        }
    }

    private func updateStatus(_ status: MicrophoneStatus, detail: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onStatusChange?(status, detail)
        }
    }

    private static func nowMs() -> Int64 {
        Int64(ProcessInfo.processInfo.systemUptime * 1000.0)
    }
}
#endif
