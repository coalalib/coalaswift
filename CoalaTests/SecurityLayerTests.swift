import XCTest
import Curve25519
@testable import Coala

/// Core SecurityLayer paths: plain-coap pass-through, coaps without a session
/// (outbound queueing / inbound sessionNotFound reply) and incoming handshake
/// handling. Uses a real Coala on a loopback UDP port; replies that the layer
/// sends through `coala.send` are captured with a raw UDP socket and
/// deserialized. XCTest keeps these serial (Synchronized pool wedges under
/// parallel Swift Testing), and all pool reads are polled because the
/// `Synchronized` setter is an async barrier.
final class SecurityLayerTests: XCTestCase {

    private var coala: Coala!
    private var layer: SecurityLayer!

    private func makeCoala(ports: Range<UInt16>) -> Coala? {
        for port in ports {
            if let coala = try? Coala(transport: .udp(port: port)) {
                return coala
            }
        }
        return nil
    }

    override func setUpWithError() throws {
        coala = try XCTUnwrap(makeCoala(ports: 15763..<15783))
        layer = SecurityLayer()
    }

    override func tearDown() {
        Randomness.setFailsForTesting(false)
        coala?.stop()
        coala = nil
        layer = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func pendingMessages() -> [CoAPMessage] {
        return layer?.pendingMessages.value ?? []
    }

    /// Polls until `condition` is true or the timeout elapses.
    private func waitFor(_ description: String,
                         timeout: TimeInterval = 2,
                         condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(condition(), description)
    }

    // MARK: - Outbound

    func testOutboundPlainCoapMessageIsLeftUntouched() throws {
        var message = CoAPMessage(type: .confirmable,
                                  method: .get,
                                  url: URL(string: "coap://127.0.0.1:9/x"))
        message.payload = Data([0x01, 0x02, 0x03])
        let before = try CoAPSerializer.dataWithCoAPMessage(message)
        var toAddress = Address(host: "127.0.0.1", port: 9)

        try layer.run(coala: coala, message: &message, toAddress: &toAddress)

        let after = try CoAPSerializer.dataWithCoAPMessage(message)
        XCTAssertEqual(after, before, "plain coap:// message must pass through unmodified")
        XCTAssertEqual(pendingMessages().count, 0)
    }

    func testOutboundCoapsWithoutSessionThrowsAndQueuesMessage() {
        var message = CoAPMessage(type: .confirmable,
                                  method: .get,
                                  url: URL(string: "coaps://127.0.0.1:9/x"))
        let messageId = message.messageId
        var toAddress = Address(host: "127.0.0.1", port: 9)

        XCTAssertThrowsError(try layer.run(coala: coala,
                                           message: &message,
                                           toAddress: &toAddress)) { error in
            XCTAssertEqual(error as? SecurityLayer.SecurityLayerError, .handshakeInProgress)
        }

        waitFor("message must be queued until the handshake completes") {
            self.pendingMessages().count == 1
        }
        XCTAssertEqual(pendingMessages().first?.messageId, messageId)
    }

    // MARK: - Inbound

    func testInboundCoapsWithoutSessionRepliesSessionNotFoundAndThrows() throws {
        let receiver = try XCTUnwrap(UDPReceiver())
        var message = CoAPMessage(type: .confirmable, code: .request(.get), messageId: 42)
        message.scheme = .coapSecure
        var fromAddress = Address(host: "127.0.0.1", port: receiver.port)
        var ack: CoAPMessage?

        XCTAssertThrowsError(try layer.run(coala: coala,
                                           message: &message,
                                           fromAddress: &fromAddress,
                                           ack: &ack)) { error in
            XCTAssertEqual(error as? SecurityLayer.SecurityLayerError, .sessionNotEstablished)
        }

        let datagram = try XCTUnwrap(receiver.receive(timeout: 2),
                                     "peer must be told that the session was not found")
        let reply = try CoAPSerializer.coapMessageWithData(datagram)
        XCTAssertEqual(reply.getIntegerOptions(.sessionNotFound).first, 1)
        XCTAssertEqual(reply.type, .acknowledgement)
        XCTAssertEqual(reply.messageId, 42)
        XCTAssertEqual(reply.responseCode, .unauthorized)
    }

    // MARK: - Incoming handshake

    func testIncomingHandshakeGetRespondsWithOwnPublicKeyAndThrows() throws {
        let receiver = try XCTUnwrap(UDPReceiver())
        var message = CoAPMessage(type: .confirmable, code: .request(.get), messageId: 7)
        message.setOption(.handshakeType, value: 1)
        message.payload = Data.randomData(length: 32) // peer's Curve25519 public key
        let fromAddress = Address(host: "127.0.0.1", port: receiver.port)

        XCTAssertThrowsError(try layer.handleIncomingHandshake(coala: coala,
                                                               message: message,
                                                               fromAddress: fromAddress)) { error in
            XCTAssertEqual(error as? SecurityLayer.SecurityLayerError, .handshakeInProgress)
        }

        let datagram = try XCTUnwrap(receiver.receive(timeout: 2),
                                     "handshake response must be sent to the peer")
        let reply = try CoAPSerializer.coapMessageWithData(datagram)
        XCTAssertEqual(reply.getIntegerOptions(.handshakeType).first, 2)
        XCTAssertEqual(reply.messageId, 7)
        XCTAssertEqual(reply.responseCode, .content)
        XCTAssertEqual(reply.payload?.data, try Coala.keyPair().publicKey(),
                       "handshake response must carry our own public key")
    }

    // MARK: - System random generator failure

    /// Makes the next key pair creation fail: forgets the cached key pair and makes the
    /// system random generator report an error with a full-length (zero) buffer.
    private func failSystemRandom() {
        Coala.resetKeyPairForTesting()
        Randomness.setFailsForTesting(true)
    }

    private func assertIsRandomFailure(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual((error as NSError).domain, NSOSStatusErrorDomain,
                       "expected the random generator failure, got \(error)", file: file, line: line)
    }

    private func coapsGet(to receiver: UDPReceiver) -> CoAPMessage {
        return CoAPMessage(type: .confirmable,
                           method: .get,
                           url: URL(string: "coaps://127.0.0.1:\(receiver.port)/x"))
    }

    func testOutboundCoapsSendsHandshakeOnlyOnceKeyPairExists() throws {
        failSystemRandom()
        let receiver = try XCTUnwrap(UDPReceiver())
        var toAddress = Address(host: "127.0.0.1", port: receiver.port)
        var failed = coapsGet(to: receiver)

        XCTAssertThrowsError(try layer.run(coala: coala, message: &failed, toAddress: &toAddress)) { error in
            assertIsRandomFailure(error)
        }
        XCTAssertNil(receiver.receive(timeout: 0.5), "no handshake may be sent without a key pair")
        XCTAssertEqual(pendingMessages().count, 0, "message must not wait for a handshake that never starts")

        Randomness.setFailsForTesting(false)
        var retried = coapsGet(to: receiver)
        XCTAssertThrowsError(try layer.run(coala: coala, message: &retried, toAddress: &toAddress)) { error in
            XCTAssertEqual(error as? SecurityLayer.SecurityLayerError, .handshakeInProgress)
        }

        let datagram = try XCTUnwrap(receiver.receive(timeout: 2), "handshake must be sent once a key pair exists")
        let handshake = try CoAPSerializer.coapMessageWithData(datagram)
        XCTAssertEqual(handshake.getIntegerOptions(.handshakeType).first, 1)
        XCTAssertEqual(handshake.payload?.data, try Coala.keyPair().publicKey())
    }

    func testCoalaSendOfCoapsMessageWithoutKeyPairThrowsToCaller() throws {
        failSystemRandom()
        let receiver = try XCTUnwrap(UDPReceiver())

        XCTAssertThrowsError(try coala.send(coapsGet(to: receiver))) { error in
            assertIsRandomFailure(error)
        }
        XCTAssertNil(receiver.receive(timeout: 0.5), "no handshake may be sent without a key pair")
    }

    func testSessionNotFoundRestartWithoutKeyPairFailsTheSourceMessage() throws {
        failSystemRandom()
        let receiver = try XCTUnwrap(UDPReceiver())
        var reportedError: Error?
        var source = coapsGet(to: receiver)
        source.onResponse = { response in
            if case .error(let error) = response { reportedError = error }
        }
        var sessionNotFound = CoAPMessage(type: .acknowledgement,
                                          code: .response(.unauthorized),
                                          messageId: source.messageId)
        sessionNotFound.setOption(.sessionNotFound, value: 1)
        coala.messagePool.push(message: source)
        waitFor("source message must be pooled") {
            self.coala.messagePool.getSourceMessageFor(message: sessionNotFound) != nil
        }
        var fromAddress = Address(host: "127.0.0.1", port: receiver.port)
        var ack: CoAPMessage?

        XCTAssertThrowsError(try layer.run(coala: coala,
                                           message: &sessionNotFound,
                                           fromAddress: &fromAddress,
                                           ack: &ack)) { error in
            assertIsRandomFailure(error)
        }
        assertIsRandomFailure(try XCTUnwrap(reportedError, "the waiting request must be failed, not dropped"))
        XCTAssertNil(receiver.receive(timeout: 0.5), "no handshake may be sent without a key pair")
    }

    func testIncomingHandshakeWithoutKeyPairIsNotAnsweredAndOpensNoSession() throws {
        failSystemRandom()
        let receiver = try XCTUnwrap(UDPReceiver())
        var handshake = CoAPMessage(type: .confirmable, code: .request(.get), messageId: 7)
        handshake.setOption(.handshakeType, value: 1)
        handshake.payload = Data.randomData(length: 32)
        var fromAddress = Address(host: "127.0.0.1", port: receiver.port)

        XCTAssertThrowsError(try layer.handleIncomingHandshake(coala: coala,
                                                               message: handshake,
                                                               fromAddress: fromAddress)) { error in
            assertIsRandomFailure(error)
        }
        XCTAssertNil(receiver.receive(timeout: 0.5), "the peer must get no handshake reply")

        // No session was opened: a secured message from that peer is still rejected.
        var secured = CoAPMessage(type: .confirmable, code: .request(.get), messageId: 8)
        secured.scheme = .coapSecure
        var ack: CoAPMessage?
        XCTAssertThrowsError(try layer.run(coala: coala,
                                           message: &secured,
                                           fromAddress: &fromAddress,
                                           ack: &ack)) { error in
            XCTAssertEqual(error as? SecurityLayer.SecurityLayerError, .sessionNotEstablished)
        }
    }

    func testIncomingHandshakeWithoutPayloadThrowsPayloadExpected() {
        var message = CoAPMessage(type: .confirmable, code: .request(.get))
        message.setOption(.handshakeType, value: 1)
        let fromAddress = Address(host: "127.0.0.1", port: 9)

        XCTAssertThrowsError(try layer.handleIncomingHandshake(coala: coala,
                                                               message: message,
                                                               fromAddress: fromAddress)) { error in
            XCTAssertEqual(error as? SecurityLayer.SecurityLayerError, .payloadExpected)
        }
    }
}

/// Minimal non-blocking UDP listener on an ephemeral loopback port,
/// used to capture datagrams that SecurityLayer sends via `coala.send`.
private final class UDPReceiver {

    private let fd: Int32
    let port: UInt16

    init?() {
        let socketFd = socket(AF_INET, SOCK_DGRAM, 0)
        guard socketFd >= 0 else { return nil }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0 // ephemeral
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socketFd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            close(socketFd)
            return nil
        }

        var boundAddress = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &boundAddress) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(socketFd, $0, &length)
            }
        }
        guard named == 0 else {
            close(socketFd)
            return nil
        }

        let flags = fcntl(socketFd, F_GETFL, 0)
        _ = fcntl(socketFd, F_SETFL, flags | O_NONBLOCK)

        fd = socketFd
        port = UInt16(bigEndian: boundAddress.sin_port)
    }

    /// Polls the socket until a datagram arrives or the timeout elapses.
    func receive(timeout: TimeInterval) -> Data? {
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 2048)
        while Date() < deadline {
            let count = recv(fd, &buffer, buffer.count, 0)
            if count > 0 {
                return Data(buffer[0..<count])
            }
            usleep(20_000)
        }
        return nil
    }

    deinit {
        close(fd)
    }
}
