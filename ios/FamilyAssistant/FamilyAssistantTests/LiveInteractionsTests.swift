@testable import FamilyAssistant
import Foundation
import XCTest

func interactionFixture(_ transport: VoiceTransport, duplex: Bool = false) throws -> LiveInteractionSession {
    let data = Data("""
    {
      "interaction_id":"v1_test","auth_token":"auth_tokens/test","api_version":"v1beta",
      "transport":"\(transport.rawValue)","is_duplex":\(duplex),
      "model":"\(duplex ? "gemini-live-duplex-1" : "gemini-live-1")",
      "config":{"api_mode":"interactions","transport":"\(transport.rawValue)"},
      "voice_session_id":"session","profile_id":"resolved"
    }
    """.utf8)
    return try JSONDecoder().decode(LiveInteractionSession.self, from: data)
}

@MainActor
final class FakeInteractionPeer: LiveInteractionTransport {
    private var stream = AsyncStream<Data>.makeStream()
    private var iterator: AsyncStream<Data>.Iterator?
    var opens: [String] = []
    var sent: [String] = []
    var muted = false
    var stopped = false
    var detachCount = 0

    func open(_ session: LiveInteractionSession) async throws {
        opens.append(session.interactionID)
        stream = AsyncStream.makeStream()
        iterator = stream.stream.makeAsyncIterator()
        push(#"{"event_type":"interaction.connected"}"#)
    }

    func push(_ frame: String) { stream.continuation.yield(Data(frame.utf8)) }

    func receive() async throws -> Data? {
        var current = iterator
        let frame = await current?.next()
        iterator = current
        return frame
    }

    func send(_ message: String) async throws {
        let frame = try JSONDecoder().decode(JSONValue.self, from: Data(message.utf8))
        let type = try XCTUnwrap(frame["event_type"]?.stringValue)
        sent.append(type)
        if type == "interaction.complete" { push(#"{"event_type":"interaction.completed"}"#) }
        if type == "interaction.cancel" { push(#"{"event_type":"interaction.cancelled"}"#) }
    }

    func setMuted(_ muted: Bool) { self.muted = muted }
    func stopAudio() { stopped = true }
    func detach() {
        detachCount += 1
        stream.continuation.finish()
    }
}

@MainActor
final class LiveInteractionsTests: XCTestCase {
    private func frame(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    func testControlFramesAndFunctionResults() throws {
        let commands: [(LiveInteractionsCodec.Command, String)] = [
            (.connect("id"), #"{"event_type":"interaction.connect","id":"id"}"#),
            (.audio(Data([1, 2])), #"{"event_type":"input.audio.append","data":"AQI="}"#),
            (.stop, #"{"event_type":"input.audio.stop"}"#),
            (.complete, #"{"event_type":"interaction.complete"}"#),
            (.disconnect, #"{"event_type":"interaction.disconnect"}"#),
            (.cancel, #"{"event_type":"interaction.cancel"}"#)
        ]
        for (command, json) in commands {
            XCTAssertEqual(try frame(LiveInteractionsCodec.encode(command)), try frame(json))
        }
        for error in [true, false] {
            let payload = JSONValue.object([error ? "error" : "result": .string("value")])
            let response = GeminiFunctionResponse(id: "123", name: "tool", response: payload)
            let result = try frame(LiveInteractionsCodec.encode(.result(response)))
            XCTAssertEqual(result, .object([
                "event_type": .string("function_result"), "name": .string("tool"),
                "call_id": .string("123"), "is_error": .bool(error), "result": payload
            ]))
        }
    }

    func testBatchSkipsWrappersAndDecodesUsageAndErrors() throws {
        let data = Data("""
        {"events":[{},{"event_type":"step.start"},{"event_type":"step.delta","text":"ignore"},
        {"event_type":"step.stop"},{"event_type":"future.event"},
        {"event_type":"interaction.status_update","status":"requires_action","usage":{"seconds":7}},
        {"event_type":"usage_update","usage":{"tokens":1}},
        {"event_type":"output.audio.start"},{"event_type":"output.audio.append","data":"AQI="},
        {"event_type":"output.audio.stop"},{"event_type":"output.interrupted"},
        {"event_type":"error","error":{"code":400,"message":"invalid"}}]}
        """.utf8)
        XCTAssertEqual(try LiveInteractionsCodec.decode(data), [
            .status("requires_action", .object(["seconds": .number(7)])),
            .usage(.object(["tokens": .number(1)])), .audioStart, .audio(Data([1, 2])),
            .audioStop, .interrupted, .error(code: .number(400), message: "invalid")
        ])
        XCTAssertEqual(try LiveInteractionsCodec.decode(Data()), [])
        XCTAssertThrowsError(try LiveInteractionsCodec.decode(Data(#"{"event_type":"function_call","name":"missing_id"}"#.utf8)))
    }

    func testRollingCaptionsKeepStartOrderAndIgnoreInterim() throws {
        let frames = Data("""
        {"events":[
        {"event_type":"output.transcript.start","source":"model","transcript_id":"a"},
        {"event_type":"output.transcript.delta","transcript_id":"a","transcription_type":"interim","text":"guess"},
        {"event_type":"output.transcript.start","source":"user","transcript_id":"b"},
        {"event_type":"output.transcript.delta","transcript_id":"b","text":"yes"},
        {"event_type":"output.transcript.delta","transcript_id":"a","text":"hi"},
        {"event_type":"output.transcript.delta","transcript_id":"b","text":"!"},
        {"event_type":"output.transcript.stop","transcript_id":"b"},
        {"event_type":"output.transcript.delta","transcript_id":"a","transcription_type":"final","text":" there"},
        {"event_type":"output.transcript.stop","transcript_id":"a"}]}
        """.utf8)
        var transcript = VoiceTranscript()
        for case let .transcript(caption) in try LiveInteractionsCodec.decode(frames) {
            transcript.apply(caption)
        }
        XCTAssertEqual(transcript.entries.map(\.text), ["hi there", "yes!"])
        XCTAssertEqual(transcript.entries.map(\.speaker), [.assistant, .user])
        XCTAssertFalse(transcript.modelCaptionActive)
    }

    func testDuplexBufferKeepsNewestQuarterSecondAndPadsUnderrun() {
        var playback = DuplexPlayback()
        var pcm = [Int16](repeating: 100, count: 12000)
        pcm[6000] = 16384
        playback.append(pcm.withUnsafeBytes { Data($0) })
        XCTAssertEqual(playback.count, 6000)
        var output = [Float](repeating: -1, count: 6001)
        output.withUnsafeMutableBufferPointer { playback.render(into: $0) }
        XCTAssertEqual(output.first, 0.5)
        XCTAssertEqual(output.last, 0)
        XCTAssertEqual(playback.count, 0)
    }

    func testWebSocketReconnectResumesPCMWithoutStart() async throws {
        let session = try interactionFixture(.websocket)
        let first = FakeGeminiLiveSocket()
        let next = FakeGeminiLiveSocket()
        let client = LiveInteractionsWebSocketClient(session: session) { url in
            XCTAssertEqual(url.path, "/v1beta/interactions/live")
            XCTAssertEqual(url.scheme, "wss")
            XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.name, "auth_token")
            return first.didClose ? next : first
        }
        var events = client.events.makeAsyncIterator()
        try await client.sendAudio(Data([0, 0]))
        first.push(#"{"event_type":"interaction.connected"}"#)
        client.connect()
        let ready = await events.next()
        XCTAssertEqual(ready, .setupComplete)
        try await client.sendAudio(Data([0, 0]))
        try await client.endAudioStream()
        XCTAssertEqual(try first.sentFrames.map { try frame($0)["event_type"]?.stringValue },
                       ["interaction.connect", "input.audio.append", "input.audio.stop"])
        first.push(#"{"event_type":"interaction.requires_reconnection"}"#)
        next.push(#"{"event_type":"interaction.connected"}"#)
        next.push(#"{"event_type":"output.audio.append","data":"AQI="}"#)
        let reattached = await events.next()
        let audio = await events.next()
        XCTAssertEqual(reattached, .setupComplete)
        XCTAssertEqual(audio, .audio(Data([1, 2])))
        XCTAssertTrue(first.didClose)
        XCTAssertEqual(try frame(XCTUnwrap(next.sentFrames.first))["id"], .string("v1_test"))
        client.close()
        client.close()
        while next.sentFrames.count < 2 && !next.didClose { await Task.yield() }
        XCTAssertFalse(next.didClose)
        XCTAssertEqual(try frame(XCTUnwrap(next.sentFrames.last))["event_type"], .string("interaction.complete"))
        next.push(#"{"event_type":"interaction.completed"}"#)
        let done = await events.next()
        XCTAssertEqual(done, .interactionCompleted)
        XCTAssertTrue(next.didClose)
    }

    func testHangupWhileAttachingCompletesWithoutStartingMedia() async throws {
        let socket = FakeGeminiLiveSocket()
        let client = try LiveInteractionsWebSocketClient(session: interactionFixture(.websocket, duplex: true)) { _ in socket }
        var events = client.events.makeAsyncIterator()
        client.connect()
        let deadline = ContinuousClock.now + .seconds(2)
        while socket.sentFrames.isEmpty && ContinuousClock.now < deadline { await Task.yield() }
        client.close()
        socket.push(#"{"event_type":"interaction.connected"}"#)
        while socket.sentFrames.count < 2 && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(try socket.sentFrames.map { try frame($0)["event_type"]?.stringValue },
                       ["interaction.connect", "interaction.complete"])
        socket.push(#"{"event_type":"interaction.completed"}"#)
        let event = await events.next()
        XCTAssertEqual(event, .interactionCompleted)
        XCTAssertTrue(socket.didClose)
    }

    func testMutedDuplexKeepsSendingSilenceAndNeverStopsAudio() async throws {
        let socket = FakeGeminiLiveSocket()
        let client = try LiveInteractionsWebSocketClient(session: interactionFixture(.websocket, duplex: true)) { _ in socket }
        client.setMuted(true)
        socket.push(#"{"event_type":"interaction.connected"}"#)
        client.connect()
        var events = client.events.makeAsyncIterator()
        _ = await events.next()
        try await client.endAudioStream()
        try await client.sendAudio(Data([1, 2]))
        let deadline = ContinuousClock.now + .seconds(2)
        while socket.sentFrames.count < 3 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThanOrEqual(socket.sentFrames.count, 3)
        for message in socket.sentFrames.dropFirst() {
            let value = try frame(message)
            XCTAssertEqual(value["event_type"], .string("input.audio.append"))
            XCTAssertEqual(value["data"], .string(Data(count: 3200).base64EncodedString()))
        }
        client.disconnect()
        _ = await events.next()
        XCTAssertTrue(socket.didClose)
    }

    func testWebRTCReconnectPreservesMuteAndNeverSendsPCM() async throws {
        let peer = FakeInteractionPeer()
        let client = try LiveInteractionsWebRTCClient(session: interactionFixture(.webrtc), peer: peer)
        client.connect()
        var events = client.events.makeAsyncIterator()
        _ = await events.next()
        client.setMuted(true)
        try await client.endAudioStream()
        try await client.sendAudio(Data([1, 2]))
        peer.push(#"{"event_type":"interaction.requires_reconnection"}"#)
        _ = await events.next()
        XCTAssertEqual(peer.opens, ["v1_test", "v1_test"])
        XCTAssertEqual(peer.detachCount, 1)
        XCTAssertTrue(peer.muted)
        XCTAssertFalse(peer.stopped)
        peer.push(#"{"event_type":"function_call","call_id":"c","name":"lookup","arguments":{"x":1}}"#)
        let call = await events.next()
        XCTAssertEqual(call, .toolCall([GeminiFunctionCall(id: "c", name: "lookup", args: .object(["x": .number(1)]))]))
        try await client.sendToolResponses([GeminiFunctionResponse(id: "c", name: "lookup", response: .object([:]))])
        client.cancel()
        let cancelled = await events.next()
        XCTAssertEqual(cancelled, .interactionCancelled)
        XCTAssertEqual(peer.sent, ["function_result", "interaction.cancel"])
        XCTAssertTrue(peer.stopped)
        XCTAssertEqual(peer.detachCount, 2)
    }

    func testProtocolErrorDoesNotLeakServerMessage() async throws {
        let recorder = VoiceDiagnosticRecorder()
        let peer = FakeInteractionPeer()
        let client = try LiveInteractionsWebRTCClient(session: interactionFixture(.webrtc), diagnostics: recorder.diagnostics, peer: peer)
        client.connect()
        var events = client.events.makeAsyncIterator()
        _ = await events.next()
        peer.push(#"{"event_type":"error","error":{"code":400,"message":"secret server text"}}"#)
        _ = await events.next()
        XCTAssertNotNil(client.lastError)
        XCTAssertFalse(String(describing: recorder.records).contains("secret"))
        XCTAssertFalse(String(describing: client.lastError).contains("secret"))
    }
}

// MARK: - Scratch repro (not for upstream)

/// `FakeGeminiLiveSocket` as it was before PR 1908 (f801a615^), renamed, plus a
/// hook between the buffer check and the waiter registration, and two probes.
final class LegacyFakeGeminiLiveSocket: GeminiLiveSocket, @unchecked Sendable {
    private(set) var sentFrames: [String] = []
    private(set) var didClose = false

    private var buffered: [Result<Data?, Error>] = []
    private var waiter: CheckedContinuation<Data?, Error>?
    var suspendSend = false
    var onSendSuspended: (() -> Void)?
    private var sendWaiter: CheckedContinuation<Void, Error>?
    var onReceiveChecked: (() -> Void)?

    var bufferedCount: Int { buffered.count }
    var hasWaiter: Bool { waiter != nil }

    func send(_ text: String) async throws {
        sentFrames.append(text)
        if suspendSend {
            try await withCheckedThrowingContinuation {
                sendWaiter = $0
                onSendSuspended?()
            }
        }
    }

    func receive() async throws -> Data? {
        if !buffered.isEmpty {
            return try buffered.removeFirst().get()
        }
        onReceiveChecked?()
        return try await withCheckedThrowingContinuation { continuation in
            waiter = continuation
        }
    }

    func close() {
        didClose = true
        sendWaiter?.resume(throwing: CancellationError())
        sendWaiter = nil
        if let waiter {
            self.waiter = nil
            waiter.resume(throwing: CancellationError())
        }
    }

    func push(_ json: String) {
        let data = Data(json.utf8)
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: data)
        } else {
            buffered.append(.success(data))
        }
    }
}

/// Parks the first thread that calls `hit()` until `release()`, and lets the
/// main actor wait until that has happened.
final class OneShotGate: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiter: CheckedContinuation<Void, Never>?
    private let semaphore = DispatchSemaphore(value: 0)
    private(set) var hitOnMainThread: Bool?

    func hit() {
        let isMain = Thread.isMainThread
        let (first, pending): (Bool, CheckedContinuation<Void, Never>?) = lock.withLock {
            if fired { return (false, nil) }
            fired = true
            hitOnMainThread = isMain
            let pending = waiter
            waiter = nil
            return (true, pending)
        }
        guard first else { return }
        pending?.resume()
        semaphore.wait()
    }

    @MainActor
    func waitUntilHit() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let already: Bool = lock.withLock {
                if fired { return true }
                waiter = continuation
                return false
            }
            if already { continuation.resume() }
        }
    }

    func release() { semaphore.signal() }
}

@MainActor
final class HangupLegacyFakeReproTests: XCTestCase {
    private func frame(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    /// `LiveInteractionsTests.testHangupWhileAttachingCompletesWithoutStartingMedia`
    /// verbatim, against the pre-1908 fake, plus a probe of where the frame went.
    func testLegacyFakeHangupWhileAttaching() async throws {
        let socket = LegacyFakeGeminiLiveSocket()
        let client = try LiveInteractionsWebSocketClient(session: interactionFixture(.websocket, duplex: true)) { _ in socket }
        var events = client.events.makeAsyncIterator()
        client.connect()
        let deadline = ContinuousClock.now + .seconds(2)
        while socket.sentFrames.isEmpty && ContinuousClock.now < deadline { await Task.yield() }
        client.close()
        socket.push(#"{"event_type":"interaction.connected"}"#)
        while socket.sentFrames.count < 2 && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(try socket.sentFrames.map { try frame($0)["event_type"]?.stringValue },
                       ["interaction.connect", "interaction.complete"])
        XCTAssertEqual(socket.bufferedCount, 0,
                       "PROBE frame left in buffer, receive waiter registered=\(socket.hasWaiter)")
        socket.push(#"{"event_type":"interaction.completed"}"#)
        let event = await events.next()
        XCTAssertEqual(event, .interactionCompleted)
        XCTAssertTrue(socket.didClose)
    }
}

@MainActor
final class HangupInterleavingReproTests: XCTestCase {
    private func frame(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    /// Hang up while attaching, with the client's first receive parked at the
    /// gate; the `connected` frame is pushed while it is parked.
    private func forcedHangup<S: GeminiLiveSocket & Sendable>(
        socket: S,
        gate: OneShotGate,
        push: (String) -> Void,
        sentFrames: () -> [String]
    ) async throws -> [String?] {
        let client = try LiveInteractionsWebSocketClient(session: interactionFixture(.websocket, duplex: true)) { _ in socket }
        var events = client.events.makeAsyncIterator()
        client.connect()
        await gate.waitUntilHit()
        XCTAssertEqual(gate.hitOnMainThread, false, "receive() ran on the main thread")
        client.close()
        push(#"{"event_type":"interaction.connected"}"#)
        gate.release()
        let deadline = ContinuousClock.now + .seconds(2)
        while sentFrames().count < 2 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let types = try sentFrames().map { try frame($0)["event_type"]?.stringValue }
        push(#"{"event_type":"interaction.completed"}"#)
        let event = await events.next()
        XCTAssertEqual(event, .interactionCompleted)
        return types
    }

    func testLegacyFakePushBetweenBufferCheckAndWaiterRegistration() async throws {
        let socket = LegacyFakeGeminiLiveSocket()
        let gate = OneShotGate()
        socket.onReceiveChecked = { gate.hit() }
        let types = try await forcedHangup(socket: socket, gate: gate, push: { socket.push($0) },
                                           sentFrames: { socket.sentFrames })
        XCTAssertEqual(types, ["interaction.connect", "interaction.complete"],
                       "PROBE buffered=\(socket.bufferedCount) waiter=\(socket.hasWaiter)")
    }

    func testCurrentFakePushBeforeAtomicReceiveCheck() async throws {
        let socket = FakeGeminiLiveSocket()
        let gate = OneShotGate()
        socket.beforeReceiveCheck = { gate.hit() }
        let types = try await forcedHangup(socket: socket, gate: gate, push: { socket.push($0) },
                                           sentFrames: { socket.sentFrames })
        XCTAssertEqual(types, ["interaction.connect", "interaction.complete"])
    }

    func testCurrentFakePushAfterAtomicWaiterRegistration() async throws {
        let socket = FakeGeminiLiveSocket()
        let gate = OneShotGate()
        socket.afterReceiveRegistration = { gate.hit() }
        let types = try await forcedHangup(socket: socket, gate: gate, push: { socket.push($0) },
                                           sentFrames: { socket.sentFrames })
        XCTAssertEqual(types, ["interaction.connect", "interaction.complete"])
    }
}
