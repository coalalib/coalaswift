//
//  SecurityLayerNew.swift
//  Coala
//
//  Created by Pavel Shatalov on 04/04/2019.
//  Copyright © 2019 NDM Systems. All rights reserved.
//

public enum CoapsError: Error {
    case peerPublicKeyValidationFailed
}

final class SecurityLayer: InLayer {

    struct SecuredSessionKey: Hashable {
        var address: Address
        var proxyAddress: Address?
        var proxySecurityId: UInt?

        func hash(into hasher: inout Hasher) {
            hasher.combine(address)
            hasher.combine(proxyAddress)
            hasher.combine(proxySecurityId)
        }
    }

    private var securedSessionPool = Synchronized(value: [SecuredSessionKey: SecuredSession]())
    private var proxySecurityIdPool = Synchronized(value: [Address: UInt]())
    private(set) var pendingMessages = Synchronized(value: [CoAPMessage]())

    enum SecurityLayerError: Error {
        case sessionNotEstablished
        case payloadExpected
        case handshakeInProgress
        case sourceMessageNotFound
    }

    func run(coala: Coala,
             message: inout CoAPMessage,
             fromAddress: inout Address,
             ack: inout CoAPMessage?) throws {

        guard message.scheme == .coapSecure else {
            if message.getIntegerOptions(.handshakeType).first == 1 {
                try handleIncomingHandshake(coala: coala,
                                            message: message,
                                            fromAddress: fromAddress)
                return
            }

            let hasOptionSessionNotFound = message.getIntegerOptions(.sessionNotFound).first != nil
            let hasOptionSessionExpired = message.getIntegerOptions(.sessionExpired).first != nil

            if hasOptionSessionNotFound || hasOptionSessionExpired {
                if var sourceMessage = coala.messagePool.getSourceMessageFor(message: message) {
                    coala.messagePool.remove(message: sourceMessage)
                    sourceMessage.address = fromAddress

                    var proxySecurityId: UInt?
                    if sourceMessage.proxyViaAddress != nil {
                        proxySecurityId = proxySecurityIdPool.value[fromAddress]
                    }

                    let sessionKey = SecuredSessionKey(
                        address: fromAddress,
                        proxyAddress: sourceMessage.proxyViaAddress,
                        proxySecurityId: proxySecurityId
                    )
                    do {
                        try startSession(
                            with: sessionKey,
                            toAddress: fromAddress,
                            coala: coala,
                            andSendMessage: sourceMessage
                        )
                    } catch {
                        sourceMessage.onResponse?(.error(error: error))
                        throw error
                    }
                }
            }
            return
        }

        var sessionAddress = fromAddress
        let proxySecurityId = getProxySecurityId(from: message)
        if proxySecurityId != nil {
            guard let outgoingMessage = coala.messagePool.getSourceMessageFor(message: message) else {
                throw SecurityLayerError.sourceMessageNotFound
            }
            if let outgoingAddress = outgoingMessage.address,
                outgoingMessage.getOptions(.proxyUri).first == nil {
                    sessionAddress = outgoingAddress
            }
        }

        let sessionKey = SecuredSessionKey(
            address: sessionAddress,
            proxyAddress: message.proxyViaAddress,
            proxySecurityId: proxySecurityId
        )

        guard let session = securedSessionPool.value[sessionKey], let aead = session.aead
            else {
                var sessionNotFound = CoAPMessage(ackTo: message, from: fromAddress, code: .unauthorized)
                sessionNotFound.url = fromAddress.urlForScheme(scheme: .coap)
                sessionNotFound.setOption(.sessionNotFound, value: 1)
                if let proxySecurityId = proxySecurityId {
                    sessionNotFound.setOption(.proxySecurityId, value: proxySecurityId)
                }
                try coala.send(sessionNotFound)
                throw SecurityLayerError.sessionNotEstablished
        }

        if let payload = message.payload {
            message.payload = try aead.open(cipherText: payload.data,
                                            counter: message.messageId)
        }

        if let encryptedUriData = message.getOptions(.coapsUri).first?.data {
            let urlData = try aead.open(
                cipherText: encryptedUriData,
                counter: message.messageId
            )
            if let absoluteURL = String(data: urlData, encoding: .utf8), let url = URL(string: absoluteURL) {
                message.url = url
            }
        }
        message.peerPublicKey = session.peerPublicKey
    }

    func handleIncomingHandshake(coala: Coala, message: CoAPMessage, fromAddress: Address) throws {
        guard let payload = message.payload
        else {
            throw SecurityLayerError.payloadExpected
        }

        switch message.code {
        case .request(.get):
            let proxySecurityId = getProxySecurityId(from: message)
            let sessionKey = SecuredSessionKey(
                address: fromAddress,
                proxyAddress: message.proxyViaAddress,
                proxySecurityId: proxySecurityId
            )

            let session = try SecuredSession(incoming: true)
            securedSessionPool.mutate { $0[sessionKey] = session }
            try session.start(peerPublicKey: payload.data)
            var response = CoAPMessage(ackTo: message, from: fromAddress, code: .content)
            response.setOption(.handshakeType, value: 2)
            if let proxySecurityId = proxySecurityId {
                response.setOption(.proxySecurityId, value: proxySecurityId)
            }
            response.payload = session.publicKey
            // This path throws `handshakeInProgress` below, interrupting the inbound
            // stack before it reaches `LogLayer` — so the GET is logged here or nowhere.
            LogLayer.logSingle(message: message, toAddr: nil, fromAddr: fromAddress)
            try coala.send(response)
            throw SecurityLayerError.handshakeInProgress

        default:
            return
        }
    }
}

extension SecurityLayer: OutLayer {

    func startSession(with sessionKey: SecuredSessionKey,
                      toAddress: Address,
                      coala: Coala,
                      andSendMessage message: CoAPMessage) throws {
        let session = try SecuredSession(incoming: false)
        securedSessionPool.mutate { $0[sessionKey] = session }
        performHandshake(
            coala: coala,
            session: session,
            address: toAddress,
            proxySecurityId: sessionKey.proxySecurityId,
            triggeredBy: message
        ) { [weak self, weak coala] error in
            if let error = error {
                self?.failPendingMessages(toAddress: toAddress, withError: error)
                self?.securedSessionPool.mutate { $0.removeValue(forKey: sessionKey) }
            } else if let coala = coala {
                self?.sendPendingMessages(toAddress: toAddress, usingCoala: coala)
            }
        }
        pendingMessages.mutate { $0.append(message) }
    }

    func run(coala: Coala, message: inout CoAPMessage, toAddress: inout Address) throws {
        guard message.scheme == .coapSecure else { return }
        var proxySecurityId: UInt?
        if message.proxyViaAddress != nil {
            if let existingProxyId = proxySecurityIdPool.value[toAddress] {
                proxySecurityId = existingProxyId
            } else {
                proxySecurityId = UInt(arc4random())
                proxySecurityIdPool.mutate { $0[toAddress] = proxySecurityId }
            }
        }

        message.setOption(.proxySecurityId, value: proxySecurityId)

        let sessionKey = SecuredSessionKey(
            address: toAddress,
            proxyAddress: message.proxyViaAddress,
            proxySecurityId: proxySecurityId
        )

        guard let session = securedSessionPool.value[sessionKey] else {
            try startSession(
                with: sessionKey,
                toAddress: toAddress,
                coala: coala,
                andSendMessage: message
            )
            throw SecurityLayerError.handshakeInProgress
        }

        guard let aead = session.aead else {
            pendingMessages.mutate { $0.append(message) }
            throw SecurityLayerError.handshakeInProgress
        }

        if let payload = message.payload {
            message.payload = try aead.seal(
                plainText: payload.data,
                counter: message.messageId
            )
        }

        if let url = message.url, let urlData = url.absoluteString.data(using: .utf8) {
            let encryptedUrl = try aead.seal(
                plainText: urlData,
                counter: message.messageId
            ) // Same counter?
            message.setOption(.coapsUri, value: encryptedUrl)
        }

        message.removeOption(.uriPath)
        message.removeOption(.uriQuery)
    }

    func performHandshake(
        coala: Coala,
        session: SecuredSession,
        address: Address,
        proxySecurityId: UInt? = nil,
        triggeredBy causingMessage: CoAPMessage,
        completion: @escaping (Error?) -> Void
    ) {
        let url = address.urlForScheme(scheme: .coap)
        var message = CoAPMessage(type: .confirmable, method: .get, url: url)
        message.setOption(.handshakeType, value: 1)
        message.payload = session.publicKey
        message.proxyViaAddress = causingMessage.proxyViaAddress
        message.setOption(.proxySecurityId, value: proxySecurityId)

        if causingMessage.proxyViaAddress != nil && proxySecurityId == nil {
            assertionFailure("Wrong behaviour")
        }

        message.onResponse = { [weak self] response in
            let peerKey: Data
            switch response {
            case .message(let message, let from):
                guard let payload = message.payload else {
                    completion(SecurityLayerError.payloadExpected)
                    return
                }

                let sessionKey = SecuredSessionKey(
                    address: from,
                    proxyAddress: message.proxyViaAddress,
                    proxySecurityId: self?.getProxySecurityId(from: message)
                )
                self?.securedSessionPool.mutate { $0[sessionKey] = session }
                peerKey = payload.data

            case .error(let error):
                completion(error)
                return
            }

            do {
                if let expectedPeerKey = causingMessage.peerPublicKey, peerKey != expectedPeerKey {
                    throw CoapsError.peerPublicKeyValidationFailed
                }
                LogDebug("Secure session established")
                try session.start(peerPublicKey: peerKey)
            } catch {
                LogError("Secure session establishment failed", context: LogContext.error(error))
                completion(error)
                return
            }
            completion(nil)
        }
        try? coala.send(message)
    }

    private func getProxySecurityId(from message: CoAPMessage) -> UInt? {
        return message.getOptions(.proxySecurityId).map { UInt(data: $0.data)}.first
    }

    private func removePendingMessages(toAddress: Address, performingBlock: (CoAPMessage) -> Void) {
        for message in pendingMessages.value.filter({ $0.address == toAddress }) {
            performingBlock(message)
        }
        pendingMessages.mutate { $0.removeAll { $0.address == toAddress } }
    }

    func failPendingMessages(toAddress: Address, withError: Error) {
        removePendingMessages(toAddress: toAddress) { message in
            message.onResponse?(.error(error: withError))
        }
    }

    func sendPendingMessages(toAddress: Address, usingCoala: Coala) {
        removePendingMessages(toAddress: toAddress) { message in
            try? usingCoala.send(message)
        }
    }
}
