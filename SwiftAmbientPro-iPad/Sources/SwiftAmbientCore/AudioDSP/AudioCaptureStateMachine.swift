import Foundation

public enum AudioRouteChangeKind: String, Codable, Equatable {
    case unknown = "UNKNOWN"
    case newDeviceAvailable = "NEW_DEVICE_AVAILABLE"
    case oldDeviceUnavailable = "OLD_DEVICE_UNAVAILABLE"
    case categoryChange = "CATEGORY_CHANGE"
    case override = "OVERRIDE"
    case wakeFromSleep = "WAKE_FROM_SLEEP"
    case noSuitableRouteForCategory = "NO_SUITABLE_ROUTE"
    case routeConfigurationChange = "ROUTE_CONFIGURATION_CHANGE"
}

public struct AudioRouteSignature: Equatable {
    public let inputPortType: String
    public let inputPortUID: String
    public let sampleRate: Int

    public init(inputPortType: String, inputPortUID: String, sampleRate: Int) {
        self.inputPortType = inputPortType
        self.inputPortUID = inputPortUID
        self.sampleRate = sampleRate
    }
}

public enum AudioLifecycleState: String, Equatable {
    case stopped = "STOPPED"
    case requestingPermission = "REQUESTING_PERMISSION"
    case starting = "STARTING"
    case running = "RUNNING"
    case stopping = "STOPPING"
}

public struct RouteChangeDecision: Equatable {
    public let shouldRestart: Bool
    public let reason: String

    public init(shouldRestart: Bool, reason: String) {
        self.shouldRestart = shouldRestart
        self.reason = reason
    }
}

/// Pure-Swift serialized decision logic for microphone capture lifecycle and route changes.
/// Prevents self-triggered restart loops (like the 948 AUDIO_ROUTE_CHANGE / 474 MIC_START / 474 MIC_STOP loop
/// observed in the real iPad Air 2 diagnostic on 2026-12-22).
public final class AudioCaptureStateMachine {
    public private(set) var state: AudioLifecycleState = .stopped
    public private(set) var startIntentGeneration: Int64 = 0
    public private(set) var isSelfReconfiguring: Bool = false
    public private(set) var ignoreRouteChangesUntilMs: Int64 = 0
    public private(set) var currentSignature: AudioRouteSignature?
    public let selfReconfigureCooldownMs: Int64

    public init(selfReconfigureCooldownMs: Int64 = 600) {
        self.selfReconfigureCooldownMs = max(100, selfReconfigureCooldownMs)
    }

    /// Requests starting capture. Returns a generation token if permission request should proceed,
    /// or `nil` if capture is already requesting permission, starting, or running.
    public func requestStart() -> Int64? {
        switch state {
        case .stopped:
            startIntentGeneration += 1
            state = .requestingPermission
            return startIntentGeneration
        case .requestingPermission, .starting, .running, .stopping:
            return nil
        }
    }

    /// Validates an asynchronous permission callback against the current start intent.
    public func beginStarting(permissionGeneration: Int64, granted: Bool, nowMs: Int64) -> Bool {
        guard permissionGeneration == startIntentGeneration, state == .requestingPermission else {
            return false
        }
        guard granted else {
            state = .stopped
            return false
        }
        state = .starting
        isSelfReconfiguring = true
        ignoreRouteChangesUntilMs = nowMs + selfReconfigureCooldownMs
        return true
    }

    /// Marks the start transition as complete with the active input route signature.
    public func markRunning(signature: AudioRouteSignature, nowMs: Int64) {
        currentSignature = signature
        state = .running
        isSelfReconfiguring = false
        ignoreRouteChangesUntilMs = nowMs + selfReconfigureCooldownMs
    }

    /// Marks a failed start so future start requests are allowed cleanly.
    public func markStartFailed(nowMs: Int64) {
        state = .stopped
        isSelfReconfiguring = false
        ignoreRouteChangesUntilMs = nowMs + selfReconfigureCooldownMs
        currentSignature = nil
    }

    /// Cancels any pending start/permission callback and marks stopping.
    /// Returns true if the audio engine was actually running or starting and needs teardown.
    public func requestStop(nowMs: Int64) -> Bool {
        startIntentGeneration += 1
        let needsTeardown = (state == .running || state == .starting)
        isSelfReconfiguring = needsTeardown
        ignoreRouteChangesUntilMs = nowMs + selfReconfigureCooldownMs
        state = .stopped
        currentSignature = nil
        return needsTeardown
    }

    public func markTeardownComplete(nowMs: Int64) {
        isSelfReconfiguring = false
        ignoreRouteChangesUntilMs = nowMs + selfReconfigureCooldownMs
    }

    /// Decides whether a route change notification genuinely requires restarting AVAudioEngine.
    public func evaluateRouteChange(
        kind: AudioRouteChangeKind,
        newSignature: AudioRouteSignature?,
        nowMs: Int64
    ) -> RouteChangeDecision {
        guard state == .running else {
            return RouteChangeDecision(shouldRestart: false, reason: "no_activo_\(state.rawValue)")
        }
        if isSelfReconfiguring {
            return RouteChangeDecision(shouldRestart: false, reason: "reconfiguracion_propia_en_curso")
        }
        if nowMs < ignoreRouteChangesUntilMs {
            return RouteChangeDecision(shouldRestart: false, reason: "ventana_enfriamiento_propia")
        }

        switch kind {
        case .categoryChange, .override:
            if let cur = currentSignature, let next = newSignature, cur == next {
                return RouteChangeDecision(shouldRestart: false, reason: "mismo_puerto_y_frecuencia_\(kind.rawValue)")
            }
            if newSignature == nil {
                return RouteChangeDecision(shouldRestart: false, reason: "cambio_\(kind.rawValue)_sin_ruta_nueva")
            }
            return RouteChangeDecision(shouldRestart: true, reason: "cambio_real_puerto_o_frecuencia")

        case .routeConfigurationChange:
            if let cur = currentSignature, let next = newSignature, cur == next {
                return RouteChangeDecision(shouldRestart: false, reason: "configuracion_sin_cambio_efectivo")
            }
            return RouteChangeDecision(shouldRestart: true, reason: "cambio_configuracion_ruta")

        case .oldDeviceUnavailable, .wakeFromSleep:
            return RouteChangeDecision(shouldRestart: true, reason: "hardware_\(kind.rawValue)")

        case .newDeviceAvailable:
            if let cur = currentSignature, let next = newSignature, cur == next {
                return RouteChangeDecision(shouldRestart: false, reason: "nuevo_dispositivo_no_altera_entrada")
            }
            return RouteChangeDecision(shouldRestart: true, reason: "nueva_entrada_disponible")

        case .noSuitableRouteForCategory:
            return RouteChangeDecision(shouldRestart: false, reason: "sin_ruta_valida")

        case .unknown:
            if let cur = currentSignature, let next = newSignature, cur != next {
                return RouteChangeDecision(shouldRestart: true, reason: "cambio_desconocido_con_nueva_firma")
            }
            return RouteChangeDecision(shouldRestart: false, reason: "cambio_desconocido_sin_cambio_firma")
        }
    }
}
