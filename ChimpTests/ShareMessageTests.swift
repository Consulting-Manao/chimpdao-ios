import Foundation
import Testing
@testable import ChimpDAO

/// Message de « Share » d'un reçu (textes validés par Barth le 2026-10-02).
struct ShareMessageTests {
    static let url = URL(string: "https://stellar.expert/explorer/testnet/tx/abc")!
    static let date = "1 Oct 2026, 14:02"

    @Test("Partage d'un reçu : envoi (montant exact, destinataire court, réseau « play money » sur testnet, preuve en dernier), reçu (sur mainnet sans « play money »), Move et carte ajoutée sans lien")
    func receiptShare() {
        let sent = ShareMessage.text(.sent(to: "GCQF…GXPO"), amount: "25.00 USDC", date: Self.date, network: .testnet, explorerURL: Self.url, hash: "aa")
        let sentLines = sent.components(separatedBy: "\n")
        #expect(sentLines[0] == "🍌 Swoosh! I just sent 25.00 USDC to GCQF…GXPO with ChimpDAO.")
        #expect(ShareMessage.sentPunchlines.contains { String(localized: $0) == sentLines[1] })
        #expect(sentLines[2] == "Stellar Testnet (play money) · \(Self.date)")
        #expect(sentLines.last == "Proof, straight from the jungle: \(Self.url.absoluteString)")

        let received = ShareMessage.text(.received(from: "GBTW…FNMB", into: "Main account"), amount: "1,757.5 XLM", date: Self.date, network: .mainnet, explorerURL: Self.url, hash: "bb")
        let receivedLines = received.components(separatedBy: "\n")
        #expect(receivedLines[0] == "🐵 Bananas incoming! GBTW…FNMB sent me 1,757.5 XLM.")
        #expect(ShareMessage.receivedPunchlines.contains { String(localized: $0) == receivedLines[1] })
        #expect(receivedLines[2] == "Landed in my Main account · Stellar · \(Self.date)")
        #expect(!received.contains("play money"))

        let move = ShareMessage.text(.moved(from: "Main account", to: "Jungle's wallet"), amount: "50.00 USDC", date: Self.date, network: .testnet, explorerURL: Self.url, hash: "cc")
        #expect(move == "🌴 Moved 50.00 USDC from Main account to Jungle's wallet.\nSame jungle, different branch.\nStellar Testnet (play money) · \(Self.date)")
        let card = ShareMessage.text(.cardAdded(card: "Leaf", approvedBy: "Banana"), amount: nil, date: Self.date, network: .testnet, explorerURL: Self.url, hash: "dd")
        #expect(card.hasPrefix("🃏 Leaf just joined my jungle! Banana said yes.\nThe gang keeps growing."))
        #expect(!card.contains("stellar.expert"))
        let unknown = ShareMessage.text(.cardAdded(card: "Leaf", approvedBy: nil), amount: nil, date: Self.date, network: .testnet, explorerURL: nil, hash: "dd")
        #expect(unknown.hasPrefix("🃏 Leaf just joined my jungle!\n"))
    }
}
