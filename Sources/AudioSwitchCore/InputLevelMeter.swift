import AVFoundation
import Combine
import CoreAudio
import Foundation
import os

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

    /// How often the main thread picks up the latest peak while metering.
    nonisolated static let pollInterval: TimeInterval = 1.0 / 30

    /// Serial queue that owns every HAL start / stop call.
    private let audioQueue = DispatchQueue(label: "AudioSwitch.InputLevelMeter", qos: .userInitiated)

    /// The running IOProc. Only touched on `audioQueue`.
    private nonisolated(unsafe) var tap: DeviceTap?

    /// Bumped on every start / stop so readings and results from a superseded
    /// session are ignored. `latestSession` mirrors it for `audioQueue`, so a
    /// start that was queued behind a slow HAL call and has since been
    /// superseded does not open the device at all.
    private var session = 0
    private nonisolated let latestSession = OSAllocatedUnfairLock(initialState: 0)

    /// Whether the caller wants metering (between `start()` and `stop()`).
    /// Separate from `isRunning`, which is whether a tap actually opened: a
    /// device that failed to open must not stop the next device change from
    /// retrying.
    private var isObserving = false

    private var pendingRestart: DispatchWorkItem?
    private var pollTimer: Timer?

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
        // `tap` is only ever touched on `audioQueue`; hand it over there.
        if let tap {
            audioQueue.async { tap.stop() }
        }
        pollTimer?.invalidate()
    }

    // MARK: - Lifecycle

    /// Starts metering, requesting microphone access the first time.
    public func start() {
        guard !isObserving else { return }
        isObserving = true

        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            isAuthorized = true
            startTap()
        case .notDetermined:
            // The permission prompt can close the popover (and so call
            // `stop()`) before the answer arrives; only start if this request
            // is still the current one.
            let requested = session
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor in
                    guard let self else { return }
                    self.isAuthorized = granted
                    guard self.isObserving, self.session == requested else { return }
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
        pollTimer?.invalidate()
        pollTimer = nil
        bumpSession()
        if isObserving {
            audioQueue.async { [self] in
                tap?.stop()
                tap = nil
            }
        }
        isObserving = false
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
        guard isObserving else { return }
        pendingRestart?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isObserving else { return }
                self.pendingRestart = nil
                self.stop()
                self.start()
            }
        }
        pendingRestart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.restartDelay, execute: work)
    }

    // MARK: - Device tap

    private func bumpSession() {
        session += 1
        let value = session
        latestSession.withLock { $0 = value }
    }

    private func startTap() {
        bumpSession()
        let current = session
        let latestSession = latestSession

        audioQueue.async { [self] in
            tap?.stop()
            tap = nil
            // Superseded while waiting in the queue: do not open the device
            // only for the stop queued behind us to close it again.
            guard latestSession.withLock({ $0 }) == current else { return }

            let result = DeviceTap.start()
            if case .success(let started) = result {
                tap = started
            }

            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.session == current else { return }
                    switch result {
                    case .success(let started):
                        self.isRunning = true
                        self.unavailableReason = nil
                        self.startPolling(started)
                    case .failure(let failure):
                        self.isRunning = false
                        self.unavailableReason = failure.message
                    }
                }
            }
        }
    }

    /// Reads the tap's peak on the main thread. The IO thread only records the
    /// peak; it never dispatches, allocates or blocks.
    private func startPolling(_ tap: DeviceTap) {
        pollTimer?.invalidate()
        let current = session
        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.session == current else { return }
                if let peak = tap.takePeak() {
                    self.apply(Self.decibels(fromPeak: peak))
                }
            }
        }
        // `.common` so the meter keeps moving while the popover tracks events.
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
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
/// on the meter's private queue. The IO block runs on the HAL's real-time IO
/// thread, so it only scans samples and records the peak without blocking.
final class DeviceTap: @unchecked Sendable {

    struct Failure: Error {
        let message: String
    }

    let deviceID: AudioObjectID
    private var procID: AudioDeviceIOProcID?

    /// Which input buffers (one per input stream) hold 32-bit native float.
    private let readableStreams: [Bool]

    /// Highest peak since the main thread last took it; `nil` when no audio
    /// arrived in between.
    private let peak = OSAllocatedUnfairLock<Float?>(initialState: nil)

    private init(deviceID: AudioObjectID, readableStreams: [Bool]) {
        self.deviceID = deviceID
        self.readableStreams = readableStreams
    }

    static func start() -> Result<DeviceTap, Failure> {
        guard let deviceID = CoreAudioProperty.value(
            CoreAudioProperty.systemObject,
            CoreAudioProperty.address(kAudioHardwarePropertyDefaultInputDevice),
            as: AudioObjectID.self
        ), deviceID != kAudioObjectUnknown else {
            return .failure(Failure(message: "No input device"))
        }

        // The IOProc hands over one buffer per input stream, each in that
        // stream's virtual format. Only 32-bit native-endian float is read;
        // other streams are skipped rather than misread.
        let streams = CoreAudioProperty.array(
            deviceID,
            CoreAudioProperty.address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput),
            of: AudioStreamID.self
        )
        guard !streams.isEmpty else {
            return .failure(Failure(message: "This input device provides no signal"))
        }
        let readable = streams.map { stream -> Bool in
            guard let format = CoreAudioProperty.value(
                stream,
                CoreAudioProperty.address(kAudioStreamPropertyVirtualFormat),
                as: AudioStreamBasicDescription.self
            ) else { return false }
            return format.mFormatID == kAudioFormatLinearPCM
                && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
                && format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0
                && format.mBitsPerChannel == 32
                && format.mChannelsPerFrame > 0
        }
        guard readable.contains(true) else {
            return .failure(Failure(message: "Unsupported input format"))
        }

        let tap = DeviceTap(deviceID: deviceID, readableStreams: readable)
        var procID: AudioDeviceIOProcID?
        let created = AudioDeviceCreateIOProcIDWithBlock(&procID, deviceID, nil) {
            [tap] _, inputData, _, _, _ in
            tap.consume(inputData)
        }
        guard created == noErr, let procID else {
            return .failure(Failure(message: "Could not start metering"))
        }
        tap.procID = procID
        tap.disableOutputStreams()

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

    /// Takes the peak recorded since the last call. Main thread.
    func takePeak() -> Float? {
        peak.withLock { value in
            defer { value = nil }
            return value
        }
    }

    /// A new IOProc runs every stream of the device, outputs included. Turn
    /// the output streams off so a duplex device (USB headset, aggregate) is
    /// not driven for output just to read its microphone. Best effort.
    private func disableOutputStreams() {
        guard let procID else { return }
        var address = CoreAudioProperty.address(
            kAudioDevicePropertyIOProcStreamUsage, scope: kAudioObjectPropertyScopeOutput
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioHardwareIOProcStreamUsage>.size)
        else { return }

        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment
        )
        defer { raw.deallocate() }
        let usage = raw.bindMemory(to: AudioHardwareIOProcStreamUsage.self, capacity: 1)
        usage.pointee.mIOProc = unsafeBitCast(procID, to: UnsafeMutableRawPointer.self)

        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, raw) == noErr else { return }
        let count = Int(usage.pointee.mNumberStreams)
        guard count > 0 else { return }
        let flags = raw.advanced(by: MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!)
            .bindMemory(to: UInt32.self, capacity: count)
        for index in 0..<count {
            flags[index] = 0
        }
        AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, raw)
    }

    /// IO thread: scan for the peak and record it if the lock is free. Never
    /// waits, allocates or dispatches.
    private func consume(_ inputData: UnsafePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        var loudest: Float = 0
        for (index, buffer) in buffers.enumerated() {
            guard index < readableStreams.count, readableStreams[index],
                  let data = buffer.mData, buffer.mDataByteSize > 0
            else { continue }
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            let samples = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: count)
            loudest = max(loudest, InputLevelMeter.peakAmplitude(samples))
        }
        let measured = loudest
        _ = peak.withLockIfAvailable { value in
            value = max(value ?? 0, measured)
        }
    }
}
