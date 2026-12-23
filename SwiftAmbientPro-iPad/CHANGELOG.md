# Changelog — Swift Ambient Pro iPad Edition

## [1.0.2] - 2026-12-22 (Build 3)

### Correcciones basadas en el diagnóstico real (`swift-ipad-diagnostico-2026-12-22-build002.zip`)
1. **Selección explícita de dispositivo y protocolo (`ProtocolRegistry.swift`, `CoreBluetoothManager.swift`, `AppSettings.swift`):**
   - Elimina `|| self.peripheral == nil`, evitando conectarse silenciosamente al primer periférico descubierto.
   - Permite elegir manualmente el controlador desde la lista de escaneo y conserva la selección (`selectedPeripheralId`, anonimizada al exportar diagnósticos).
   - Respeta `preferredProfileId` cuando sus servicios y características con escritura realmente existen en GATT; si no coinciden, reporta el motivo exacto (`PROFILE_MISMATCH`) en la interfaz y el diagnóstico.
   - Corrige la regla de clasificación que enviaba `LEDCAR-00` a `leddmx_7b_v1`; ahora `LEDCAR-00` corresponde únicamente a la familia `ledble_ffe0_v1` y `LEDDMX`/`LEDCAR-01+` a `leddmx_7b_v1`.
   - Permite cambiar manualmente entre perfiles compatibles sin realizar barridos automáticos ni enviar órdenes aleatorias.
2. **Estado de inicialización Bluetooth y callbacks (`BleModels.swift`, `CoreBluetoothManager.swift`):**
   - Añade estado `.initializing` distinto de `.discovering` y `.ready`.
   - Espera a descubrir características de todos los servicios antes de elegir perfil y enlazar características.
   - Implementa `didUpdateNotificationStateFor` y `didUpdateValueFor`, registrando respuestas reales del controlador (`CONTROLLER_RESPONSE`) por separado de las confirmaciones GATT (`WRITE_GATT_CONFIRMED`).
   - Enlaza características y tipo de escritura estrictamente según el perfil y las propiedades descubiertas.
3. **Bucle de reinicios del micrófono (`AudioCaptureStateMachine.swift`, `MicrophoneCaptureManager.swift`):**
   - Corrige el ciclo de 948 `AUDIO_ROUTE_CHANGE`, 474 `MIC_START` y 474 `MIC_STOP` detectado en iPad Air 2 (iPadOS 15.8.8).
   - Serializa `start()`, `stop()`, interrupciones y cambios de ruta en `audioControlQueue`.
   - Ignora cambios de ruta propios (`categoryChange`, `override`, `routeConfigurationChange` sin cambio efectivo de puerto o frecuencia) y aplica ventana de enfriamiento.
   - Bloquea arranques duplicados y callbacks tardíos de `requestRecordPermission` tras `stop()`.
   - Prioriza el micrófono integrado (`builtInMic`) y comprueba llegada de muestras al DSP (`MIC_FIRST_SAMPLE` / `MIC_NO_SAMPLES_WARNING`).
4. **Sincronización post-inicialización y prueba manual (`AppController.swift`, `ManualTestView.swift`, `SettingsDiagnosticsView.swift`, `MainDashboardView.swift`):**
   - Tras completar `.initializing`, sincroniza modo, brillo y color respetando estrictamente el modo Apagado para evitar destellos al reconectar.
   - Añade botón **"No cambió nada"** con contador separado `manualNoChangeReports`, además de confirmación visual manual.
   - Registra dispositivo elegido (enmascarado), servicios/características GATT, perfil solicitado/aplicado y motivo, inicialización, escritura enviada, confirmación GATT y respuesta del controlador.
5. **Pruebas y CI:**
   - Añade `V102RegressionTests.swift` y actualiza `.github/workflows/ios-build.yml` para `1.0.2` (build `3`).
   - Nota: La salida física **no** está verificada hasta probar el IPA compilado en el iPad y controlador reales.

## [1.0.1] - 2026-12-22 (Build 2)
- Exportación por streaming de 64 KB, contadores BLE separados, protección térmica, perfiles A8X/A12 y CI macOS.

## [1.0.0] - 2026-12-22 (Build 1)
- Port inicial desde Swift Ambient Pro Android 2.5.3.
