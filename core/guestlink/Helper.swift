import Foundation
import Virtualization

/// The host side of the guest helper's vsock protocol (see `guest/helper/protocol.zig`).
/// Frames are a kind byte, a big-endian u32 length, and the payload.
public enum HelperProtocol {
    /// The status an exit frame reports: from a Unix guest, a negated signal number (1 to 64) becomes 128 plus the signal;
    /// anything else is the command's exit code as is, which from a Windows guest is any 32-bit value, negative ones too.
    /// A guest not yet known is read as Unix.
    static func status(fromExit code: Int32, guest: GuestOS?) -> Int32 {
        guest != .windows && (-64 ... -1).contains(code) ? 128 - code : code
    }

    /// The CLI's own exit status for a command's: a process can exit only with 0 to 255, so a code outside that is 1.
    public static func processStatus(_ code: Int32) -> Int32 {
        (0...255).contains(code) ? code : 1
    }

    static let port: UInt32 = 4242
    static let maxFrame = 16 << 20

    static let hello: UInt8 = 0x00
    static let exec: UInt8 = 0x01
    static let clipboardGetKind: UInt8 = 0x02
    static let clipboardSetKind: UInt8 = 0x03
    static let putKind: UInt8 = 0x04
    static let dataKind: UInt8 = 0x05
    static let getKind: UInt8 = 0x06
    static let stdout: UInt8 = 0x10
    static let stderr: UInt8 = 0x11
    static let exit: UInt8 = 0x12
    static let clipboardKind: UInt8 = 0x13
    static let error: UInt8 = 0x1f

    /// The most file bytes in one data frame.
    public static let dataLimit = 1 << 20

    /// The most clipboard text moved at once.
    public static let clipboardLimit = 1 << 20
    /// The helper's error text for a guest with no clipboard to use (no session, or no tool).
    static let noClipboard = "no clipboard"

    static func frame(_ kind: UInt8, _ payload: Data) -> Data {
        var length = UInt32(payload.count).bigEndian
        return Data([kind]) + Data(bytes: &length, count: 4) + payload
    }

    /// Reads one whole frame, header included, or nil at end of stream; a frame over the limit is an error frame instead.
    /// An exit frame's status: four bytes, big-endian; nil when malformed.
    static func exitCode(_ payload: Data) -> Int32? {
        guard payload.count == 4 else { return nil }
        let bytes = [UInt8](payload)
        return Int32(bitPattern: UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3]))
    }

    static func readFrame(_ fd: Int32) -> (kind: UInt8, payload: Data, raw: Data)? {
        guard let header = readExactly(fd, 5) else { return nil }
        let length = Int(header[1]) << 24 | Int(header[2]) << 16 | Int(header[3]) << 8 | Int(header[4])
        guard length <= maxFrame else {
            let message = Data("the guest's helper sent a frame of \(length) bytes, over the \(maxFrame)-byte limit".utf8)
            return (error, message, frame(error, message))
        }
        guard let payload = length == 0 ? Data() : readExactly(fd, length) else { return nil }
        return (header[0], payload, header + payload)
    }

    /// Why a clipboard exchange failed: the guest has no clipboard to use, or the exchange failed otherwise.
    enum ClipboardFailure: Error {
        case unavailable
        case failed(String)
    }

    /// One request and its single answer over `connection`, which it closes. Blocks; call it off the main queue.
    private static func exchange(_ kind: UInt8, _ payload: Data, over connection: VZVirtioSocketConnection) throws -> (kind: UInt8, payload: Data) {
        defer { connection.close() }
        let fd = connection.fileDescriptor
        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        guard writeAll(fd, frame(kind, payload)) else { throw ClipboardFailure.failed("cannot reach the guest's helper") }
        guard let answer = readFrame(fd) else { throw ClipboardFailure.failed("the guest's helper did not answer") }
        if answer.kind == error {
            let text = String(decoding: answer.payload, as: UTF8.self)
            throw text == noClipboard ? ClipboardFailure.unavailable : ClipboardFailure.failed(text)
        }
        return (answer.kind, answer.payload)
    }

    /// The guest's clipboard text, with LF line ends.
    static func fetchClipboard(over connection: VZVirtioSocketConnection) throws -> String {
        let answer = try exchange(clipboardGetKind, Data(), over: connection)
        guard answer.kind == clipboardKind else { throw ClipboardFailure.failed("unexpected answer from the guest's helper") }
        guard answer.payload.count <= clipboardLimit else { throw ClipboardFailure.failed("clipboard text is too large") }
        return String(decoding: answer.payload, as: UTF8.self)
    }

    /// Replaces the guest's clipboard text with `text`, which has LF line ends.
    static func storeClipboard(_ text: String, over connection: VZVirtioSocketConnection) throws {
        let answer = try exchange(clipboardSetKind, Data(text.utf8), over: connection)
        guard answer.kind == exit else { throw ClipboardFailure.failed("unexpected answer from the guest's helper") }
    }

    /// The instance ID in the helper's hello (`terrarium-helper 1 <os> <instance>`), which changes when the helper starts
    /// again, as a restarted guest's does: empty for a helper that sends none; nil when it does not answer. Blocks; call it
    /// off the main queue.
    static func instance(over connection: VZVirtioSocketConnection) -> String? {
        guard let answer = try? exchange(hello, Data(), over: connection), answer.kind == hello else { return nil }
        let fields = String(decoding: answer.payload, as: UTF8.self).split(separator: " ")
        guard fields.count > 3 else { return "" }
        // 16 hex digits, so a guest cannot slip a line break or anything else into the replies that carry it.
        let id = String(fields[3])
        return id.count == 16 && id.allSatisfy(\.isHexDigit) ? id : nil
    }

    /// Relays a file into the guest. The request is sent to the helper and `ok` to the client, which then sends data frames
    /// ending with an empty one; they are passed on, and the helper's answer (an exit frame of 0, or an error) goes back.
    /// Blocks; call it off the main queue.
    static func relayPut(_ request: Data, over connection: VZVirtioSocketConnection, to reply: Reply) {
        let fd = connection.fileDescriptor
        defer {
            connection.close()
            reply.finish()
        }
        var timeout = timeval(tv_sec: 60, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(reply.fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        guard writeAll(fd, frame(putKind, request)) else { reply.send(failed("cannot send the file to the guest"))
            return }
        reply.send(ok())
        // The helper may stop reading at an error; its answer is read either way.
        var sending = true
        while sending {
            guard let (kind, payload, raw) = readFrame(reply.fd), kind == dataKind else { return }
            if !writeAll(fd, raw) { break }
            sending = !payload.isEmpty
        }
        if let answer = readFrame(fd) {
            reply.send(answer.raw)
        } else {
            reply.send(frame(error, Data("the guest's helper closed the connection".utf8)))
        }
    }

    /// Relays a file out of the guest: the helper's data frames, then its exit frame (or an error), to the client.
    static func relayGet(_ request: Data, over connection: VZVirtioSocketConnection, to reply: Reply) {
        let fd = connection.fileDescriptor
        defer {
            connection.close()
            reply.finish()
        }
        var timeout = timeval(tv_sec: 60, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        guard writeAll(fd, frame(getKind, request)) else { reply.send(failed("cannot send the request to the guest"))
            return }
        reply.send(ok())
        while let (kind, _, raw) = readFrame(fd) {
            guard reply.send(raw) else { return }
            if kind == exit || kind == error { return }
        }
        reply.send(frame(error, Data("the guest's helper closed the connection".utf8)))
    }

    /// Relays a command's answer to a client: `ok` once the command is sent (else the error), then the helper's frames
    /// as they come, ending at an exit or error frame. A client that hangs up ends the command. Blocks; call it off the
    /// main queue.
    static func relayExec(_ argv: [String], over connection: VZVirtioSocketConnection, to reply: Reply,
                          timeout: TimeInterval? = nil, timedOut: String = "") {
        defer { reply.finish() }
        let problem = execFrames(argv, over: connection, timeout: timeout, timedOut: timedOut, hangup: reply.fd,
                                 started: { reply.send(ok()) }, each: { _, _, raw in reply.send(raw) })
        if let problem { reply.send(failed(problem)) }
    }

    /// Runs a command in the guest and hands each frame of its answer to `each` (its kind, payload, and bytes) until an
    /// exit or error frame, or until `each` returns false. Outlasting `timeout` gives `timedOut` on standard error and an
    /// exit of 124; a helper that closes the connection gives an error frame. `hangup`, when given, is a descriptor whose
    /// turning readable ends the command (a client that hung up). Returns why the command could not be sent, else nil,
    /// having called `started` first. Blocks; call it off the main queue.
    static func execFrames(_ argv: [String], over connection: VZVirtioSocketConnection, timeout: TimeInterval?, timedOut: String,
                           hangup: Int32?, started: () -> Void, each: (UInt8, Data, Data) -> Bool) -> String? {
        let limit = timeout.map { Date().addingTimeInterval($0) }
        let fd = connection.fileDescriptor
        defer { connection.close() }
        guard let json = try? JSONSerialization.data(withJSONObject: ["argv": argv]), writeAll(fd, frame(exec, json)) else {
            return "cannot send the command to the guest"
        }
        started()
        func synthesized(_ kind: UInt8, _ payload: Data) { _ = each(kind, payload, frame(kind, payload)) }
        func expire() {
            synthesized(stderr, Data(timedOut.utf8))
            synthesized(exit, Data([0, 0, 0, 124]))
        }
        while true {
            // The client sends nothing after its request, so its socket turning readable means it hung up.
            var watch = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0)]
            if let hangup { watch.append(pollfd(fd: hangup, events: Int16(POLLIN), revents: 0)) }
            let wait = limit.map { Int32(max(0, min($0.timeIntervalSinceNow * 1000, Double(Int32.max)))) } ?? -1
            let ready = poll(&watch, nfds_t(watch.count), wait)
            if ready == 0 { expire(); return nil }
            if ready < 0 {
                if errno == EINTR { continue }
                synthesized(error, Data("cannot wait for the guest's helper: \(String(cString: strerror(errno)))".utf8))
                return nil
            }
            if watch.count > 1, watch[1].revents != 0 { return nil }
            // A frame that has begun must arrive within the time left, so a stalled guest cannot hold the call past it.
            if let limit {
                let left = max(limit.timeIntervalSinceNow, 0.001)
                var timeout = timeval(tv_sec: Int(left), tv_usec: Int32((left - left.rounded(.down)) * 1_000_000))
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            }
            guard let (kind, payload, raw) = readFrame(fd) else {
                if let limit, limit.timeIntervalSinceNow <= 0 { expire(); return nil }
                break
            }
            guard each(kind, payload, raw) else { return nil }
            if kind == exit || kind == error { return nil }
        }
        synthesized(error, Data("the guest's helper closed the connection".utf8))
        return nil
    }
}

func readExactly(_ fd: Int32, _ count: Int) -> Data? {
    var buffer = [UInt8](repeating: 0, count: count)
    var got = 0
    while got < count {
        let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, count - got) }
        if n <= 0 { return nil }
        got += n
    }
    return Data(buffer)
}
