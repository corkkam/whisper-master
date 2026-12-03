@preconcurrency import AVFoundation
import CoreAudio
import Foundation

/// Captures what a meeting app plays — the other people on the call — through a
/// Core Audio **process tap** (macOS 14.2+).
///
/// **Why a tap and not ScreenCaptureKit:** a tap asks for "audio recording"
/// consent only (`NSAudioCaptureUsageDescription`), not Screen Recording, and it
/// can take just the call app's audio instead of every notification sound.
///
/// **Why this is not the device juggling `Audio/CLAUDE.md` forbids:** nothing here
/// sets a HAL property on an existing device or changes a default. Apple's only
/// way to read a tap is a **private** aggregate device that holds it; it is
/// invisible to other apps and to Sound settings, and it is destroyed in `stop()`.
/// The user's input and output stay exactly where they were.
///
/// **Set up and torn down off the main actor.** Every call here is an IPC round
/// trip to `coreaudiod`, which has stalled the app before (`Audio/CLAUDE.md`), so
/// `start` and `stop` run on `controlQueue` and the caller only awaits them. The
/// IDs below are touched only there (and by `deinit`, when nothing else can).
@available(macOS 14.2, *)
final class SystemAudioTap: @unchecked Sendable {
    enum TapError: LocalizedError {
        case tapCreateFailed(OSStatus)
        case formatUnavailable
        case aggregateCreateFailed(OSStatus)
        case ioProcFailed(OSStatus)

        var errorDescription: String? {
            switch self {
            case .tapCreateFailed: return "Could not capture call audio. Allow audio recording in System Settings."
            case .formatUnavailable: return "Could not read the call audio format."
            case .aggregateCreateFailed, .ioProcFailed: return "Could not start capturing call audio."
            }
        }
    }

    typealias BufferHandler = @Sendable (AVAudioPCMBuffer) -> Void

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    /// Where the IO block runs.
    private let ioQueue = DispatchQueue(label: "WhisperMaster.SystemAudioTap", qos: .userInitiated)
    /// Where setup and teardown run. Not `ioQueue`: destroying an IO proc waits for
    /// its block to return, and that wait must not hold the queue the block needs.
    private let controlQueue = DispatchQueue(label: "WhisperMaster.SystemAudioTap.control", qos: .userInitiated)
    /// Where `AudioDeviceStart` runs. Core Audio can hold that call until the tapped
    /// app first plays sound (117 s on a Slack huddle). If it ran on `controlQueue`,
    /// `stop()` would wait behind it.
    private let startQueue = DispatchQueue(label: "WhisperMaster.SystemAudioTap.start", qos: .userInitiated)

    /// What `create` made, for `begin` to start.
    private struct Created {
        let global: Bool
        let aggregate: AudioObjectID
        let procID: AudioDeviceIOProcID
    }

    /// Start capturing. `bundleFamily` selects the processes to tap; when none of
    /// them is a Core Audio client yet (a web call whose tab has not played sound),
    /// it falls back to everything this Mac plays except ourselves. An empty
    /// family takes that fallback directly. Returns true when it did, so the
    /// caller can tell the user all sound on this Mac is being recorded.
    ///
    /// **This can take minutes.** It returns when Core Audio has started the tap, and
    /// that waits for the tapped app to play. `onSetUp` runs first, as soon as the tap
    /// exists, with the same flag. `stop()` may run at any time and ends a pending start
    /// with an error.
    func start(bundleFamily: String, onSetUp: (@Sendable (Bool) -> Void)? = nil,
               handler: @escaping BufferHandler) async throws -> Bool {
        let began = Date()
        let created = try await run(on: controlQueue) {
            try self.create(bundleFamily: bundleFamily, handler: handler)
        }
        let setUp = Date()
        onSetUp?(created.global)
        do {
            try await run(on: startQueue) { try Self.begin(created) }
        } catch {
            await stop()
            throw error
        }
        Log.meetings.notice("""
            call tap started: set up in \(setUp.timeIntervalSince(began), format: .fixed(precision: 2)) s, \
            the start call took \(Date().timeIntervalSince(setUp), format: .fixed(precision: 2)) s
            """)
        return created.global
    }

    /// Tear the tap down. Safe to call twice, and safe while `start` is pending.
    func stop() async {
        try? await run(on: controlQueue) { self.destroy() }
    }

    private func run<T>(on queue: DispatchQueue, _ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }

    deinit { destroy() }

    // MARK: - Core Audio

    private func create(bundleFamily: String, handler: @escaping BufferHandler) throws -> Created {
        let processes = bundleFamily.isEmpty
            ? [] : AudioOutputActivity.processObjects(bundlePrefix: bundleFamily)
        let description: CATapDescription
        if processes.isEmpty {
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: ownProcessObject().map { [$0] } ?? [])
        } else {
            description = CATapDescription(stereoMixdownOfProcesses: processes)
        }
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .unmuted
        description.name = "Typing.sucks meeting notes"

        var tap = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(description, &tap)
        guard tapStatus == noErr else { throw TapError.tapCreateFailed(tapStatus) }
        tapID = tap

        let procID: AudioDeviceIOProcID
        do {
            guard var asbd = tapFormat(tap),
                  let format = AVAudioFormat(streamDescription: &asbd)
            else { throw TapError.formatUnavailable }
            try createAggregate(tapUUID: description.uuid)
            procID = try createIOProc(format: format, handler: handler)
            let kind = processes.isEmpty ? "global (all sound but ours)" : "process"
            Log.meetings.notice("""
                call tap created: family \(bundleFamily.isEmpty ? "(none)" : bundleFamily, privacy: .public), \
                \(kind, privacy: .public) tap, \(processes.count) processes, \
                \(format.sampleRate, format: .fixed(precision: 0)) Hz, \(format.channelCount) channels, \
                \(format.isInterleaved ? "interleaved" : "planar", privacy: .public)
                """)
        } catch {
            destroy()
            throw error
        }
        return Created(global: processes.isEmpty, aggregate: aggregateID, procID: procID)
    }

    private func destroy() {
        if aggregateID != kAudioObjectUnknown {
            if let ioProcID {
                AudioDeviceStop(aggregateID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        ioProcID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    private func createAggregate(tapUUID: UUID) throws {
        var description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Typing.sucks meeting tap",
            kAudioAggregateDeviceUIDKey: "app.whispermaster.meeting-tap.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUUID.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ],
            ],
        ]
        // The output device gives the aggregate its clock. Read-only lookup.
        if let outputUID = Self.defaultOutputUID() {
            description[kAudioAggregateDeviceMainSubDeviceKey] = outputUID
            description[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: outputUID]]
        }
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregate)
        guard status == noErr else { throw TapError.aggregateCreateFailed(status) }
        aggregateID = aggregate
    }

    private func createIOProc(format: AVAudioFormat, handler: @escaping BufferHandler) throws -> AudioDeviceIOProcID {
        var procID: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, ioQueue) { _, input, _, _, _ in
            guard let wrapped = AVAudioPCMBuffer(
                pcmFormat: format, bufferListNoCopy: input, deallocator: nil),
                wrapped.frameLength > 0,
                let copy = Self.copy(wrapped)
            else { return }
            handler(copy)
        }
        guard status == noErr, let procID else { throw TapError.ioProcFailed(status) }
        ioProcID = procID
        return procID
    }

    /// Start the IO proc. Core Audio may hold this until the tapped app plays (see
    /// `startQueue`). It reads no state of `self`: `stop()` may destroy the device
    /// while this waits, and the call then fails.
    private static func begin(_ created: Created) throws {
        let status = AudioDeviceStart(created.aggregate, created.procID)
        guard status == noErr else { throw TapError.ioProcFailed(status) }
    }

    /// The IO block's buffer belongs to Core Audio and is reused on the next
    /// cycle, so it is copied before it leaves the callback.
    private static func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength)
        else { return nil }
        copy.frameLength = buffer.frameLength
        let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (src, dst) in zip(source, destination) {
            guard let from = src.mData, let to = dst.mData else { continue }
            memcpy(to, from, Int(min(src.mDataByteSize, dst.mDataByteSize)))
        }
        return copy
    }

    private func tapFormat(_ tap: AudioObjectID) -> AudioStreamBasicDescription? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &asbd) == noErr else { return nil }
        return asbd
    }

    private func ownProcessObject() -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var pid = getpid()
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address,
            UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        guard status == noErr, object != kAudioObjectUnknown else { return nil }
        return object
    }

    private static func defaultOutputUID() -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr
        else { return nil }
        address.mSelector = kAudioDevicePropertyDeviceUID
        // Nil-seeded for the same +1 reference reason as `AudioOutputActivity.bundleID`.
        var uid: CFString?
        size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &uid) {
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, $0)
        }
        guard status == noErr, let uid else { return nil }
        return uid as String
    }
}
