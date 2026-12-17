import CryptoKit
import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Cœur passkey, étape 1 : lecture de l'attestation, DER → `r ‖ s` en low-S, encodage ScVal.
///
/// Les trois vecteurs épinglés viennent de `chimpdao-contracts/docs/CLIENT-INTEGRATION.md` §4
/// (`TERMINAL_ACCOUNT_AUTH_WEBAUTHN`, `TERMINAL_PASSKEY_SIGNER`, `TERMINAL_VEC_PASSKEYS`) : ils fixent
/// l'encodage ScVal, et le test les reconstruit depuis la clé, l'`authenticator_data`, le
/// `clientDataJSON` et la signature que la même section donne.
///
/// Ces vecteurs ne couvrent pas les deux conversions où un portage iOS casse en silence, donc en plus :
/// une fixture d'attestation (COSE_Key → point de 65 octets) et un cas DER **high-S** dont la sortie
/// doit être `n − s`. La fixture d'attestation est construite autour de la clé du vecteur, pour que la
/// valeur attendue reste celle de la spécification.
struct PasskeyCoreTests {
    // MARK: Valeurs de §4

    /// `sha256("a call the host bound")`, la charge de 32 octets que le signataire signe.
    static let payload = Data(hex: "adf00fdffb1ae3edd448c4c90a8da03259f3d43f2453bc26ed0f51ffaf13f1bd")!
    static let key = Data(hex: "0451a7580833898ea1b183cbd7350a4099078c6ef1c1e18e970cd7683035f25e7d0110522712b0b5a7cff081685486984a94e6831edac46e7360fa9d834a7a81a1")!
    static let credentialID = Data(repeating: 0x33, count: 16)
    static let relyingPartyIDHash = Data(hex: "1111887d42eec4e491447860c703804e2a45d3287e7f2e3800df85647fd542df")!
    static let authenticatorData = Data(hex: "1111887d42eec4e491447860c703804e2a45d3287e7f2e3800df85647fd542df1d00000000")!
    static let clientDataJSON = Data(#"{"type":"webauthn.get","challenge":"rfAP3_sa4-3USMTJCo2gMlnz1D8kU7wm7Q9R_68T8b0","origin":"https://chimpdao.xyz","crossOrigin":false}"#.utf8)
    /// La signature du vecteur, déjà en `r ‖ s` low-S.
    static let signature = Data(hex: "33fff63cbe61c9aa3b3d7d1e40088ca81668be40af52ee386aac12fb4c12e76615b0b8cf19f910a589cd72826dd792b3d62c26f08fff7fbcf4ca84b42684c2e0")!

    static let accountAuthWebauthn = "AAAAEQAAAAEAAAACAAAADwAAAARhdXRoAAAAEAAAAAEAAAACAAAADwAAAAhXZWJhdXRobgAAABEAAAABAAAAAwAAAA8AAAASYXV0aGVudGljYXRvcl9kYXRhAAAAAAANAAAAJRERiH1C7sTkkUR4YMcDgE4qRdMofn8uOADfhWR/1ULfHQAAAAAAAAAAAAAPAAAAEGNsaWVudF9kYXRhX2pzb24AAAANAAAAhXsidHlwZSI6IndlYmF1dGhuLmdldCIsImNoYWxsZW5nZSI6InJmQVAzX3NhNC0zVVNNVEpDbzJnTWxuejFEOGtVN3dtN1E5Ul82OFQ4YjAiLCJvcmlnaW4iOiJodHRwczovL2NoaW1wZGFvLnh5eiIsImNyb3NzT3JpZ2luIjpmYWxzZX0AAAAAAAAPAAAACXNpZ25hdHVyZQAAAAAAAA0AAABAM//2PL5hyao7PX0eQAiMqBZovkCvUu44aqwS+0wS52YVsLjPGfkQpYnNcoJt15Kz1iwm8I//f7z0yoS0JoTC4AAAAA8AAAADa2V5AAAAAA0AAABBBFGnWAgziY6hsYPL1zUKQJkHjG7xweGOlwzXaDA18l59ARBSJxKwtafP8IFoVIaYSpTmgx7axG5zYPqdg0p6gaEAAAA="
    static let passkeySigner = "AAAAEQAAAAEAAAADAAAADwAAAA1jcmVkZW50aWFsX2lkAAAAAAAADQAAABAzMzMzMzMzMzMzMzMzMzMzAAAADwAAAANrZXkAAAAADQAAAEEEUadYCDOJjqGxg8vXNQpAmQeMbvHB4Y6XDNdoMDXyXn0BEFInErC1p8/wgWhUhphKlOaDHtrEbnNg+p2DSnqBoQAAAAAAAA8AAAAKcnBfaWRfaGFzaAAAAAAADQAAACAREYh9Qu7E5JFEeGDHA4BOKkXTKH5/LjgA34Vkf9VC3w=="
    static let vecPasskeys = "AAAAEAAAAAEAAAABAAAAEQAAAAEAAAADAAAADwAAAA1jcmVkZW50aWFsX2lkAAAAAAAADQAAABAzMzMzMzMzMzMzMzMzMzMzAAAADwAAAANrZXkAAAAADQAAAEEEUadYCDOJjqGxg8vXNQpAmQeMbvHB4Y6XDNdoMDXyXn0BEFInErC1p8/wgWhUhphKlOaDHtrEbnNg+p2DSnqBoQAAAAAAAA8AAAAKcnBfaWRfaGFzaAAAAAAADQAAACAREYh9Qu7E5JFEeGDHA4BOKkXTKH5/LjgA34Vkf9VC3w=="

    // MARK: Fixtures construites autour de la clé du vecteur

    /// `authenticator_data` d'une **création** : mêmes 32 premiers octets, drapeaux `0x5d` (`0x1d` plus
    /// le drapeau AT), AAGUID à zéro, credential id du vecteur, puis le `COSE_Key` de sa clé.
    static let registrationAuthenticatorData = "1111887d42eec4e491447860c703804e2a45d3287e7f2e3800df85647fd542df5d0000000000000000000000000000000000000000001033333333333333333333333333333333a501020326200121582051a7580833898ea1b183cbd7350a4099078c6ef1c1e18e970cd7683035f25e7d2258200110522712b0b5a7cff081685486984a94e6831edac46e7360fa9d834a7a81a1"
    /// Le même, emballé en objet d'attestation CBOR `{fmt: "none", attStmt: {}, authData: …}`.
    static let attestationObject = "a363666d74646e6f6e656761747453746d74a068617574684461746158941111887d42eec4e491447860c703804e2a45d3287e7f2e3800df85647fd542df5d0000000000000000000000000000000000000000001033333333333333333333333333333333a501020326200121582051a7580833898ea1b183cbd7350a4099078c6ef1c1e18e970cd7683035f25e7d2258200110522712b0b5a7cff081685486984a94e6831edac46e7360fa9d834a7a81a1"

    /// La signature du vecteur en DER, **high-S** : `s` remplacé par `n − s`. Sa normalisation doit
    /// rendre exactement la signature du vecteur. La moitié des signatures réelles sont dans ce cas.
    static let derHighS = "3045022033fff63cbe61c9aa3b3d7d1e40088ca81668be40af52ee386aac12fb4c12e766022100ea4f472fe606ef5b76328d7d92286d4be6bad3bd17181ec7feef460ed5de6271"
    /// La même en low-S : elle doit traverser sans changer.
    static let derLowS = "3044022033fff63cbe61c9aa3b3d7d1e40088ca81668be40af52ee386aac12fb4c12e766022015b0b8cf19f910a589cd72826dd792b3d62c26f08fff7fbcf4ca84b42684c2e0"

    private func base64<T: XDREncodable>(_ value: T) throws -> String {
        Data(try XDREncoder.encode(value)).base64EncodedString()
    }

    private func bytes(_ hex: String) throws -> [UInt8] {
        try #require(Data(hex: hex).map { [UInt8]($0) })
    }

    // MARK: Les trois vecteurs épinglés (§4)

    @Test func accountAuthWithWebauthnMatchesTheVector() throws {
        let value = try ChipAuthEncoding.passkeyAccountAuth(
            publicKey: Self.key,
            authenticatorData: Self.authenticatorData,
            clientDataJSON: Self.clientDataJSON,
            signature: Self.signature
        )
        #expect(try base64(value) == Self.accountAuthWebauthn)
    }

    @Test func passkeySignerMatchesTheVector() throws {
        let value = try ChipAuthEncoding.passkeySigner(
            publicKey: Self.key,
            credentialID: Self.credentialID,
            relyingPartyIDHash: Self.relyingPartyIDHash
        )
        #expect(try base64(value) == Self.passkeySigner)
    }

    @Test func vecOfOnePasskeyMatchesTheVector() throws {
        let signer = try ChipAuthEncoding.passkeySigner(
            publicKey: Self.key,
            credentialID: Self.credentialID,
            relyingPartyIDHash: Self.relyingPartyIDHash
        )
        #expect(try base64(SCValXDR.vec([signer])) == Self.vecPasskeys)
    }

    /// Le `rp_id_hash` du vecteur est bien `sha256("chimpdao.xyz")`, calculé et non recopié.
    @Test func relyingPartyIDHashIsTheHashOfTheDomain() {
        #expect(PasskeyWebAuthn.relyingPartyID == "chimpdao.xyz")
        #expect(PasskeyWebAuthn.relyingPartyIDHash() == Self.relyingPartyIDHash)
    }

    /// La charge du vecteur est `sha256("a call the host bound")`, et son base64url fait les
    /// 43 caractères que le préfixe du `clientDataJSON` contient.
    @Test func theVectorsChallengeEncodesAsTheClientDataPrefix() {
        #expect(Data(SHA256.hash(data: Data("a call the host bound".utf8))) == Self.payload)
        let encoded = PasskeyWebAuthn.base64urlEncoded(Self.payload)
        #expect(encoded == "rfAP3_sa4-3USMTJCo2gMlnz1D8kU7wm7Q9R_68T8b0")
        #expect(encoded.count == 43)
        #expect(Self.clientDataJSON.starts(with: PasskeyWebAuthn.clientDataPrefix(challenge: Self.payload)))
    }

    /// La clé d'une passkey ne passe pas par ``ChipPublicKey``, mais l'ancienne surcharge et la
    /// nouvelle doivent produire la même valeur pour une même clé : le chemin des cartes ne bouge pas.
    @Test func theRawKeyOverloadMatchesTheChipKeyOverload() throws {
        let card = try ChipPublicKey(Self.key)
        let proof = SCValXDR.vec([.symbol("Secp256r1")])
        #expect(
            try base64(ChipAuthEncoding.accountAuth(publicKey: card, chipAuth: proof))
                == base64(ChipAuthEncoding.accountAuth(key: Self.key, chipAuth: proof))
        )
    }

    // MARK: L'attestation (COSE_Key → point SEC1)

    @Test("L'attestation, entière ou réduite à l'authenticator_data, rend la clé, le credential id et le rp_id_hash du vecteur")
    func theAttestationYieldsTheVectorsKey() throws {
        let registration = try PasskeyAttestation.registration(
            fromAttestationObject: try #require(Data(hex: Self.attestationObject))
        )
        #expect(registration.publicKey == Self.key)
        #expect(registration.credentialID == Self.credentialID)
        #expect(registration.relyingPartyIDHash == Self.relyingPartyIDHash)

        let alone = try PasskeyAttestation.registration(fromAuthenticatorData: try bytes(Self.registrationAuthenticatorData))
        #expect(alone.publicKey == Self.key)
    }

    /// Chaque ligne n'a qu'un défaut, le reste est bien formé.
    @Test("Une attestation qui n'est pas une passkey P-256 bien découpée est refusée")
    func aMalformedAttestationIsRefused() throws {
        let rows: [(String, String)] = [
            // `COSE_Key` RSA (`kty = 3`, `alg = -257`) : le contrat ne vérifie que du P-256.
            ("algorithme autre que ES256", "1111887d42eec4e491447860c703804e2a45d3287e7f2e3800df85647fd542df5d0000000000000000000000000000000000000000001033333333333333333333333333333333a2010303390100"),
            ("courbe autre que P-256 (`crv = 2`)", "1111887d42eec4e491447860c703804e2a45d3287e7f2e3800df85647fd542df5d0000000000000000000000000000000000000000001033333333333333333333333333333333a5010203262002215820aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa225820bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"),
            ("sans le drapeau AT : aucune nouvelle passkey", Self.authenticatorData.hexString),
            ("octets après le COSE_Key, sans drapeau d'extensions", Self.registrationAuthenticatorData + "00"),
            ("attestation tronquée", String(Self.registrationAuthenticatorData.prefix(120))),
        ]
        for (name, hex) in rows {
            #expect(throws: PasskeyError.self, "\(name)") {
                try PasskeyAttestation.registration(fromAuthenticatorData: try bytes(hex))
            }
        }
    }

    // MARK: DER et low-S (§5.6)

    /// Le cas qui compte : une signature high-S doit sortir en `n − s`, c'est-à-dire exactement la signature du
    /// vecteur. Sans ça, une transaction sur deux « trappe » sur la chaîne.
    @Test("DER → `r ‖ s` : high-S ramenée à la signature du vecteur, low-S inchangée, 32 octets chacun")
    func derIsNormalisedToTheVector() throws {
        let highS = try PasskeyWebAuthn.lowSSignature(fromDER: try #require(Data(hex: Self.derHighS)))
        #expect(highS == Self.signature)
        let lowS = try PasskeyWebAuthn.lowSSignature(fromDER: try #require(Data(hex: Self.derLowS)))
        #expect(lowS == Self.signature)
        let raw = try PasskeyWebAuthn.rawSignature(fromDER: try #require(Data(hex: Self.derLowS)))
        #expect(raw.count == 64 && raw.prefix(32) == Self.signature.prefix(32))
    }

    @Test(arguments: [
        // Un octet de plus que ce que la séquence annonce.
        "3044022033fff63cbe61c9aa3b3d7d1e40088ca81668be40af52ee386aac12fb4c12e766022015b0b8cf19f910a589cd72826dd792b3d62c26f08fff7fbcf4ca84b42684c2e000",
        // Longueur extérieure qui ne correspond pas au contenu.
        "3045022033fff63cbe61c9aa3b3d7d1e40088ca81668be40af52ee386aac12fb4c12e766022015b0b8cf19f910a589cd72826dd792b3d62c26f08fff7fbcf4ca84b42684c2e0",
        // `s` vide.
        "3024022033fff63cbe61c9aa3b3d7d1e40088ca81668be40af52ee386aac12fb4c12e7660200",
        // `s` négatif (bit de poids fort à 1 sans `00` de tête).
        "3044022033fff63cbe61c9aa3b3d7d1e40088ca81668be40af52ee386aac12fb4c12e7660220ea4f472fe606ef5b76328d7d92286d4be6bad3bd17181ec7feef460ed5de6271",
        // `r` sur 33 octets utiles.
        "304502210133fff63cbe61c9aa3b3d7d1e40088ca81668be40af52ee386aac12fb4c12e766022015b0b8cf19f910a589cd72826dd792b3d62c26f08fff7fbcf4ca84b42684c2e0",
        // Pas une SEQUENCE.
        "3144022033fff63cbe61c9aa3b3d7d1e40088ca81668be40af52ee386aac12fb4c12e766022015b0b8cf19f910a589cd72826dd792b3d62c26f08fff7fbcf4ca84b42684c2e0",
        // `s` annoncé plus long que ce qui reste.
        "3044022033fff63cbe61c9aa3b3d7d1e40088ca81668be40af52ee386aac12fb4c12e76602ff15b0b8cf19f910a589cd72826dd792b3d62c26f08fff7fbcf4ca84b42684c2e0",
        // Un troisième INTEGER dans la séquence : des octets en trop, longueur extérieure cohérente.
        "3009020101020101020101",
        // Valeurs nulles : `r` et `s` ne font que des zéros.
        "30080202000002020000",
    ]) func aMalformedDERSignatureIsRefused(hex: String) throws {
        #expect(throws: PasskeyError.self) {
            try PasskeyWebAuthn.rawSignature(fromDER: try #require(Data(hex: hex)))
        }
    }

    /// `s ≥ n` : hors de l'intervalle, refusé avant même la normalisation.
    @Test func anSAtOrAboveTheOrderIsRefused() throws {
        let der = "30440220" + String(repeating: "11", count: 32) + "0220ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551"
        #expect(throws: PasskeyError.self) {
            try PasskeyWebAuthn.lowSSignature(fromDER: try #require(Data(hex: der)))
        }
    }

    // MARK: Les vérifications de §5.5

    @Test("§5.5 : l'assertion du vecteur passe ; chaque écart (autre site, sans vérification, autre charge, autre ordre, plafonds) est refusé ici")
    func assertionChecks() throws {
        func check(
            authenticatorData: Data = Self.authenticatorData, clientDataJSON: Data = Self.clientDataJSON,
            challenge: Data = Self.payload, relyingPartyIDHash: Data = Self.relyingPartyIDHash
        ) throws {
            try PasskeyWebAuthn.checkAssertion(
                authenticatorData: authenticatorData, clientDataJSON: clientDataJSON,
                challenge: challenge, relyingPartyIDHash: relyingPartyIDHash
            )
        }
        try check()

        var presenceOnly = Self.authenticatorData
        presenceOnly[32] = PasskeyWebAuthn.flagUserPresent
        let reordered = Data(#"{"challenge":"rfAP3_sa4-3USMTJCo2gMlnz1D8kU7wm7Q9R_68T8b0","type":"webauthn.get"}"#.utf8)
        let refusals: [(String, () throws -> Void)] = [
            ("une passkey d'un autre site", { try check(relyingPartyIDHash: PasskeyWebAuthn.relyingPartyIDHash("example.com")) }),
            ("drapeaux `0x01` : présence sans vérification de l'utilisateur", { try check(authenticatorData: presenceOnly) }),
            ("le clientDataJSON lie une autre charge", { try check(challenge: Data(repeating: 0xab, count: 32)) }),
            ("champs du clientDataJSON dans un autre ordre", { try check(clientDataJSON: reordered) }),
            ("authenticator_data au-dessus du plafond de §11", { try check(authenticatorData: Self.authenticatorData + Data(repeating: 0, count: 512)) }),
            ("client_data_json au-dessus du plafond de §11", { try check(clientDataJSON: Self.clientDataJSON + Data(repeating: 0x20, count: 1024)) }),
        ]
        for (name, refused) in refusals {
            #expect(throws: PasskeyError.self, "\(name)") { try refused() }
        }
    }

    /// La passkey qui répond doit être une de celles demandées. Une liste vide est le seul cas sans exigence : la
    /// connexion « découvrable » de §5.9. Le contrat borne le credential id à 1…255 octets.
    @Test("La passkey qui répond est une de celles demandées, et son credential id tient dans la plage du contrat")
    func credentialIDChecks() throws {
        let other = Data(repeating: 0x44, count: 16)
        try PasskeyWebAuthn.checkCredentialID(Self.credentialID, allowed: [])
        try PasskeyWebAuthn.checkCredentialID(Self.credentialID, allowed: [other, Self.credentialID])
        #expect(throws: PasskeyError.self) {
            try PasskeyWebAuthn.checkCredentialID(Self.credentialID, allowed: [other])
        }
        for length in [0, 256] {
            #expect(throws: PasskeyError.self) {
                try PasskeyWebAuthn.checkCredentialID(Data(repeating: 0x33, count: length), allowed: [])
            }
            #expect(throws: PasskeyError.self) {
                try ChipAuthEncoding.passkeySigner(
                    publicKey: Self.key, credentialID: Data(repeating: 0x33, count: length),
                    relyingPartyIDHash: Self.relyingPartyIDHash
                )
            }
        }
    }

    // MARK: La poignée de 64 octets (§5.3) et les refus d'encodage

    @Test("La poignée est le sel puis le compte ; une longueur, un sel ou une adresse qui n'est pas un contrat est refusé")
    func theUserHandle() throws {
        let account = "CAOL3K7VQTDZELQMKTAJB3WUQGL5JLXJKZ2Y44F77NH4CZNLW5I755XI"
        let salt = Data(repeating: 0x5a, count: 32)
        let handle = try PasskeyWebAuthn.userHandle(salt: salt, account: account)
        #expect(handle.count == PasskeyWebAuthn.userHandleBytes)
        #expect(handle.prefix(32) == salt)
        #expect(try PasskeyWebAuthn.account(ofUserHandle: handle) == account)
        let decoded = try PasskeyWebAuthn.decodeUserHandle(handle)
        #expect(decoded.salt == salt)
        #expect(decoded.contractID == Data(try #require(try? account.decodeContractId())))

        for length in [31, 33, 63, 65] {
            #expect(throws: PasskeyError.self, "poignée de \(length) octets") {
                try PasskeyWebAuthn.decodeUserHandle(Data(repeating: 0, count: length))
            }
        }
        #expect(throws: PasskeyError.self, "sel de 31 octets") {
            try PasskeyWebAuthn.userHandle(salt: Data(repeating: 0, count: 31), contractID: Data(repeating: 0, count: 32))
        }
        #expect(throws: PasskeyError.self, "une adresse G n'est pas un contrat") {
            try PasskeyWebAuthn.userHandle(
                salt: Data(repeating: 0, count: 32),
                account: "GDZE7UWGO3PS6R6RI6F3XIJLX7WGIEFD3X4YQO4AJH4LS3KDY6LLFXG2"
            )
        }
    }

    @Test("Le signataire refuse une clé qui n'est pas un point non compressé, une signature qui n'a pas 64 octets, un rp_id_hash qui n'en a pas 32")
    func encodingRefusals() throws {
        for bad in [Data(repeating: 0x04, count: 64), Data([0x02]) + Self.key.dropFirst()] {
            #expect(throws: PasskeyError.self) {
                try ChipAuthEncoding.passkeySigner(
                    publicKey: bad, credentialID: Self.credentialID, relyingPartyIDHash: Self.relyingPartyIDHash
                )
            }
        }
        #expect(throws: PasskeyError.self) {
            try ChipAuthEncoding.passkeyAccountAuth(
                publicKey: Self.key, authenticatorData: Self.authenticatorData,
                clientDataJSON: Self.clientDataJSON, signature: Self.signature.dropLast()
            )
        }
        #expect(throws: PasskeyError.self) {
            try ChipAuthEncoding.passkeySigner(
                publicKey: Self.key, credentialID: Self.credentialID, relyingPartyIDHash: Self.relyingPartyIDHash.dropLast()
            )
        }
    }
}
