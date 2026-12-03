import AVFoundation
import Combine
import CoreAudio
import Foundation

/// Live input level meter for the current default input device.
///
/// Reads the input device directly through a CoreAudio IOProc and publishes a
/// smoothed level. The meter is only running while something is observing
/// (i.e. while the panel is open), so the app does not hold the microphone —
/// and does not show the system's orange recording indicator — when idle.
///
/// All CoreAudio start / stop work happens on a private serial queue, never on
/// the main thread. Building an `AVAudioEngine` synchronously on the main
/// thread right after the default input device changed used to hang the whole
/// app: AVFAudio's hardware-format query could spin against `coreaudiod` while
/// the device switch was still settling, freezing the UI indefinitely. Binding
/// an IOProc to an explicit device ID avoids AVAudioEngine's aggregate-device
/// machinery entirely, and doing it off the main thread means even a slow HAL
/// call can no longer freeze the menu bar panel.
@MainActor
public final class InputLevelMeter: ObservableObject {

    /// Normalised level for a meter bar, 0...1.
    @Published public private(set) var level: Float = 0

    /// Peak level in dBFS, or `nil` before the first buffer arrives.
    /// Silence floors at `Self.floorDecibels`.
    @Published public private(set) var decibels: Float?

    /// True once the user has granted microphone access.
    @Published public private(set) var isAuthorized = false

    /// Set when the meter cannot run, so the UI can explain why.
    @Published public private(set) var unavailableReason: String?

    public private(set) var isRunning = false

    /// Levels below this are treated as silence. -60 dBFS is roughly the noise
    /// floor of a quiet room on a typical microphone.
    ///
    /// `nonisolated` because the measurement helpers run on the audio thread.
    public nonisolated static let floorDecibels: Float = -60

    /// How long to wait after a default-input change before re-opening the
    /// device. Lets CoreAudio finish the switch, and coalesces bursts of
    /// change notifications into a single restart.
    nonisolated static let restartDelay: TimeInterval = 0.3

    /// Serial queue that owns every HAL start / stop call.
    private let audioQueue = DispatchQueue(label: "AudioSwitch.InputLevelMeter", qos: .userInitiated)

    /// The running IOProc. Only touched on `audioQueue`.
    private nonisolated(unsafe) var tap: DeviceTap?

    /// Bumped on every start / stop so readings and results from a superseded
    /// session are ignored.
    private var session = 0

    private var pendingRestart: DispatchWorkItem?

    public init() {
        isAuthorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    /// A meter frozen at a fixed reading, for demo screenshots only.
    public init(demoLevel: Float, decibels: Float) {
        self.level = demoLevel
        self.decibels = decibels
        self.isAuthorized = true
    }

    deinit {
        let queue = audioQueue
        // `tap` is only ever touched on `audioQueue`; hand it over there.
        if let tap {
            queue.async { tap.stop() }
        }
    }

    // MARK: - Lifecycle

    /// Starts metering, requesting microphone access the first time.
    public func start() {
        guard !isRunning else { return }

        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            isAuthorized = true
            startTap()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor in
                    guard let self else { return }
                    self.isAuthorized = granted
                    if granted {
                        self.startTap()
                    } else {
                        self.unavailableReason = "Microphone access denied"
                    }
                }
            }
        case .denied, .restricted:
            isAuthorized = false
            unavailableReason = "Microphone access denied"
        @unknown default:
            unavailableReason = "Microphone access unavailable"
        }
    }

    public func stop() {
        pendingRestart?.cancel()
        pendingRestart = nil
        session += 1
        if isRunning {
            audioQueue.async { [self] in
                tap?.stop()
                tap = nil
            }
        }
        isRunning = false
        level = 0
        decibels = nil
    }

    /// Re-opens the meter after the default input device changed.
    ///
    /// Deferred and coalesced rather than done inline: this is called from the
    /// device-change publisher, which fires synchronously inside the click that
    /// switched devices. Touching the HAL there is what used to hang the app.
    public func restartIfRunning() {
        guard isRunning else { return }
        pendingRestart?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                self.pendingRestart = nil
                self.stop()
                self.start()
            }
        }
        pendingRestart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.restartDelay, execute: work)
    }

    // MARK: - Device tap

    private func startTap() {
        session += 1
        let current = session
        isRunning = true

        let report: @Sendable (Float) -> Void = { [weak self] measured in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.session == current else { return }
                    self.apply(measured)
                }
            }
        }

        audioQueue.async { [self] in
            tap?.stop()
            tap = nil

            let result = DeviceTap.start(onReading: report)
            let failure: String?
            switch result {
            case .success(let started):
                tap = started
                failure = nil
            case .failure(let reason):
                failure = reason.message
            }

            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.session == current else { return }
                    if let failure {
                        self.isRunning = false
                        self.unavailableReason = failure
                    } else {
                        self.unavailableReason = nil
                    }
                }
            }
        }
    }

    /// Smooths the published level so the bar does not flicker.
    ///
    /// Attack is fast and release is slow, the standard behaviour of a level
    /// meter: peaks should register instantly, then fall back gradually.
    private func apply(_ measured: Float) {
        let normalised = Self.normalise(decibels: measured)
        level = normalised > level
            ? normalised
            : level * 0.82 + normalised * 0.18
        decibels = measured
    }

    // MARK: - Measurement

    /// Peak amplitude of a buffer, in dBFS.
    nonisolated static func peakLevel(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channels = buffer.floatChannelData else { return floorDecibels }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return floorDecibels }

        var peak: Float = 0
        for channel in 0..<Int(buffer.format.channelCount) {
            peak = max(peak, peakAmplitude(UnsafeBufferPointer(start: channels[channel], count: frameCount)))
        }
        return decibels(fromPeak: peak)
    }

    /// Largest absolute sample value.
    nonisolated static func peakAmplitude(_ samples: UnsafeBufferPointer<Float>) -> Float {
        var peak: Float = 0
        for sample in samples {
            peak = max(peak, abs(sample))
        }
        return peak
    }

    /// Converts a linear peak amplitude to dBFS, floored at `floorDecibels`.
    nonisolated static func decibels(fromPeak peak: Float) -> Float {
        guard peak > 0 else { return floorDecibels }
        return max(20 * log10(peak), floorDecibels)
    }

    /// Maps dBFS onto 0...1 for the meter bar.
    nonisolated static func normalise(decibels: Float) -> Float {
        guard decibels > floorDecibels else { return 0 }
        return min(max((decibels - floorDecibels) / -floorDecibels, 0), 1)
    }
}

// MARK: - DeviceTap

/// An input-only IOProc on one explicit device. Created, started and stopped
/// on the meter's private queue; the IO block itself runs on the HAL's IO
/// thread and only does a peak scan.
final class DeviceTap: @unchecked Sendable {

    struct Failure: Error {
        let message: String
    }

    /// About one reading per 1024 frames, matching the previous tap size, so
    /// the main thread is not woken for every HAL buffer.
    private static let framesPerReading: UInt32 = 1024

    let deviceID: AudioObjectID
    private var procID: AudioDeviceIOProcID?

    // Only touched on the IO thread.
    private var accumulatedPeak: Float = 0
    private var accumulatedFrames: UInt32 = 0

    private init(deviceID: AudioObjectID) {
        self.deviceID = deviceID
    }

    static func start(onReading: @escaping @Sendable (Float) -> Void) -> Result<DeviceTap, Failure> {
        guard let deviceID = CoreAudioProperty.value(
            CoreAudioProperty.systemObject,
            CoreAudioProperty.address(kAudioHardwarePropertyDefaultInputDevice),
            as: AudioObjectID.self
        ), deviceID != kAudioObjectUnknown else {
            return .failure(Failure(message: "No input device"))
        }

        // The IOProc delivers buffers in the device's virtual format; the HAL
        // uses 32-bit float for that on every device we have seen, but check
        // rather than misreading integer samples.
        guard let format = CoreAudioProperty.value(
            deviceID,
            CoreAudioProperty.address(kAudioDevicePropertyStreamFormat, scope: kAudioObjectPropertyScopeInput),
            as: AudioStreamBasicDescription.self
        ), format.mChannelsPerFrame > 0, format.mSampleRate > 0 else {
            return .failure(Failure(message: "This input device provides no signal"))
        }
        guard format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBitsPerChannel == 32
        else {
            return .failure(Failure(message: "Unsupported input format"))
        }

        let tap = DeviceTap(deviceID: deviceID)
        var procID: AudioDeviceIOProcID?
        let created = AudioDeviceCreateIOProcIDWithBlock(&procID, deviceID, nil) {
            [tap] _, inputData, _, _, _ in
            tap.consume(inputData, onReading: onReading)
        }
        guard created == noErr, let procID else {
            return .failure(Failure(message: "Could not start metering"))
        }
        tap.procID = procID

        guard AudioDeviceStart(deviceID, procID) == noErr else {
            AudioDeviceDestroyIOProcID(deviceID, procID)
            tap.procID = nil
            return .failure(Failure(message: "Could not start metering"))
        }
        return .success(tap)
    }

    func stop() {
        guard let procID else { return }
        AudioDeviceStop(deviceID, procID)
        AudioDeviceDestroyIOProcID(deviceID, procID)
        self.procID = nil
    }

    private func consume(
        _ inputData: UnsafePointer<AudioBufferList>,
        onReading: @Sendable (Float) -> Void
    ) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        var frames: UInt32 = 0
        for buffer in buffers {
            guard let data = buffer.mData, buffer.mDataByteSize > 0 else { continue }
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            let samples = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: count)
            accumulatedPeak = max(accumulatedPeak, InputLevelMeter.peakAmplitude(samples))
            let channels = max(buffer.mNumberChannels, 1)
            frames = max(frames, UInt32(count) / channels)
        }
        accumulatedFrames += frames
        guard accumulatedFrames >= Self.framesPerReading else { return }

        let peak = accumulatedPeak
        accumulatedPeak = 0
        accumulatedFrames = 0
        onReading(InputLevelMeter.decibels(fromPeak: peak))
    }
}
