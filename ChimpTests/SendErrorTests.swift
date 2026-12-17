import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Jalon 7, étapes 3 et 4 : envoi depuis le wallet d'une carte, C7 (mauvaise carte) dans chaque variante, ordre
/// « tap puis PIN » sur le vrai chemin (premier tap qui signe si la carte n'a pas de PIN, second tap limité à la carte
/// lue), raisons d'un échec après la signature.
struct SendErrorTests {
    private let digest = Data((0..<32).map { UInt8($0) })
    private let k1Key = Fixture.infineonKey
    private let r1Key = Fixture.duoxKey

    private func wrongCard(_ model: SendFlowModel) -> (WrongCard, SigningStep)? {
        if case .wrongCard(let card, let retry) = model.signingStage { return (card, retry) }
        return nil
    }

    /// La carte n'a reçu ni VERIFY PIN ni SIGN.
    private func neverVerifiedOrSigned(_ card: FakeInfineon) -> Bool {
        !card.sent.contains { $0.count > 1 && ($0[1] == 0x44 || $0[1] == 0x18) }
    }

    @Test("Le premier tap ne signe jamais sans PIN : carte à PIN lue seulement, carte à PIN non posée refusée, carte hors du compte refusée")
    func chipReadingNeverSignsWithoutPIN() async throws {
        let withPIN = FakeInfineon(key: k1Key)
        let result = try await ChipSigning.readOrSign(withPIN, digests: [digest], acceptedKeys: [k1Key])
        guard case .needsPIN(let info) = result else { Issue.record("expected needsPIN"); return }
        #expect(info.publicKey == k1Key)
        #expect(neverVerifiedOrSigned(withPIN))

        let pinNotSet = FakeInfineon(key: k1Key, pin: nil)
        await #expect(throws: ChipError.pinNotSet) {
            try await ChipSigning.readOrSign(pinNotSet, digests: [digest], acceptedKeys: [r1Key, k1Key])
        }
        #expect(neverVerifiedOrSigned(pinNotSet))

        let outsider = FakeInfineon(key: k1Key, pin: nil)
        await #expect(throws: ChipError.cardNotAccepted(tapped: k1Key)) {
            try await ChipSigning.readOrSign(outsider, digests: [digest], acceptedKeys: [r1Key])
        }
        #expect(neverVerifiedOrSigned(outsider))
    }

    // MARK: C7 · Wrong card

    @Test("Wallet de Jungle, Banana tapée : « Wrong banana! », retaper Jungle avec le même PIN, rien d'envoyé")
    func otherCardOfTheAccount() async {
        let (model, service) = await reviewReadySend(drawerID: "0421")
        service.nextSignError = ChipError.cardNotAccepted(tapped: k1Key)
        model.confirmReview()
        await eventually { model.signingStage == .enteringPin }
        model.pinEntered("1234")
        await eventually { wrongCard(model) != nil }
        guard let (card, retry) = wrongCard(model) else { Issue.record("expected C7"); return }
        #expect(card == WrongCard(reason: .otherWallet, tapped: KnownCard(name: "Banana", color: .banana), needed: KnownCard(name: "Jungle", color: .jungle)))
        #expect(retry == .tapToSign)
        #expect(!model.isSigningLocked, "Rien n'est signé : on peut annuler")
        #expect(service.submitCount == 0)

        model.retryAfterWrongCard()
        #expect(model.signingStage == .scanning(.tapToSign), "« Try again » relance le scan")
        #expect(model.pin == "1234", "Le PIN reste pour retaper la bonne carte")
        await eventually { hasSent(model) }
        #expect(service.lastPin == "1234")
        #expect(model.pin.isEmpty)
    }

    @Test("Carte hors du compte : la carte attendue du wallet est affichée, aucune pour Main ; « Cancel » efface le PIN", arguments: ["0421", "main"])
    func unknownCard(drawerID: String) async {
        let (model, service) = await reviewReadySend(drawerID: drawerID)
        service.nextSignError = ChipError.cardNotAccepted(tapped: r1Key)
        model.confirmReview()
        await eventually { model.signingStage == .enteringPin }
        model.pinEntered("1234")
        await eventually { wrongCard(model) != nil }
        let needed = drawerID == "main" ? nil : KnownCard(name: "Jungle", color: .jungle)
        #expect(wrongCard(model)?.0 == WrongCard(reason: .notYours, tapped: nil, needed: needed))

        model.cancelSigning()
        #expect(model.signingStage == .idle)
        #expect(model.pin.isEmpty)
    }

    // MARK: Tap puis PIN (vrai chemin)

    @Test("Tap puis PIN : le premier tap refusé mène à C7 avant tout PIN")
    func tapThenPinFirstTapRefused() async {
        let (model, service) = await reviewReadySend(drawerID: "0421", order: .tapThenPin)
        service.nextReadError = ChipError.cardNotAccepted(tapped: k1Key)
        model.confirmReview()
        await eventually { wrongCard(model) != nil }
        #expect(wrongCard(model)?.1 == .tapToRead)
        #expect(service.signCount == 0)
        model.retryAfterWrongCard()
        #expect(model.signingStage == .scanning(.tapToRead))
    }

    @Test("Tap puis PIN : le second tap n'accepte que la carte lue au premier ; une autre carte → « your PIN is for Jungle »")
    func tapThenPinSecondTapLimitedToFirstCard() async {
        let (model, service) = await reviewReadySend(drawerID: "main", order: .tapThenPin)
        service.readCardKey = r1Key
        model.confirmReview()
        await eventually { model.signingStage == .enteringPin }
        service.nextSignError = ChipError.cardNotAccepted(tapped: k1Key)
        model.pinEntered("4321")
        await eventually { wrongCard(model) != nil }
        #expect(wrongCard(model)?.0 == WrongCard(reason: .notTheSameCard, tapped: KnownCard(name: "Banana", color: .banana), needed: KnownCard(name: "Jungle", color: .jungle)))
        #expect(wrongCard(model)?.1 == .tapToSign)

        model.retryAfterWrongCard()
        await eventually { hasSent(model) }
        #expect(service.lastOnlyCard == r1Key)
        #expect(service.lastPin == "4321")
    }

    @Test("Tap puis PIN, carte lue sans PIN (compte mixte) : elle signe dans le même tap, pas de second tap")
    func tapThenPinCardWithoutPINSignsAtOnce() async {
        let (model, service) = await reviewReadySend(drawerID: "main", order: .tapThenPin, cards: .mixed)
        service.readCardUsesPin = false
        model.confirmReview()
        await eventually { hasSent(model) }
        #expect(service.readCount == 1)
        #expect(service.signCount == 1, "La signature a eu lieu pendant la lecture")
        #expect(service.submitCount == 1)
        #expect(service.lastPin == nil)
    }

    // MARK: Vrai service

    @Test("Compte de frais pas prêt, ou destinataire fermé, avant le tap : la phrase propre, jamais « vérifiez la connexion »")
    func preparationMessages() {
        let drawer = SendDrawer(id: "main", kind: .main, address: Fixture.otherAccount, balances: [.xlm: 10], usesPin: true)
        let offline = SendFlowModel.preparationMessage(for: URLError(.notConnectedToInternet), drawer: drawer)
        let causes: [Error] = [
            FeeAccountError.notFunded("G"), FeeAccountError.cannotPay("G"), FeeAccountError.needsPasskey, FeeAccountError.noPRF,
            FeeAccountError.notSetUp, PaymentClient.PaymentError.destinationNotOpen, PaymentClient.PaymentError.noTrustline(code: "USDC"),
        ]
        for cause in causes { #expect(SendFlowModel.preparationMessage(for: cause, drawer: drawer) != offline, "\(cause)") }
    }

    @Test("ChainSendService.sign : `onlyCard` réduit les cartes acceptées à la carte lue, jamais hors du compte")
    func chainSignOnlyCard() async throws {
        let signer = KeysSpy()
        let session = AppSession(store: InMemoryLocalWalletStore(), config: .testnet)
        let service = ChainSendService(session: session, wallet: FixedWallet(), signer: signer)
        let prepared = try preparedFromMain(acceptedKeys: [k1Key, r1Key])
        _ = try await service.sign(prepared, pin: "1234", onlyCard: nil)
        #expect(signer.lastKeys == [k1Key, r1Key])
        _ = try await service.sign(prepared, pin: "1234", onlyCard: r1Key)
        #expect(signer.lastKeys == [r1Key])
        let outsider = try ChipPublicKey(Data([0x04] + [UInt8](repeating: 0x33, count: 64)))
        _ = try await service.sign(prepared, pin: "1234", onlyCard: outsider)
        #expect(signer.lastKeys.isEmpty, "Une carte hors du compte ne peut jamais signer")
    }

    // MARK: Raisons d'un échec après la signature

    @Test("Raison affichée après la signature : réseau, compte de frais, signature refusée, refus de Stellar")
    func failureReasons() {
        let trace = PaymentTrace(token: "t", from: "C", destination: "G", units: 1, nonce: 1, preparedAtLedger: 1, expirationLedger: 2)
        func reason(_ error: Error) -> SendFailureReason? { SendFailureReason(PaymentFailure(trace: trace, underlying: error)) }
        #expect(reason(StellarError.rpc("timeout")) == .network)
        #expect(reason(StellarError.sendUnanswered(hash: "a", detail: "x")) == .network)
        #expect(reason(URLError(.notConnectedToInternet)) == .network)
        #expect(reason(FeeAccountError.notFunded("GCCEZQBG5KTHWXPU3FJWHWISNIUHENXKXZKY4QMVA4BL3ZRLGIBPLRFY")) == .feeAccount)
        #expect(reason(FeeAccountError.aboveCap(fee: 40_000_000, cap: 30_000_000)) == .feeAccount)
        #expect(reason(StellarError.signatureRejected("x")) == .signatureRejected)
        #expect(reason(StellarError.simulationFailed("Error(Contract, #10)")) == .refused)
        #expect(reason(StellarError.submitFailed("txBadSeq")) == .refused)
        #expect(reason(StellarError.notConfirmed(hash: "a")) == nil, "Envoyé mais pas confirmé : pas un échec")
    }

    // MARK: Outils

    private func preparedFromMain(acceptedKeys: [ChipPublicKey]) throws -> PreparedSend {
        let account = Fixture.otherAccount
        let token = Fixture.xlmSAC
        let declared = try SACClient.declareTransfer(
            token: token, from: account, to: MockSendService.mayaAddress, units: 10_000_000,
            passphrase: ChimpNetworkConfig.testnet.passphrase, currentLedger: 1000, nonce: 1
        )
        let payment = PreparedPayment(
            authorizer: .account(account), token: token, destination: MockSendService.mayaAddress, units: 10_000_000,
            entry: declared.entry, digest: declared.digest, expirationLedger: 1120, preparedAtLedger: 1000, approvers: Approvers(cards: acceptedKeys)
        )
        let drawer = SendDrawer(id: "main", kind: .main, address: account, balances: [.xlm: 10], usesPin: true)
        let draft = SendDraft(
            recipient: StellarRecipient(address: MockSendService.mayaAddress, kind: .account, memoID: nil),
            recipientName: nil, drawer: drawer, asset: .xlm, amount: 1, network: .testnet
        )
        return PreparedSend(draft: draft, payment: payment)
    }
}

/// Signataire espion : garde les cartes acceptées de la dernière signature.
private final class KeysSpy: ChipSigner, @unchecked Sendable {
    private(set) var lastKeys: [ChipPublicKey] = []

    func sign(digests: [Data], expectedKey: ChipPublicKey, pin: String?) async throws -> [ChipSignedDigest] {
        digests.map { _ in .secp256k1(signature: Data(repeating: 0x11, count: 64)) }
    }

    func sign(digests: [Data], acceptedKeys: [ChipPublicKey], pin: String?) async throws -> CardSignatures {
        lastKeys = acceptedKeys
        let key = acceptedKeys.first ?? MockChipReader.secp256k1Key
        return CardSignatures(card: ChipKeyInfo(kind: .infineon2Go, publicKey: key, pinActive: true), signatures: try await sign(digests: digests, expectedKey: key, pin: pin))
    }

    func readOrSign(digests: [Data], acceptedKeys: [ChipPublicKey]) async throws -> ReadOrSign {
        .signed(try await sign(digests: digests, acceptedKeys: acceptedKeys, pin: nil))
    }

    func setPINAndSign(digests: [Data], expectedKey: ChipPublicKey, newPIN: String) async throws -> PINSetupSignatures {
        PINSetupSignatures(puk: nil, signatures: try await sign(digests: digests, expectedKey: expectedKey, pin: newPIN))
    }

    func verifyPIN(expectedKey: ChipPublicKey, pin: String) async throws {}
}
