import CryptoKit
import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Cœur passkey, étape 1 : lecture de l'attestation, DER → `r ‖ s` en low-S, encodage ScVal.
///
/// Les trois vecteurs épinglés viennent de `reference/chimp-contracts/docs/CLIENT-INTEGRATION.md` §4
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

    @Test func theAttestationObjectYieldsTheVectorsKey() throws {
        let registration = try PasskeyAttestation.registration(
            fromAttestationObject: try #require(Data(hex: Self.attestationObject))
        )
        #expect(registration.publicKey == Self.key)
        #expect(registration.credentialID == Self.credentialID)
        #expect(registration.relyingPartyIDHash == Self.relyingPartyIDHash)
    }

    @Test func theAuthenticatorDataAloneYieldsTheSameKey() throws {
        let registration = try PasskeyAttestation.registration(
            fromAuthenticatorData: try bytes(Self.registrationAuthenticatorData)
        )
        #expect(registration.publicKey == Self.key)
    }

    /// Un `COSE_Key` RSA (`kty = 3`, `alg = -257`) : refusé, le contrat ne vérifie que du P-256.
    @Test func anAlgorithmOtherThanES256IsRefused() throws {
        let authData = "1111887d42eec4e491447860c703804e2a45d3287e7f2e3800df85647fd542df5d0000000000000000000000000000000000000000001033333333333333333333333333333333a2010303390100"
        #expect(throws: PasskeyError.self) {
            try PasskeyAttestation.registration(fromAuthenticatorData: try bytes(authData))
        }
    }

    /// Une courbe autre que P-256 (`crv = 2`) avec le bon algorithme : refusée aussi. Seul défaut du
    /// `COSE_Key`, le reste est bien formé.
    @Test func aCurveOtherThanP256IsRefused() throws {
        let authData = "1111887d42eec4e491447860c703804e2a45d3287e7f2e3800df85647fd542df5d0000000000000000000000000000000000000000001033333333333333333333333333333333a5010203262002215820aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa225820bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        #expect(throws: PasskeyError.self) {
            try PasskeyAttestation.registration(fromAuthenticatorData: try bytes(authData))
        }
    }

    /// Sans le drapeau AT, l'`authenticator_data` ne porte aucune nouvelle passkey.
    @Test func authenticatorDataWithoutTheAttestedFlagIsRefused() throws {
        #expect(throws: PasskeyError.self) {
            try PasskeyAttestation.registration(fromAuthenticatorData: [UInt8](Self.authenticatorData))
        }
    }

    /// Des octets après le `COSE_Key`, sans drapeau d'extensions : on a mal lu le découpage, donc refus.
    @Test func trailingBytesAfterTheCOSEKeyAreRefused() throws {
        #expect(throws: PasskeyError.self) {
            try PasskeyAttestation.registration(
                fromAuthenticatorData: try bytes(Self.registrationAuthenticatorData + "00")
            )
        }
    }

    @Test func aTruncatedAttestationIsRefused() throws {
        let truncated = Array(try bytes(Self.registrationAuthenticatorData).prefix(60))
        #expect(throws: PasskeyError.self) {
            try PasskeyAttestation.registration(fromAuthenticatorData: truncated)
        }
    }

    // MARK: DER et low-S (§5.6)

    /// Le cas qui compte : une signature high-S doit sortir en `n − s`, c'est-à-dire exactement la
    /// signature du vecteur. Sans ça, une transaction sur deux « trappe » sur la chaîne.
    @Test func aHighSSignatureIsNormalisedToTheVector() throws {
        let raw = try PasskeyWebAuthn.lowSSignature(fromDER: try #require(Data(hex: Self.derHighS)))
        #expect(raw == Self.signature)
    }

    @Test func aLowSSignaturePassesThroughUnchanged() throws {
        let raw = try PasskeyWebAuthn.lowSSignature(fromDER: try #require(Data(hex: Self.derLowS)))
        #expect(raw == Self.signature)
    }

    /// `r` et `s` sont bien remis à 32 octets chacun, dans cet ordre.
    @Test func derIsSplitIntoThirtyTwoBytesEach() throws {
        let raw = try PasskeyWebAuthn.rawSignature(fromDER: try #require(Data(hex: Self.derLowS)))
        #expect(raw.count == 64)
        #expect(raw.prefix(32) == Self.signature.prefix(32))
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
        "3008020200000202 0000".replacingOccurrences(of: " ", with: ""),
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

    @Test func theVectorsAssertionPassesEveryCheck() throws {
        try PasskeyWebAuthn.checkAssertion(
            authenticatorData: Self.authenticatorData,
            clientDataJSON: Self.clientDataJSON,
            challenge: Self.payload,
            relyingPartyIDHash: Self.relyingPartyIDHash
        )
    }

    /// Une passkey d'un autre site : les 32 premiers octets ne sont pas notre `rp_id_hash`.
    @Test func anAssertionFromAnotherSiteIsRefused() throws {
        #expect(throws: PasskeyError.self) {
            try PasskeyWebAuthn.checkAssertion(
                authenticatorData: Self.authenticatorData,
                clientDataJSON: Self.clientDataJSON,
                challenge: Self.payload,
                relyingPartyIDHash: PasskeyWebAuthn.relyingPartyIDHash("example.com")
            )
        }
    }

    /// Drapeaux `0x01` : présence seule, sans vérification de l'utilisateur. Le contrat exige les deux.
    @Test func anAssertionWithoutUserVerificationIsRefused() throws {
        var authenticatorData = Self.authenticatorData
        authenticatorData[32] = PasskeyWebAuthn.flagUserPresent
        #expect(throws: PasskeyError.self) {
            try PasskeyWebAuthn.checkAssertion(
                authenticatorData: authenticatorData,
                clientDataJSON: Self.clientDataJSON,
                challenge: Self.payload,
                relyingPartyIDHash: Self.relyingPartyIDHash
            )
        }
    }

    /// Le `clientDataJSON` lie une autre charge : la passkey a signé autre chose que cette demande.
    @Test func anAssertionBoundToAnotherPayloadIsRefused() throws {
        #expect(throws: PasskeyError.self) {
            try PasskeyWebAuthn.checkAssertion(
                authenticatorData: Self.authenticatorData,
                clientDataJSON: Self.clientDataJSON,
                challenge: Data(repeating: 0xab, count: 32),
                relyingPartyIDHash: Self.relyingPartyIDHash
            )
        }
    }

    /// Les champs dans un autre ordre : le contrat compare un préfixe d'octets, donc refus.
    @Test func aClientDataJSONWithTheFieldsInAnotherOrderIsRefused() throws {
        let reordered = Data(#"{"challenge":"rfAP3_sa4-3USMTJCo2gMlnz1D8kU7wm7Q9R_68T8b0","type":"webauthn.get"}"#.utf8)
        #expect(throws: PasskeyError.self) {
            try PasskeyWebAuthn.checkAssertion(
                authenticatorData: Self.authenticatorData,
                clientDataJSON: reordered,
                challenge: Self.payload,
                relyingPartyIDHash: Self.relyingPartyIDHash
            )
        }
    }

    /// Les plafonds de §11 : un `authenticator_data` ou un `client_data_json` trop long est refusé ici,
    /// pas par le contrat.
    @Test func theSizeCapsOfTheContractAreCheckedFirst() throws {
        #expect(throws: PasskeyError.self) {
            try PasskeyWebAuthn.checkAssertion(
                authenticatorData: Self.authenticatorData + Data(repeating: 0, count: 512),
                clientDataJSON: Self.clientDataJSON,
                challenge: Self.payload,
                relyingPartyIDHash: Self.relyingPartyIDHash
            )
        }
        #expect(throws: PasskeyError.self) {
            try PasskeyWebAuthn.checkAssertion(
                authenticatorData: Self.authenticatorData,
                clientDataJSON: Self.clientDataJSON + Data(repeating: 0x20, count: 1024),
                challenge: Self.payload,
                relyingPartyIDHash: Self.relyingPartyIDHash
            )
        }
    }

    /// Quatrième vérification : la passkey qui répond doit être une de celles demandées. Une liste vide
    /// est le seul cas sans exigence : la connexion « découvrable » de §5.9.
    @Test func anotherPasskeyThanRequestedIsRefused() throws {
        let other = Data(repeating: 0x44, count: 16)
        try PasskeyWebAuthn.checkCredentialID(Self.credentialID, allowed: [])
        try PasskeyWebAuthn.checkCredentialID(Self.credentialID, allowed: [other, Self.credentialID])
        #expect(throws: PasskeyError.self) {
            try PasskeyWebAuthn.checkCredentialID(Self.credentialID, allowed: [other])
        }
    }

    @Test(arguments: [0, 256]) func aCredentialIDOutsideTheContractsRangeIsRefused(length: Int) throws {
        #expect(throws: PasskeyError.self) {
            try PasskeyWebAuthn.checkCredentialID(Data(repeating: 0x33, count: length), allowed: [])
        }
        #expect(throws: PasskeyError.self) {
            try ChipAuthEncoding.passkeySigner(
                publicKey: Self.key,
                credentialID: Data(repeating: 0x33, count: length),
                relyingPartyIDHash: Self.relyingPartyIDHash
            )
        }
    }

    // MARK: La poignée de 64 octets (§5.3)

    @Test func theUserHandleIsSaltThenAccount() throws {
        let account = "CAOL3K7VQTDZELQMKTAJB3WUQGL5JLXJKZ2Y44F77NH4CZNLW5I755XI"
        let salt = Data(repeating: 0x5a, count: 32)
        let handle = try PasskeyWebAuthn.userHandle(salt: salt, account: account)
        #expect(handle.count == PasskeyWebAuthn.userHandleBytes)
        #expect(handle.prefix(32) == salt)
        #expect(try PasskeyWebAuthn.account(ofUserHandle: handle) == account)
        let decoded = try PasskeyWebAuthn.decodeUserHandle(handle)
        #expect(decoded.salt == salt)
        #expect(decoded.contractID == Data(try #require(try? account.decodeContractId())))
    }

    @Test(arguments: [31, 33, 63, 65]) func aHandleOfTheWrongLengthIsRefused(length: Int) throws {
        #expect(throws: PasskeyError.self) {
            try PasskeyWebAuthn.decodeUserHandle(Data(repeating: 0, count: length))
        }
    }

    @Test func aSaltOfTheWrongLengthIsRefused() throws {
        #expect(throws: PasskeyError.self) {
            try PasskeyWebAuthn.userHandle(salt: Data(repeating: 0, count: 31), contractID: Data(repeating: 0, count: 32))
        }
    }

    @Test func aHandleForSomethingThatIsNotAContractIsRefused() throws {
        #expect(throws: PasskeyError.self) {
            try PasskeyWebAuthn.userHandle(
                salt: Data(repeating: 0, count: 32),
                account: "GDZE7UWGO3PS6R6RI6F3XIJLX7WGIEFD3X4YQO4AJH4LS3KDY6LLFXG2"
            )
        }
    }

    // MARK: Refus d'encodage

    @Test func aKeyThatIsNotAnUncompressedPointIsRefused() throws {
        for bad in [Data(repeating: 0x04, count: 64), Data([0x02]) + Self.key.dropFirst()] {
            #expect(throws: PasskeyError.self) {
                try ChipAuthEncoding.passkeySigner(
                    publicKey: bad,
                    credentialID: Self.credentialID,
                    relyingPartyIDHash: Self.relyingPartyIDHash
                )
            }
        }
    }

    @Test func aSignatureThatIsNotSixtyFourBytesIsRefused() throws {
        #expect(throws: PasskeyError.self) {
            try ChipAuthEncoding.passkeyAccountAuth(
                publicKey: Self.key,
                authenticatorData: Self.authenticatorData,
                clientDataJSON: Self.clientDataJSON,
                signature: Self.signature.dropLast()
            )
        }
    }

    @Test func anRPIDHashThatIsNotThirtyTwoBytesIsRefused() throws {
        #expect(throws: PasskeyError.self) {
            try ChipAuthEncoding.passkeySigner(
                publicKey: Self.key,
                credentialID: Self.credentialID,
                relyingPartyIDHash: Self.relyingPartyIDHash.dropLast()
            )
        }
    }
}
