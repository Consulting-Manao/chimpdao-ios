import Foundation

/// UNLOCK PIN de l'Infineon 2Go : rendre son PIN utilisable à une carte bloquée, avec le PUK.
///
/// ⚠️ **Absente de `reference/`** : aucun des quatre dépôts n'a de commande de déblocage. Le bridge sait seulement
/// *lire* `69 83` (« PIN locked »), donc jusqu'ici le PUK qu'on fait noter à l'utilisateur ne servait à rien.
/// Commande relevée dans la bibliothèque **officielle d'Infineon** `BlockchainSecurity2Go-Python-Library`
/// (`blocksec2go/commands.py`, fonction `unlock_pin`, et son CLI `blocksec2go/cli/unlock_pin.py`) : le code
/// d'Infineon contre l'applet d'Infineon. Source autorisée par Pamphile le 2026-12-09, faute d'autre référence
/// technique ; le manuel « Blockchain Security 2Go Starter Kit » n'a pas pu être récupéré (le CDN d'Infineon rend
/// `202` et du HTML à la place du PDF).
///
/// `00 46 00 00 <Lc> <PUK> 00`, le PUK en **octets bruts** — ceux que SET PIN ou CHANGE PIN ont rendus, pas leur
/// écriture hexadécimale. C'est le piège de cette commande, et le CLI d'Infineon le montre bien : il *affiche* le
/// PUK en hexadécimal (`puk.hex()`) et le *relit* avec `bytes_from_hex()` avant de l'envoyer. Nous l'affichons de
/// la même façon, donc ce qu'une personne retape (16 caractères) repasse par ``puk(typed:)``.
///
/// L'octet final `00` suit Infineon (son `transceive` en ajoute un à toutes ses commandes). Le bridge, lui, n'en
/// met pas à VERIFY PIN (`00 44`), qui a exactement la même forme : l'applet accepte donc les deux. Ici c'est
/// Infineon qui fait foi, c'est sa commande.
///
/// Statuts : `90 00` débloqué (aucune donnée en réponse) · `63 Cx` mauvais PUK, x essais restants · `69 83` carte
/// bloquée **définitivement**, plus aucun PUK ne la rouvrira · `69 85` cette carte n'a pas de PIN.
extension Infineon2Go {
    /// UNLOCK PIN. Le PUK doit faire exactement ``pukLength`` octets, vérifié **avant** le tap : un PUK de la
    /// mauvaise taille consommerait un essai pour rien, et la carte en compte peu.
    static func unlockPINAPDU(puk: Data) throws(ChipError) -> Data {
        guard puk.count == Int(pukLength) else { throw .invalidPUK }
        return Data([0x00, 0x46, 0x00, 0x00, UInt8(puk.count)]) + puk + [0x00]
    }

    /// Réponse à UNLOCK PIN : la carte ne renvoie aucune donnée, seul le statut compte.
    static func parseUnlockPIN(_ response: APDUResponse) throws(ChipError) {
        guard response.statusWord == 0x9000 else {
            if response.sw1 == 0x63 { throw .wrongPUK(retriesLeft: Int(response.sw2 & 0x0F)) }
            if response.statusWord == 0x6983 { throw .cardLockedForGood }
            if response.statusWord == 0x6985 { throw .pinNotSet }
            throw .status(command: "UNLOCK PIN", statusWord: response.statusWord)
        }
    }

    /// Le PUK tel qu'une personne le retape, en octets.
    ///
    /// On l'affiche en hexadécimal, donc elle le recopie en hexadécimal : 16 caractères. Les espaces, tirets et
    /// deux-points sont ignorés, parce qu'on l'écrit souvent par groupes et qu'un séparateur recopié ne doit pas
    /// coûter un essai. La casse est libre.
    static func puk(typed: String) throws(ChipError) -> Data {
        let cleaned = typed.filter { !$0.isWhitespace && $0 != "-" && $0 != ":" }
        guard let puk = Data(hex: cleaned), puk.count == Int(pukLength) else { throw .invalidPUK }
        return puk
    }
}

/// UNLOCK PIN envoyé, mais la réponse n'est jamais arrivée (carte retirée, feuille NFC coupée) : on ne sait ni si
/// la carte est débloquée, ni si un essai a été consommé. Ne jamais conclure « rien n'a changé », et ne jamais
/// réessayer tout seul — chaque essai se compte, et le dernier bloque la carte pour de bon.
struct UnlockPINOutcomeUnknown: Error, Equatable {
    let underlying: ChipError
}

extension ChipSigning {
    /// Débloquer le PIN, dans une seule session NFC : lecture de la clé (SELECT → GET KEY INFO : bonne carte ?
    /// PIN actif ?) → SELECT → UNLOCK PIN. Une autre carte, une DUOX ou une carte sans PIN ne reçoivent **aucun**
    /// PUK : un essai consommé sur la mauvaise carte serait perdu pour rien.
    ///
    /// Si la réponse se perd : `UnlockPINOutcomeUnknown`.
    static func unlockPIN(_ transport: some APDUTransport, expectedKey: ChipPublicKey, puk: Data) async throws {
        let apdu = try Infineon2Go.unlockPINAPDU(puk: puk)
        let card = try await ChipDetector.readKey(transport)
        guard card.publicKey == expectedKey else { throw ChipError.wrongCard }
        guard card.kind == .infineon2Go else { throw ChipError.pinUnsupported }
        guard card.pinActive else { throw ChipError.pinNotSet }
        _ = try Infineon2Go.parseSelect(try await transport.send(Infineon2Go.selectAPDU))
        let response: APDUResponse
        do {
            response = try await transport.send(apdu)
        } catch let error as ChipError {
            throw UnlockPINOutcomeUnknown(underlying: error)
        } catch {
            throw UnlockPINOutcomeUnknown(underlying: .transport(error.localizedDescription))
        }
        try Infineon2Go.parseUnlockPIN(response)
    }
}
