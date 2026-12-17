import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Vérification des adresses du destinataire (C1) et pliage du memo ID dans une adresse M.
struct StellarAddressParserTests {
    private let maya = MockSendService.mayaAddress
    private let exchange = MockSendService.exchangeAddress

    private func issue(_ input: String) -> RecipientIssue? {
        guard case .failure(let issue)? = StellarAddressParser.parse(input) else { return nil }
        return issue
    }

    private func recipient(_ input: String) -> StellarRecipient? {
        guard case .success(let recipient)? = StellarAddressParser.parse(input) else { return nil }
        return recipient
    }

    @Test("Adresses acceptées : champ vide ni erreur ni adresse ; G, C et M (memo ID relu) ; copier-coller avec espaces et minuscules")
    func accepted() {
        #expect(StellarAddressParser.parse("") == nil)
        #expect(StellarAddressParser.parse("  \n ") == nil)
        #expect(recipient(maya) == StellarRecipient(address: maya, kind: .account, memoID: nil))
        #expect(recipient(" \(maya.prefix(20))\n\(maya.dropFirst(20)) \n")?.address == maya, "Espaces et retours à la ligne ignorés")
        #expect(recipient(maya.lowercased())?.address == maya, "Même compte, remis en majuscules")
        let contract = MockReceiveDataSource.jungleAddress
        #expect(recipient(contract) == StellarRecipient(address: contract, kind: .contract, memoID: nil))
        let muxed = recipient(MockSendService.exchangeMuxedAddress)
        #expect(muxed?.kind == .muxed)
        #expect(muxed?.memoID == 1_234_567_890)
        #expect(StellarAddressParser.short(maya) == "GCQF…GXPO")
    }

    @Test("Adresses refusées, chacune avec sa raison : clé secrète, fédération, XRPL, Ethereum, faute de frappe, longueur, rien de reconnaissable")
    func refused() throws {
        let realLookingSecret = try #require(try KeyPair.generateRandomKeyPair().secretSeed)
        let muxed = MockSendService.exchangeMuxedAddress
        let rows: [(String, RecipientIssue)] = [
            (realLookingSecret, .secretKey),
            ("S" + String(maya.dropFirst()), .secretKey),
            ("maya*chimp.xyz", .federation),
            ("rHb9CJAWyB4rj91VRWn96DkukG4bwdtyTh", .xrpl),
            ("0x52908400098527886E0F7030069857D2E4169EE7", .evm),
            (String(maya.dropLast()) + "Q", .typo),
            (String(muxed.dropLast()) + "A", .typo),
            (String(MockReceiveDataSource.mainAddress.dropLast()) + "A", .typo),
            (String(maya.prefix(40)), .wrongLength),
            (maya + "A", .wrongLength),
            (String(muxed.dropLast(3)), .wrongLength),
            ("hello", .notStellar),
            ("12345", .notStellar),
        ]
        for (input, expected) in rows { #expect(issue(input) == expected, "\(input)") }
    }

    @Test("Son propre tiroir : il faut passer par Move")
    func ownDrawer() async {
        let model = SendFlowModel(service: MockSendService(delay: .zero))
        await model.load()

        model.addressText = MockReceiveDataSource.mainAddress
        #expect(model.recipientState == .invalid(.ownDrawer(name: "Main account", isMain: true)))

        model.addressText = MockReceiveDataSource.jungleAddress
        #expect(model.recipientState == .invalid(.ownDrawer(name: "Jungle's wallet", isMain: false)))
        #expect(!model.canContinueFromRecipient)

        model.addressText = maya
        #expect(model.recipientState == .valid(StellarRecipient(address: maya, kind: .account, memoID: nil)))
    }

    // MARK: Memo ID

    /// G de l'exchange factice + memo ID 1234567890. Valeur calculée par le SDK Stellar et vérifiée par un calcul
    /// SEP-23 indépendant (clé de 32 octets puis ID de 8 octets, 2026-09-28).
    private let exchangeWithMemo = "MB53FJ3TWAR2IFCHTD4Y2MWYMMOZ7PDCW4DU5OXPZMULLJQQ4PL44AAAAAAETFQC2J5EQ"

    @Test("Memo ID : chiffres seulement, 64 bits ; plié dans l'adresse M de référence (vecteurs SDK et SEP-23), jamais sur une adresse M ou C")
    func memoID() throws {
        #expect(StellarAddressParser.parseMemoID("") == nil)
        #expect(StellarAddressParser.parseMemoID(" 42 ") == .success(42))
        #expect(StellarAddressParser.parseMemoID("1234567890") == .success(1_234_567_890))
        #expect(StellarAddressParser.parseMemoID("18446744073709551615") == .success(UInt64.max))
        #expect(StellarAddressParser.parseMemoID("18446744073709551616") == .failure(.tooLarge))
        #expect(StellarAddressParser.parseMemoID("12a") == .failure(.notANumber))
        #expect(StellarAddressParser.parseMemoID("-1") == .failure(.notANumber))
        // Chiffres arabo-indiens : des « nombres » pour Swift, pas pour un memo ID.
        #expect(StellarAddressParser.parseMemoID("٣") == .failure(.notANumber))

        let base = try #require(recipient(exchange))
        let folded = try #require(StellarAddressParser.folding(memoID: 1_234_567_890, into: base))
        #expect(folded.address == exchangeWithMemo)
        #expect(folded.kind == .muxed)
        #expect(folded.memoID == 1_234_567_890)
        // Même valeur que le SDK, calculée ici indépendamment de l'app ; l'adresse M désigne bien le même compte G.
        let sdk = try MuxedAccount(accountId: exchange, id: 1_234_567_890).accountId
        #expect(folded.address == sdk)
        let decoded = try exchangeWithMemo.decodeMuxedAccount()
        #expect(decoded.ed25519AccountId == exchange)
        #expect(decoded.id == 1_234_567_890)

        // Exemple de la norme SEP-23 (clé puis ID, ID 9223372036854775808) : l'ordre inverse, comme `withMemoId` du terminal,
        // donnerait une adresse qui commence par « MAAAAAAA ».
        let account = "GA7QYNF7SOWQ3GLR2BGMZEHXAVIRZA4KVWLTJJFC7MGXUA74P7UJVSGZ"
        let example = "MA7QYNF7SOWQ3GLR2BGMZEHXAVIRZA4KVWLTJJFC7MGXUA74P7UJVAAAAAAAAAAAAAJLK"
        let parsed = try #require(recipient(example))
        #expect(parsed.memoID == 9_223_372_036_854_775_808)
        let sep23Base = try #require(recipient(account))
        let sep23 = try #require(StellarAddressParser.folding(memoID: 9_223_372_036_854_775_808, into: sep23Base))
        #expect(sep23.address == example)
        #expect(sep23.address.hasPrefix("MA7QYNF7SOWQ3GLR2BGMZEHXAVIRZA4KVWLTJJFC7MGXUA74P7UJ"))

        let muxed = try #require(recipient(MockSendService.exchangeMuxedAddress))
        #expect(StellarAddressParser.folding(memoID: 1, into: muxed) == nil)
        let contract = try #require(recipient(MockReceiveDataSource.mainAddress))
        #expect(StellarAddressParser.folding(memoID: 1, into: contract) == nil)
    }
}
