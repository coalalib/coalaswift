//
//  Curve25519Tests.swift
//  Coala
//
//  Created by Roman on 31/10/2016.
//  Copyright © 2016 NDM Systems. All rights reserved.
//

import XCTest
import Coala
import Curve25519

class Curve25519Tests: XCTestCase {

    override func tearDown() {
        Randomness.setFailsForTesting(false)
        super.tearDown()
    }

    func testKeyPair() throws {
        let keyPair1 = try Curve25519.generateKeyPair()
        let keyPair2 = try Curve25519.generateKeyPair()
        let sharedSecret1 = Curve25519.generateSharedSecret(fromPublicKey: keyPair2.publicKey(),
                                                            andKeyPair: keyPair1)
        let sharedSecret2 = Curve25519.generateSharedSecret(fromPublicKey: keyPair1.publicKey(),
                                                            andKeyPair: keyPair2)
        XCTAssertEqual(keyPair1.publicKey().count, 32)
        XCTAssertEqual(keyPair2.publicKey().count, 32)
        XCTAssertNotEqual(keyPair1.publicKey(), keyPair2.publicKey())
        XCTAssertEqual(sharedSecret1, sharedSecret2)
    }

    /// The system generator reports a failure but leaves the buffer at full length —
    /// exactly the case an `&&` in the check lets through with an all-zero private key.
    func testKeyPairIsCreatedOnlyWhileSystemRandomWorks() throws {
        Randomness.setFailsForTesting(true)
        XCTAssertThrowsError(try Curve25519.generateKeyPair()) { error in
            XCTAssertEqual((error as NSError).domain, NSOSStatusErrorDomain)
        }

        Randomness.setFailsForTesting(false)
        XCTAssertEqual(try Curve25519.generateKeyPair().publicKey().count, 32)
    }

}
