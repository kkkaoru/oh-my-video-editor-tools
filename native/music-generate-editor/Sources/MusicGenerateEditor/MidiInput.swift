import CoreMIDI
import Foundation
import MusicGenerateCore

/// Notes played on a connected MIDI keyboard, so a melody can be played in instead of drawn.
///
/// The packet parsing is a plain function so it can be checked without hardware; the CoreMIDI
/// part only feeds it bytes.
public final class MidiInput: @unchecked Sendable {
    public struct Event: Equatable, Sendable {
        public var pitch: Int
        public var velocity: Int
        public var isOn: Bool
    }

    /// Reads one MIDI 1.0 channel-voice packet: note on is 0x9n, note off is 0x8n (or a note on
    /// with velocity 0, which most keyboards send).
    public static func parse(_ bytes: [UInt8]) -> [Event] {
        var events: [Event] = []
        var index = 0
        while index + 2 < bytes.count {
            let status = bytes[index]
            // Skip anything that is not a channel voice message (clock, sysex, aftertouch).
            guard status >= 0x80, status < 0xF0 else {
                index += 1
                continue
            }
            let kind = status & 0xF0
            let pitch = Int(bytes[index + 1] & 0x7F)
            let value = Int(bytes[index + 2] & 0x7F)
            if kind == 0x90 {
                events.append(Event(pitch: pitch, velocity: value, isOn: value > 0))
            } else if kind == 0x80 {
                events.append(Event(pitch: pitch, velocity: 0, isOn: false))
            }
            index += 3
        }
        return events
    }

    /// Called on the main queue for every note the keyboard plays.
    public var onEvent: (@MainActor (Event) -> Void)?
    public private(set) var isListening = false

    private var client = MIDIClientRef()
    private var port = MIDIPortRef()
    private let lock = NSLock()

    public init() {}

    /// Opens the input port and connects every source, including ones plugged in later.
    @discardableResult
    public func start() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isListening else { return true }
        var status = MIDIClientCreateWithBlock("MusicGenerateEditor" as CFString, &client) { _ in }
        guard status == noErr else { return false }
        status = MIDIInputPortCreateWithProtocol(
            client, "keys" as CFString, ._1_0, &port
        ) { [weak self] eventList, _ in
            self?.receive(eventList)
        }
        guard status == noErr else { return false }
        for index in 0..<MIDIGetNumberOfSources() {
            MIDIPortConnectSource(port, MIDIGetSource(index), nil)
        }
        isListening = true
        return true
    }

    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard isListening else { return }
        MIDIPortDispose(port)
        MIDIClientDispose(client)
        isListening = false
    }

    /// Turns a CoreMIDI event list into the bytes `parse` reads.
    ///
    /// A MIDI 1.0 channel-voice message arrives as one UMP word, big-endian: message type and
    /// group, then the status byte, then the two data bytes. `parse` skips the first byte, which
    /// is below 0x80, and reads the rest.
    private func receive(_ list: UnsafePointer<MIDIEventList>) {
        var events: [Event] = []
        var packet = list.pointee.packet
        for _ in 0..<Int(list.pointee.numPackets) {
            let count = Int(packet.wordCount)
            let bytes = withUnsafeBytes(of: packet.words) { raw in
                Array(raw.prefix(count * 4))
            }
            events.append(contentsOf: Self.parse(bytes))
            packet = MIDIEventPacketNext(&packet).pointee
        }
        guard !events.isEmpty else { return }
        Task { @MainActor [onEvent] in
            for event in events { onEvent?(event) }
        }
    }
}
