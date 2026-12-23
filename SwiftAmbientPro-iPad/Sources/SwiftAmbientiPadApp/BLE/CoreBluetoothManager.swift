#if canImport(CoreBluetooth)
import Foundation
import CoreBluetooth
import SwiftAmbientCore

public protocol CoreBluetoothManagerDelegate: AnyObject {
    func bleManager(_ manager: CoreBluetoothManager, didChangeState state: BleConnectionState, detail: String)
    func bleManager(_ manager: CoreBluetoothManager, didUpdateDiscoveredDevices devices: [DiscoveredBleDevice])
    func bleManager(_ manager: CoreBluetoothManager, didSelectProfile result: ProfileSelectionResult)
    func bleManager(_ manager: CoreBluetoothManager, didChangeInitPhase phase: BleInitPhase, detail: String)
    func bleManager(_ manager: CoreBluetoothManager, didFinishInitialization profile: ProtocolEncoder)
    func bleManager(_ manager: CoreBluetoothManager, didConfirmWrite commandId: UInt64, latencyMs: Int64)
    func bleManager(_ manager: CoreBluetoothManager, didReceiveControllerResponse hex: String)
}

/// Native CoreBluetooth transport (v1.0.2) with:
/// - Explicit device selection (never silently connects to the first unknown peripheral).
/// - Respects `preferredProfileId` when compatible with real discovered GATT services/characteristics.
/// - Distinct lifecycle states: scanning -> connecting -> discovering -> initializing -> ready.
/// - Handles `didUpdateNotificationStateFor` and `didUpdateValueFor` callbacks.
/// - Never counts write-without-response as GATT confirmation or GATT ACK as physical output.
/// - No automatic protocol sweeping or random commands.
public final class CoreBluetoothManager: NSObject {
    public weak var delegate: CoreBluetoothManagerDelegate?

    private let bleQueue = DispatchQueue(label: "com.swiftambientpro.ipad.ble", qos: .userInitiated)
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?
    private var discoveredPeripherals: [UUID: (peripheral: CBPeripheral, info: DiscoveredBleDevice)] = [:]
    private var discoveredServiceModels: [DiscoveredGattService] = []
    private var pendingCharacteristicServiceIds: Set<String> = []

    private let commandQueue = BleCommandQueue()
    private let scheduler = PredictiveBleScheduler(minWriteGapMs: 50, defaultCadenceMs: 100, maxCadenceMs: 350)
    private let reconnectPolicy = ReconnectPolicy()
    private let journal: EventJournal

    private var preferredProfileId: String? = "ledble_ffe0_v1"
    private var targetPeripheralId: UUID?
    private var activeProfile: ProtocolEncoder = ProtocolRegistry.defaultProfile()
    private var lastSelectionResult: ProfileSelectionResult?

    private var state: BleConnectionState = .disconnected
    private var initPhase: BleInitPhase = .idle
    private var operationState: BleOperationState = .idle
    private var generation: Int64 = 1
    private var nextCommandId: UInt64 = 1
    private var pendingHandshakeCommandIds: Set<UInt64> = []
    private var expectedNotifyEnableCharUUID: String?

    private var dispatchTimer: DispatchSourceTimer?
    private var scanTimer: DispatchSourceTimer?
    private var writeTimeoutTimer: DispatchSourceTimer?
    private var initTimeoutTimer: DispatchSourceTimer?
    private var handshakeSettleTimer: DispatchSourceTimer?
    private var autoReconnect = true
    private var userExplicitScan = false

    public init(journal: EventJournal) {
        self.journal = journal
        super.init()
        self.central = CBCentralManager(delegate: self, queue: bleQueue)
    }

    public var currentState: BleConnectionState { state }
    public var currentProfile: ProtocolEncoder { activeProfile }
    public var currentInitPhase: BleInitPhase { initPhase }

    public func setAutoReconnect(_ enabled: Bool) {
        bleQueue.async { self.autoReconnect = enabled }
    }

    public func setPreferredProfileId(_ id: String?) {
        bleQueue.async {
            let trimmed = id?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.preferredProfileId = (trimmed?.isEmpty == false) ? trimmed : nil
            self.commandQueue.updateSessionMetadata(requestedProfileId: self.preferredProfileId ?? "auto")
        }
    }

    public func setSelectedPeripheralId(_ uuidString: String?) {
        bleQueue.async {
            if let s = uuidString?.trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = UUID(uuidString: s) {
                self.targetPeripheralId = parsed
                self.commandQueue.updateSessionMetadata(selectedPeripheralMaskedId: FrameUtils.maskIdentifier(s))
            } else {
                self.targetPeripheralId = nil
                self.commandQueue.updateSessionMetadata(selectedPeripheralMaskedId: "—")
            }
        }
    }

    public func clearSelectedPeripheral() {
        bleQueue.async {
            self.targetPeripheralId = nil
            self.commandQueue.updateSessionMetadata(selectedPeripheralMaskedId: "—")
            self.journal.log(component: "BLE", severity: .info, code: "SELECTED_PERIPHERAL_CLEARED", message: "Selección guardada de controlador eliminada")
        }
    }

    public func startScanAndConnect() {
        bleQueue.async {
            guard self.central.state == .poweredOn else {
                self.updateState(.disconnected, detail: "Bluetooth apagado o no autorizado")
                return
            }
            self.userExplicitScan = true
            self.reconnectPolicy.begin(nowMs: Self.nowMs())
            self.beginScanLocked(reason: self.targetPeripheralId == nil ? "escaneo_manual_sin_objetivo" : "buscando_objetivo_guardado")
        }
    }

    public func connect(toDeviceId uuidString: String) {
        bleQueue.async {
            guard let uuid = UUID(uuidString: uuidString),
                  let entry = self.discoveredPeripherals[uuid] else {
                self.journal.log(component: "BLE", severity: .warn, code: "DEVICE_NOT_FOUND", message: "El dispositivo seleccionado ya no está en la lista de escaneo")
                return
            }
            self.targetPeripheralId = uuid
            self.userExplicitScan = false
            self.connectToPeripheralLocked(entry.peripheral, name: entry.info.name, reason: "seleccion_manual_usuario")
        }
    }

    /// Switches manually between compatible profiles for the currently connected peripheral
    /// and re-runs initialization cleanly without sweeping protocols or sending random commands.
    public func selectProfileManually(_ profileId: String) {
        bleQueue.async {
            self.preferredProfileId = profileId
            self.commandQueue.updateSessionMetadata(requestedProfileId: profileId)

            guard let p = self.peripheral, p.state == .connected, !self.discoveredServiceModels.isEmpty else {
                self.journal.log(
                    component: "BLE",
                    severity: .info,
                    code: "PROFILE_PREFERENCE_SAVED",
                    message: "Perfil preferido actualizado a \(profileId); se aplicará al conectar",
                    fields: ["requestedProfileId": profileId]
                )
                return
            }

            self.generation += 1
            self.operationState = .idle
            self.cancelInitTimersLocked()
            self.writeTimeoutTimer?.cancel(); self.writeTimeoutTimer = nil
            self.pendingHandshakeCommandIds.removeAll()
            self.commandQueue.clearAll()
            self.scheduler.reset()

            self.applyProfileAndBeginInitializationLocked(peripheral: p, services: self.discoveredServiceModels)
        }
    }

    public func disconnectManually() {
        bleQueue.async {
            self.reconnectPolicy.pauseByUser()
            self.userExplicitScan = false
            self.generation += 1
            self.operationState = .idle
            self.setInitPhase(.idle, detail: "Desconectado")
            self.cancelTimersLocked()
            self.central.stopScan()
            self.commandQueue.clearAll()
            self.pendingHandshakeCommandIds.removeAll()
            if let p = self.peripheral {
                self.central.cancelPeripheralConnection(p)
            }
            self.peripheral = nil
            self.writeCharacteristic = nil
            self.notifyCharacteristic = nil
            self.discoveredServiceModels.removeAll()
            self.pendingCharacteristicServiceIds.removeAll()
            self.updateState(.disconnected, detail: "Desconectado por el usuario")
            self.journal.log(component: "BLE", severity: .info, code: "USER_DISCONNECT", message: "Desconexión manual solicitada")
        }
    }

    public func enqueuePower(on: Bool) {
        bleQueue.async {
            self.enqueueLocked(kind: .power, bytes: self.activeProfile.encodePower(on: on), maxAgeMs: 5_000, label: on ? "power_on" : "power_off")
        }
    }

    public func enqueueRgb(_ rgb: Rgb, isBeat: Bool = false) {
        bleQueue.async {
            self.enqueueLocked(kind: isBeat ? .beatRgb : .rgb, bytes: self.activeProfile.encodeRgb(rgb), maxAgeMs: 600, label: rgb.hexString)
        }
    }

    public func enqueueBrightness(percent: Int) {
        bleQueue.async {
            self.enqueueLocked(kind: .brightness, bytes: self.activeProfile.encodeBrightness(percent: percent), maxAgeMs: 3_000, label: "brightness_\(percent)")
        }
    }

    public func recordManualPhysicalConfirmation(note: String) {
        bleQueue.async {
            self.commandQueue.recordManualPhysicalConfirmation(note: note)
            self.journal.log(component: "BLE", severity: .info, code: "PHYSICAL_CONFIRM_MANUAL", message: note)
        }
    }

    public func recordManualNoChangeReport(note: String) {
        bleQueue.async {
            self.commandQueue.recordManualNoChangeReport(note: note)
            self.journal.log(component: "BLE", severity: .warn, code: "PHYSICAL_NO_CHANGE_MANUAL", message: note)
        }
    }

    public func telemetrySnapshot() -> BleTelemetryCounters {
        commandQueue.snapshotTelemetry()
    }

    public func latencySnapshot() -> LatencyStats {
        let p = scheduler.latencyPercentilesMs()
        return LatencyStats(
            sampleCount: p.count,
            p50Ms: p.p50,
            p95Ms: p.p95,
            p99Ms: p.p99,
            unit: "ms",
            note: "Latencia entre escritura con respuesta y callback GATT confirmado (no incluye sin-respuesta ni tiempo físico LED)."
        )
    }

    private func enqueueLocked(kind: BleCommandKind, bytes: [UInt8], maxAgeMs: Int64, label: String, forceWithResponse: Bool? = nil) {
        let cmd = BleCommand(
            id: nextCommandId,
            kind: kind,
            bytes: bytes,
            generation: generation,
            createdAtMs: Self.nowMs(),
            maxAgeMs: maxAgeMs,
            requiresResponse: forceWithResponse,
            label: label
        )
        nextCommandId += 1
        commandQueue.enqueue(cmd, currentGeneration: generation)
        if kind == .handshake {
            pendingHandshakeCommandIds.insert(cmd.id)
        }
        journal.log(
            component: "BLE",
            severity: .info,
            code: "RGB_QUEUED",
            message: label,
            fields: [
                "kind": kind.rawValue,
                "commandId": "\(cmd.id)",
                "profile": activeProfile.id,
                "hex": FrameUtils.toHexString(bytes)
            ]
        )
        ensureDispatchLoopLocked()
    }

    private func beginScanLocked(reason: String) {
        central.stopScan()
        scanTimer?.cancel()
        discoveredPeripherals.removeAll()
        publishDiscoveredDevicesLocked()
        updateState(.scanning, detail: targetPeripheralId == nil ? "Elige un controlador en Ajustes o lista..." : "Buscando controlador guardado...")

        let ffe0 = CBUUID(string: "FFE0")
        let fff0 = CBUUID(string: "FFF0")
        central.scanForPeripherals(withServices: [ffe0, fff0], options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        journal.log(
            component: "BLE",
            severity: .info,
            code: "SCAN_START",
            message: "Escaneo BLE acotado iniciado (FFE0/FFF0)",
            fields: [
                "reason": reason,
                "targetMaskedId": targetPeripheralId.map { FrameUtils.maskIdentifier($0.uuidString) } ?? "ninguno"
            ]
        )

        let timer = DispatchSource.makeTimerSource(queue: bleQueue)
        timer.schedule(deadline: .now() + .seconds(15))
        timer.setEventHandler { [weak self] in
            guard let self = self, self.state == .scanning else { return }
            self.central.stopScan()
            let count = self.discoveredPeripherals.count
            if count > 0 && self.targetPeripheralId == nil {
                self.updateState(.disconnected, detail: "Se encontraron \(count) dispositivos; elige uno manualmente")
            } else {
                self.updateState(.disconnected, detail: "Tiempo de búsqueda agotado")
            }
            self.journal.log(
                component: "BLE",
                severity: .warn,
                code: "SCAN_TIMEOUT",
                message: count > 0 ? "Escaneo finalizado con \(count) candidatos sin selección automática" : "Sin controlador LED compatible tras 15 s",
                fields: ["candidates": "\(count)"]
            )
        }
        scanTimer = timer
        timer.resume()
    }

    private func connectToPeripheralLocked(_ peripheral: CBPeripheral, name: String, reason: String) {
        scanTimer?.cancel(); scanTimer = nil
        central.stopScan()
        self.peripheral = peripheral
        peripheral.delegate = self
        generation += 1
        operationState = .idle
        setInitPhase(.idle, detail: "Conectando")
        discoveredServiceModels.removeAll()
        pendingCharacteristicServiceIds.removeAll()
        writeCharacteristic = nil
        notifyCharacteristic = nil

        let masked = FrameUtils.maskIdentifier(peripheral.identifier.uuidString)
        commandQueue.updateSessionMetadata(selectedPeripheralMaskedId: masked)
        updateState(.connecting, detail: "Conectando a \(name) (\(masked))")
        journal.log(
            component: "BLE",
            severity: .info,
            code: "CONNECT_START",
            message: "Conectando a \(name)",
            fields: ["maskedId": masked, "reason": reason, "generation": "\(generation)"]
        )
        central.connect(peripheral, options: nil)
    }

    private func applyProfileAndBeginInitializationLocked(peripheral: CBPeripheral, services: [DiscoveredGattService]) {
        let selection = ProtocolRegistry.selectProfile(
            preferredProfileId: preferredProfileId,
            deviceName: peripheral.name,
            services: services
        )
        lastSelectionResult = selection
        activeProfile = ProtocolRegistry.byId(selection.profileId) ?? ProtocolRegistry.defaultProfile()

        commandQueue.updateSessionMetadata(
            requestedProfileId: selection.requestedProfileId ?? "auto",
            appliedProfileId: activeProfile.id,
            selectionReason: selection.appliedReason,
            mismatchReason: selection.mismatchReason ?? ""
        )

        if let mismatch = selection.mismatchReason {
            journal.log(
                component: "BLE",
                severity: .warn,
                code: "PROFILE_MISMATCH",
                message: mismatch,
                fields: [
                    "requestedProfileId": selection.requestedProfileId ?? "auto",
                    "appliedProfileId": activeProfile.id,
                    "compatible": selection.compatibleProfileIds.joined(separator: ",")
                ]
            )
        }

        journal.log(
            component: "BLE",
            severity: .info,
            code: "PROFILE_SELECTED",
            message: "Perfil aplicado: \(activeProfile.id) (\(selection.appliedReason))",
            fields: [
                "requestedProfileId": selection.requestedProfileId ?? "auto",
                "appliedProfileId": activeProfile.id,
                "reason": selection.appliedReason,
                "usedFallback": "\(selection.usedFallback)",
                "compatible": selection.compatibleProfileIds.joined(separator: ",")
            ]
        )

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.delegate?.bleManager(self, didSelectProfile: selection)
        }

        // Bind characteristics strictly to the active profile and actually discovered properties.
        guard let matchedService = peripheral.services?.first(where: {
            ProtocolRegistry.uuidMatches($0.uuid.uuidString, activeProfile.serviceUUID)
        }),
        let chars = matchedService.characteristics else {
            setInitPhase(.failed, detail: "Servicio no disponible para \(activeProfile.id)")
            updateState(.degraded, detail: "Servicio \(ProtocolRegistry.shortUUID(activeProfile.serviceUUID)) no encontrado")
            journal.log(component: "BLE", severity: .error, code: "INIT_FAILED_NO_SERVICE", message: "No se encontró servicio requerido por \(activeProfile.id)")
            return
        }

        let foundWrite = chars.first { ch in
            ProtocolRegistry.uuidMatches(ch.uuid.uuidString, activeProfile.writeCharUUID) &&
            (ch.properties.contains(.write) || ch.properties.contains(.writeWithoutResponse))
        }
        let foundNotify = activeProfile.notifyCharUUID.flatMap { notifyUUID in
            chars.first { ch in
                ProtocolRegistry.uuidMatches(ch.uuid.uuidString, notifyUUID) &&
                (ch.properties.contains(.notify) || ch.properties.contains(.indicate))
            }
        }

        writeCharacteristic = foundWrite
        notifyCharacteristic = foundNotify

        let writeShort = foundWrite.map { ProtocolRegistry.shortUUID($0.uuid.uuidString) } ?? "ninguna"
        let notifyShort = foundNotify.map { ProtocolRegistry.shortUUID($0.uuid.uuidString) } ?? "ninguna"
        let writeProps = foundWrite.map { Self.describeProperties($0.properties).joined(separator: "|") } ?? "none"

        commandQueue.updateSessionMetadata(writeCharUUID: writeShort, notifyCharUUID: notifyShort)

        guard foundWrite != nil else {
            setInitPhase(.failed, detail: "Sin característica de escritura compatible")
            updateState(.degraded, detail: "No se encontró \(ProtocolRegistry.shortUUID(activeProfile.writeCharUUID)) con escritura")
            journal.log(
                component: "BLE",
                severity: .error,
                code: "INIT_FAILED_NO_WRITE_CHAR",
                message: "Falta característica de escritura compatible para \(activeProfile.id)",
                fields: ["expectedChar": ProtocolRegistry.shortUUID(activeProfile.writeCharUUID)]
            )
            return
        }

        // Transition to INITIALIZING (never mark READY before notifications & handshake finish!)
        updateState(.initializing, detail: "Inicializando \(activeProfile.displayName)...")
        journal.log(
            component: "BLE",
            severity: .info,
            code: "INIT_START",
            message: "Iniciando secuencia de inicialización para \(activeProfile.id)",
            fields: [
                "writeChar": writeShort,
                "writeProps": writeProps,
                "notifyChar": notifyShort
            ]
        )

        if let nch = foundNotify {
            setInitPhase(.enablingNotifications, detail: "Habilitando notificaciones en \(notifyShort)")
            expectedNotifyEnableCharUUID = nch.uuid.uuidString
            peripheral.setNotifyValue(true, for: nch)
            armInitTimeoutLocked(expectedPhase: .enablingNotifications, generation: generation) { [weak self] in
                guard let self = self else { return }
                self.journal.log(
                    component: "BLE",
                    severity: .warn,
                    code: "NOTIFY_ENABLE_TIMEOUT",
                    message: "Timeout habilitando notificaciones en \(notifyShort); continuando con handshake"
                )
                self.expectedNotifyEnableCharUUID = nil
                self.beginHandshakeLocked()
            }
        } else {
            beginHandshakeLocked()
        }
    }

    private func beginHandshakeLocked() {
        let frames = activeProfile.handshakeFrames()
        guard !frames.isEmpty else {
            completeInitializationLocked(reason: "perfil_sin_handshake")
            return
        }

        setInitPhase(.sendingHandshake, detail: "Enviando \(frames.count) tramas de inicialización")
        pendingHandshakeCommandIds.removeAll()
        let gen = generation

        journal.log(
            component: "BLE",
            severity: .info,
            code: "INIT_HANDSHAKE_ENQUEUED",
            message: "Encolando \(frames.count) tramas de inicialización",
            fields: ["profile": activeProfile.id, "frames": "\(frames.count)"]
        )

        for (index, frame) in frames.enumerated() {
            enqueueLocked(
                kind: .handshake,
                bytes: frame,
                maxAgeMs: 5_000,
                label: "handshake_\(index + 1)",
                forceWithResponse: true
            )
        }

        // Wait up to 3.5 s for handshake writes to dispatch/acknowledge; never hang forever.
        armInitTimeoutLocked(expectedPhase: .sendingHandshake, generation: gen, delaySeconds: 3.5) { [weak self] in
            guard let self = self else { return }
            self.journal.log(
                component: "BLE",
                severity: .warn,
                code: "INIT_HANDSHAKE_TIMEOUT",
                message: "Inicialización completada tras espera de confirmación de handshake"
            )
            self.pendingHandshakeCommandIds.removeAll()
            self.completeInitializationLocked(reason: "handshake_timeout_parcial")
        }
    }

    private func handleHandshakeProgressLocked(completedCommandId: UInt64) {
        guard initPhase == .sendingHandshake, pendingHandshakeCommandIds.remove(completedCommandId) != nil else { return }
        if pendingHandshakeCommandIds.isEmpty {
            initTimeoutTimer?.cancel(); initTimeoutTimer = nil
            // Allow a brief 400 ms settle window for an optional controller notification response.
            setInitPhase(.awaitingHandshakeResponse, detail: "Esperando respuesta opcional del controlador")
            let gen = generation
            handshakeSettleTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: bleQueue)
            timer.schedule(deadline: .now() + .milliseconds(400))
            timer.setEventHandler { [weak self] in
                guard let self = self, self.generation == gen, self.initPhase == .awaitingHandshakeResponse else { return }
                self.completeInitializationLocked(reason: "handshake_enviado_sin_respuesta_notificada")
            }
            handshakeSettleTimer = timer
            timer.resume()
        }
    }

    private func completeInitializationLocked(reason: String) {
        cancelInitTimersLocked()
        reconnectPolicy.onReady(nowMs: Self.nowMs())
        operationState = .idle
        setInitPhase(.ready, detail: "Inicializado (\(reason))")
        updateState(.ready, detail: "\(activeProfile.displayName) • listo")
        let profile = activeProfile
        let masked = peripheral.map { FrameUtils.maskIdentifier($0.identifier.uuidString) } ?? "—"
        journal.log(
            component: "BLE",
            severity: .info,
            code: "BLE_READY",
            message: "Listo con perfil \(profile.id)",
            fields: [
                "maskedId": masked,
                "requestedProfileId": lastSelectionResult?.requestedProfileId ?? "auto",
                "appliedProfileId": profile.id,
                "selectionReason": lastSelectionResult?.appliedReason ?? "—",
                "initReason": reason,
                "writeChar": writeCharacteristic.map { ProtocolRegistry.shortUUID($0.uuid.uuidString) } ?? "—",
                "notifyChar": notifyCharacteristic.map { ProtocolRegistry.shortUUID($0.uuid.uuidString) } ?? "—"
            ]
        )
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.delegate?.bleManager(self, didFinishInitialization: profile)
        }
    }

    private func armInitTimeoutLocked(
        expectedPhase: BleInitPhase,
        generation: Int64,
        delaySeconds: Double = 2.5,
        onTimeout: @escaping () -> Void
    ) {
        initTimeoutTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: bleQueue)
        timer.schedule(deadline: .now() + delaySeconds)
        timer.setEventHandler { [weak self] in
            guard let self = self, self.generation == generation, self.initPhase == expectedPhase else { return }
            onTimeout()
        }
        initTimeoutTimer = timer
        timer.resume()
    }

    private func ensureDispatchLoopLocked() {
        guard dispatchTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: bleQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(25))
        timer.setEventHandler { [weak self] in self?.tickDispatchLocked() }
        dispatchTimer = timer
        timer.resume()
    }

    private func tickDispatchLocked() {
        guard (state == .ready || (state == .initializing && initPhase == .sendingHandshake)),
              operationState == .idle,
              let p = peripheral,
              let ch = writeCharacteristic else { return }

        let now = Self.nowMs()
        guard scheduler.canWriteNow(nowMs: now) else { return }
        guard let cmd = commandQueue.dequeueNext(nowMs: now, currentGeneration: generation) else { return }

        // During initialization, only allow handshake frames to go out.
        if state == .initializing && cmd.kind != .handshake {
            commandQueue.enqueue(cmd, currentGeneration: generation)
            return
        }

        let supportsWithResp = ch.properties.contains(.write)
        let supportsWithoutResp = ch.properties.contains(.writeWithoutResponse)
        let wantsWithResponse = cmd.requiresResponse ?? cmd.kind.isControlCommand
        let useWithResponse = supportsWithResp && (wantsWithResponse || !supportsWithoutResp)

        if !useWithResponse && !p.canSendWriteWithoutResponse {
            commandQueue.enqueue(cmd, currentGeneration: generation)
            return
        }

        let writeType: CBCharacteristicWriteType = useWithResponse ? .withResponse : .withoutResponse
        let hex = FrameUtils.toHexString(cmd.bytes)
        commandQueue.recordSent(hex: hex, withResponse: useWithResponse)

        if cmd.kind.isControlCommand || cmd.kind == .handshake {
            journal.log(
                component: "BLE",
                severity: .info,
                code: "WRITE_SENT",
                message: "\(cmd.kind.rawValue) (\(useWithResponse ? "withResponse" : "withoutResponse"))",
                fields: [
                    "commandId": "\(cmd.id)",
                    "char": ProtocolRegistry.shortUUID(ch.uuid.uuidString),
                    "writeType": useWithResponse ? "withResponse" : "withoutResponse",
                    "profile": activeProfile.id,
                    "hex": hex
                ]
            )
        }

        p.writeValue(Data(cmd.bytes), for: ch, type: writeType)

        if useWithResponse {
            operationState = .inFlightWithResponse(commandId: cmd.id, generation: generation, sentAtMs: now)
            armWriteTimeoutLocked(commandId: cmd.id, generation: generation)
        } else {
            // Write-without-response is NEVER counted as GATT confirmation!
            scheduler.recordWriteSuccess(nowMs: now, latencyMs: 0)
            if cmd.kind == .handshake {
                handleHandshakeProgressLocked(completedCommandId: cmd.id)
            }
        }
    }

    private func armWriteTimeoutLocked(commandId: UInt64, generation: Int64) {
        writeTimeoutTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: bleQueue)
        timer.schedule(deadline: .now() + .milliseconds(1_500))
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            guard case .inFlightWithResponse(let activeId, let activeGen, _) = self.operationState,
                  activeId == commandId, activeGen == generation else { return }

            self.operationState = .timedOutAmbiguous(commandId: commandId, generation: generation)
            self.commandQueue.recordTimeout()
            self.commandQueue.recordAmbiguousSessionIsolation()
            _ = self.scheduler.recordWriteFailure(nowMs: Self.nowMs(), isTimeout: true)
            self.generation += 1
            self.operationState = .isolating(reason: "ambiguous_write_timeout")
            self.setInitPhase(.failed, detail: "Timeout ambiguo de escritura")
            self.updateState(.degraded, detail: "Timeout ambiguo; aislando sesión BLE")
            self.journal.log(
                component: "BLE",
                severity: .error,
                code: "WRITE_TIMEOUT_AMBIGUOUS_ISOLATE",
                message: "Aislando sesión BLE para evitar confirmar órdenes posteriores con callback tardío",
                fields: ["commandId": "\(commandId)", "newGeneration": "\(self.generation)"]
            )
            self.commandQueue.clearAll()
            self.cancelInitTimersLocked()
            if let p = self.peripheral {
                self.central.cancelPeripheralConnection(p)
            }
        }
        writeTimeoutTimer = timer
        timer.resume()
    }

    private func cancelInitTimersLocked() {
        initTimeoutTimer?.cancel(); initTimeoutTimer = nil
        handshakeSettleTimer?.cancel(); handshakeSettleTimer = nil
    }

    private func cancelTimersLocked() {
        dispatchTimer?.cancel(); dispatchTimer = nil
        scanTimer?.cancel(); scanTimer = nil
        writeTimeoutTimer?.cancel(); writeTimeoutTimer = nil
        cancelInitTimersLocked()
    }

    private func setInitPhase(_ phase: BleInitPhase, detail: String) {
        initPhase = phase
        commandQueue.updateSessionMetadata(initPhase: phase)
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.delegate?.bleManager(self, didChangeInitPhase: phase, detail: detail)
        }
    }

    private func updateState(_ newState: BleConnectionState, detail: String) {
        state = newState
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.delegate?.bleManager(self, didChangeState: newState, detail: detail)
        }
    }

    private func publishDiscoveredDevicesLocked() {
        let sorted = discoveredPeripherals.values
            .map { $0.info }
            .sorted { lhs, rhs in
                if lhs.isLikelyLed != rhs.isLikelyLed { return lhs.isLikelyLed && !rhs.isLikelyLed }
                return lhs.rssi > rhs.rssi
            }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.delegate?.bleManager(self, didUpdateDiscoveredDevices: sorted)
        }
    }

    private static func describeProperties(_ props: CBCharacteristicProperties) -> [String] {
        var list: [String] = []
        if props.contains(.read) { list.append("read") }
        if props.contains(.write) { list.append("write") }
        if props.contains(.writeWithoutResponse) { list.append("writeWithoutResponse") }
        if props.contains(.notify) { list.append("notify") }
        if props.contains(.indicate) { list.append("indicate") }
        return list
    }

    private static func nowMs() -> Int64 {
        Int64(ProcessInfo.processInfo.systemUptime * 1000.0)
    }
}

extension CoreBluetoothManager: CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            journal.log(component: "BLE", severity: .info, code: "BT_POWERED_ON", message: "CoreBluetooth encendido")
        } else {
            updateState(.disconnected, detail: "Bluetooth no disponible (estado \(central.state.rawValue))")
        }
    }

    public func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? "Sin nombre"
        let masked = FrameUtils.maskIdentifier(peripheral.identifier.uuidString)
        let advServices = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.map { ProtocolRegistry.shortUUID($0.uuidString) } ?? []
        let likely = ProtocolRegistry.isLikelyLedDeviceName(name) || advServices.contains("FFE0") || advServices.contains("FFF0")

        let info = DiscoveredBleDevice(
            id: peripheral.identifier.uuidString,
            maskedId: masked,
            name: name,
            rssi: RSSI.intValue,
            advertisedServices: advServices,
            isLikelyLed: likely
        )
        let isNew = discoveredPeripherals[peripheral.identifier] == nil
        discoveredPeripherals[peripheral.identifier] = (peripheral, info)
        publishDiscoveredDevicesLocked()

        if isNew {
            journal.log(
                component: "BLE",
                severity: .info,
                code: "PERIPHERAL_DISCOVERED",
                message: "Dispositivo encontrado: \(name) (\(masked))",
                fields: ["maskedId": masked, "rssi": "\(RSSI.intValue)", "services": advServices.joined(separator: ","), "likelyLed": "\(likely)"]
            )
        }

        // NEVER silently connect to the first unknown peripheral!
        // Only auto-connect when it matches the explicitly saved `targetPeripheralId`.
        if let targetId = targetPeripheralId, peripheral.identifier == targetId {
            connectToPeripheralLocked(peripheral, name: name, reason: "objetivo_guardado_coincide")
        }
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let masked = FrameUtils.maskIdentifier(peripheral.identifier.uuidString)
        updateState(.discovering, detail: "Descubriendo servicios GATT (\(masked))")
        journal.log(component: "BLE", severity: .info, code: "PERIPHERAL_CONNECTED", message: "Conectado; descubriendo servicios", fields: ["maskedId": masked])
        peripheral.discoverServices([CBUUID(string: "FFE0"), CBUUID(string: "FFF0")])
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let masked = FrameUtils.maskIdentifier(peripheral.identifier.uuidString)
        updateState(.disconnected, detail: "No se pudo conectar (\(masked))")
        journal.log(
            component: "BLE",
            severity: .warn,
            code: "CONNECT_FAILED",
            message: error?.localizedDescription ?? "Fallo de conexión desconocido",
            fields: ["maskedId": masked]
        )
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        generation += 1
        operationState = .idle
        setInitPhase(.idle, detail: "Desconectado")
        cancelInitTimersLocked()
        writeTimeoutTimer?.cancel(); writeTimeoutTimer = nil
        writeCharacteristic = nil
        notifyCharacteristic = nil
        pendingHandshakeCommandIds.removeAll()
        commandQueue.clearAll()
        scheduler.reset()

        let masked = FrameUtils.maskIdentifier(peripheral.identifier.uuidString)
        let shouldRetry = autoReconnect && targetPeripheralId != nil && !reconnectPolicy.isManualDisconnect && reconnectPolicy.afterFailure(nowMs: Self.nowMs())
        updateState(.disconnected, detail: shouldRetry ? "Reconectando al controlador guardado..." : "Desconectado")
        journal.log(
            component: "BLE",
            severity: error == nil ? .info : .warn,
            code: "PERIPHERAL_DISCONNECTED",
            message: error?.localizedDescription ?? "Desconexión normal",
            fields: ["maskedId": masked, "willRetry": "\(shouldRetry)"]
        )
        if shouldRetry {
            let delayMs = reconnectPolicy.nextBackoffMs()
            bleQueue.asyncAfter(deadline: .now() + .milliseconds(Int(delayMs))) { [weak self] in
                guard let self = self, self.reconnectPolicy.canAttempt(nowMs: Self.nowMs()) else { return }
                self.beginScanLocked(reason: "reconexion_automatica_objetivo")
            }
        }
    }
}

extension CoreBluetoothManager: CBPeripheralDelegate {
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services, !services.isEmpty else {
            setInitPhase(.failed, detail: "Error descubriendo servicios")
            updateState(.degraded, detail: error?.localizedDescription ?? "No se encontraron servicios compatibles")
            journal.log(component: "BLE", severity: .error, code: "DISCOVER_SERVICES_ERROR", message: error?.localizedDescription ?? "Servicios vacíos")
            return
        }

        discoveredServiceModels.removeAll()
        pendingCharacteristicServiceIds = Set(services.map { $0.uuid.uuidString.uppercased() })

        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let svcKey = service.uuid.uuidString.uppercased()
        pendingCharacteristicServiceIds.remove(svcKey)

        let charModels: [DiscoveredGattCharacteristic]
        if error == nil, let chars = service.characteristics {
            charModels = chars.map { ch in
                DiscoveredGattCharacteristic(
                    uuid: ch.uuid.uuidString,
                    properties: Self.describeProperties(ch.properties)
                )
            }
        } else {
            charModels = []
            journal.log(
                component: "BLE",
                severity: .warn,
                code: "DISCOVER_CHARS_ERROR",
                message: error?.localizedDescription ?? "Error descubriendo características",
                fields: ["service": ProtocolRegistry.shortUUID(svcKey)]
            )
        }

        discoveredServiceModels.append(DiscoveredGattService(uuid: service.uuid.uuidString, characteristics: charModels))

        // Wait until ALL discovered services finish reporting their characteristics.
        guard pendingCharacteristicServiceIds.isEmpty else { return }

        let summary = discoveredServiceModels.map { svc -> String in
            let cs = svc.characteristics.map { "\(ProtocolRegistry.shortUUID($0.uuid))[\($0.properties.joined(separator: ","))]" }.joined(separator: ";")
            return "\(ProtocolRegistry.shortUUID(svc.uuid))={\(cs)}"
        }.joined(separator: " | ")

        journal.log(
            component: "BLE",
            severity: .info,
            code: "GATT_DISCOVERED",
            message: "Servicios y características descubiertos",
            fields: [
                "maskedId": FrameUtils.maskIdentifier(peripheral.identifier.uuidString),
                "gatt": summary
            ]
        )

        applyProfileAndBeginInitializationLocked(peripheral: peripheral, services: discoveredServiceModels)
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        let shortChar = ProtocolRegistry.shortUUID(characteristic.uuid.uuidString)
        guard initPhase == .enablingNotifications,
              let expected = expectedNotifyEnableCharUUID,
              ProtocolRegistry.uuidMatches(expected, characteristic.uuid.uuidString) else {
            return
        }
        expectedNotifyEnableCharUUID = nil
        initTimeoutTimer?.cancel(); initTimeoutTimer = nil

        if let error = error {
            journal.log(
                component: "BLE",
                severity: .warn,
                code: "NOTIFY_ENABLE_FAILED",
                message: "Error activando notificaciones en \(shortChar): \(error.localizedDescription)"
            )
        } else {
            journal.log(
                component: "BLE",
                severity: .info,
                code: "NOTIFY_STATE_UPDATED",
                message: "Notificaciones \(characteristic.isNotifying ? "activas" : "inactivas") en \(shortChar)",
                fields: ["char": shortChar, "isNotifying": "\(characteristic.isNotifying)"]
            )
        }
        beginHandshakeLocked()
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value, !data.isEmpty else { return }
        let bytes = [UInt8](data)
        let hex = FrameUtils.toHexString(bytes)
        let shortChar = ProtocolRegistry.shortUUID(characteristic.uuid.uuidString)
        commandQueue.recordControllerResponse(hex: hex)
        journal.log(
            component: "BLE",
            severity: .info,
            code: "CONTROLLER_RESPONSE",
            message: "Notificación recibida de \(shortChar): \(hex)",
            fields: ["char": shortChar, "hex": hex, "length": "\(bytes.count)"]
        )
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.delegate?.bleManager(self, didReceiveControllerResponse: hex)
        }
        if initPhase == .awaitingHandshakeResponse {
            completeInitializationLocked(reason: "respuesta_handshake_recibida")
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        writeTimeoutTimer?.cancel(); writeTimeoutTimer = nil
        guard case .inFlightWithResponse(let cmdId, let cmdGen, let sentAtMs) = operationState,
              cmdGen == generation else {
            commandQueue.recordStaleCallbackIgnored()
            journal.log(component: "BLE", severity: .warn, code: "STALE_GATT_CALLBACK_IGNORED", message: "Confirmación atrasada ignorada")
            return
        }
        operationState = .idle
        let now = Self.nowMs()
        let latency = max(0, now - sentAtMs)
        let shortChar = ProtocolRegistry.shortUUID(characteristic.uuid.uuidString)

        if let error = error {
            commandQueue.recordFailed()
            _ = scheduler.recordWriteFailure(nowMs: now, isTimeout: false)
            journal.log(
                component: "BLE",
                severity: .warn,
                code: "WRITE_FAILED",
                message: error.localizedDescription,
                fields: ["commandId": "\(cmdId)", "char": shortChar]
            )
            handleHandshakeProgressLocked(completedCommandId: cmdId)
        } else {
            commandQueue.recordGattConfirmed()
            scheduler.recordWriteSuccess(nowMs: now, latencyMs: latency)
            journal.log(
                component: "BLE",
                severity: .info,
                code: "WRITE_GATT_CONFIRMED",
                message: "Confirmación GATT recibida (no equivale a cambio físico LED)",
                fields: ["commandId": "\(cmdId)", "char": shortChar, "latencyMs": "\(latency)"]
            )
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.delegate?.bleManager(self, didConfirmWrite: cmdId, latencyMs: latency)
            }
            handleHandshakeProgressLocked(completedCommandId: cmdId)
        }
    }
}
#endif
