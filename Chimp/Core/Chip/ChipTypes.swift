import Foundation

/// Les deux puces de carte ChimpDAO.
nonisolated enum ChipKind: String, Equatable, Sendable {
    /// Infineon Blockchain Security 2Go (`infineon2go` dans nfc-bridge).
    case infineon2Go
    /// NXP MIFARE DUOX (`duox` dans nfc-bridge).
    case duox

    var curve: ChipCurve {
        switch self {
        case .infineon2Go: .secp256k1
        case .duox: .p256
        }
    }

    /// Nom technique, non traduit (écrans de développement uniquement).
    var displayName: String {
        switch self {
        case .infineon2Go: "Infineon Blockchain Security 2Go"
        case .duox: "NXP MIFARE DUOX"
        }
    }
}

/// Courbe de la clé de la puce. Les noms sont ceux du terminal (`ChipCurve` dans `chain/types.ts`).
nonisolated enum ChipCurve: String, Equatable, Sendable {
    case secp256k1 = "secp256k1"
    case p256 = "P-256"
}

/// Clé publique d'une puce : 65 octets SEC1 non compressés (`04 ‖ X ‖ Y`), comme le bridge la renvoie
/// (`pubBytesFromHex` dans `chain/env.ts` refuse toute autre longueur).
nonisolated struct ChipPublicKey: Equatable, Hashable, Sendable {
    let bytes: Data

    init(_ bytes: Data) throws(ChipError) {
        guard bytes.count == 65, bytes.first == 0x04 else {
            throw .invalidPublicKey(length: bytes.count)
        }
        self.bytes = Data(bytes)
    }

    /// Depuis les 130 caractères hexadécimaux gardés sur le téléphone ou lus sur la chaîne.
    init(hex: String) throws(ChipError) {
        try self.init(Data(hex: hex) ?? Data())
    }

    /// 130 caractères hexadécimaux minuscules, format du bridge (`publicKey` de `read-pubkey`).
    var hex: String { bytes.hexString }
}

/// Ce qu'une lecture de carte rapporte (équivalent de `KeyInfo` du bridge, sans les compteurs).
nonisolated struct ChipKeyInfo: Equatable, Sendable {
    let kind: ChipKind
    let publicKey: ChipPublicKey
    /// Infineon : octet 0 de la réponse au SELECT = `01`. DUOX : toujours faux (pas de PIN).
    let pinActive: Bool

    var curve: ChipCurve { kind.curve }

    /// Une puce à PIN qui n'en a pas (déblocage interrompu, carte jamais configurée) : elle ne signe rien avant d'en avoir un.
    var lacksPIN: Bool { kind == .infineon2Go && !pinActive }
}

/// Erreurs de lecture ou de signature d'une puce. Aucune n'est avalée : elles remontent jusqu'à l'écran.
nonisolated enum ChipError: Error, Equatable, Sendable {
    /// Le téléphone ne sait pas lire le NFC (simulateur, iPhone trop ancien).
    case nfcUnavailable
    /// L'utilisateur a fermé la feuille NFC.
    case cancelled
    /// La limite de 60 s d'Apple est atteinte.
    case timeout
    /// Plusieurs cartes dans le champ.
    case multipleTags
    /// iOS a présenté un tag qu'on ne sait pas interroger par APDU (ni ISO 7816, ni MIFARE DESFire).
    case unsupportedTag(String)
    /// Ni Infineon 2Go ni DUOX (`Unknown chip` dans nfc-bridge).
    case unknownChip
    /// Infineon : la clé n°1 n'existe pas. Une carte sans clé est refusée : on n'en génère jamais.
    case noKey(statusWord: UInt16)
    /// La puce a répondu un statut inattendu à une commande.
    case status(command: String, statusWord: UInt16)
    /// Réponse de la puce illisible ou trop courte.
    case malformedResponse(String)
    /// Clé publique qui n'est pas au format SEC1 non compressé de 65 octets.
    case invalidPublicKey(length: Int)
    /// La liaison radio a échoué (carte retirée trop tôt, session fermée…). Le texte vient d'iOS.
    case transport(String)
    /// La session NFC s'est terminée pour une autre raison. Le texte vient d'iOS.
    case sessionFailed(String)
    /// La carte présentée n'est pas celle qui a été lue avant (sa clé publique diffère).
    case wrongCard
    /// La carte présentée n'est pas une de celles qui peuvent signer (paiement : la carte de ce wallet, ou une carte
    /// du compte). Sa clé est rapportée pour dire à l'utilisateur quelle carte il a tapée (C7). Rien n'a été envoyé
    /// à la carte après la lecture de sa clé : ni PIN, ni signature.
    case cardNotAccepted(tapped: ChipPublicKey)
    /// Infineon : le PIN doit faire 4 à 62 octets (`pinBytes` du bridge).
    case invalidPINLength
    /// Infineon : mauvais PIN (`63 Cx`, x = essais restants).
    case wrongPIN(retriesLeft: Int)
    /// Infineon : PIN bloqué (`69 83`). Il reste le PUK (UNLOCK PIN).
    case pinLocked
    /// Infineon : le PUK saisi ne fait pas 8 octets (16 caractères hexadécimaux). Rien n'a été envoyé à la carte.
    case invalidPUK
    /// Infineon : mauvais PUK à UNLOCK PIN (`63 Cx`, x = essais restants). Chaque essai se compte.
    case wrongPUK(retriesLeft: Int)
    /// Infineon : `69 83` à UNLOCK PIN, trop de PUK faux. La carte ne se rouvrira plus, par aucun code.
    case cardLockedForGood
    /// Infineon : la carte a un PIN et il n'a pas été donné (`69 85` au SIGN).
    case pinRequired
    /// Infineon : SET PIN refusé d'avance, la carte a déjà un PIN (rien n'a été envoyé).
    case pinAlreadySet
    /// Carte à PIN qui n'en a pas : refusée avant toute signature, ou CHANGE PIN répondu `69 85`. Rien n'a changé.
    case pinNotSet
    /// SET PIN demandé à une puce qui n'a pas de PIN (DUOX).
    case pinUnsupported
    #if CHIMP_ADMIN
    /// Mode admin : génération refusée, la carte a déjà une clé n°1.
    case keyAlreadyPresent
    /// Mode admin : cette puce ne sait pas générer de clé (DUOX).
    case keyGenerationUnsupported(String)
    /// Mode admin : la puce a créé la clé à un autre index que 1.
    case unexpectedKeySlot(UInt8)
    #endif
}

extension ChipError: LocalizedError {
    /// Textes des écrans de développement (mode admin), non traduits.
    var errorDescription: String? {
        switch self {
        case .nfcUnavailable: "This device can't read NFC."
        case .cancelled: "Scan cancelled."
        case .timeout: "The scan timed out (60 s)."
        case .multipleTags: "More than one card in the field. Use only one card."
        case .unsupportedTag(let kind): "This tag can't be read here (\(kind))."
        case .unknownChip: "Unknown chip: not an Infineon 2Go or a MIFARE DUOX."
        case .noKey(let sw): "This card has no key (status \(sw.hexStatus))."
        case .status(let command, let sw): "\(command) failed (status \(sw.hexStatus))."
        case .malformedResponse(let detail): "Unreadable answer from the card: \(detail)"
        case .invalidPublicKey(let length): "The card's public key is not a 65-byte SEC1 key (\(length) bytes)."
        case .transport(let detail): "The connection to the card was lost: \(detail)"
        case .sessionFailed(let detail): "NFC session failed: \(detail)"
        case .wrongCard: "This is not the card that was read before."
        case .cardNotAccepted(let tapped): "This card can't sign this (\(tapped.hex.prefix(12))…)."
        case .invalidPINLength: "The PIN must be 4 to 62 characters."
        case .wrongPIN(let retries): "Wrong PIN, \(retries) tries left."
        case .pinLocked: "The PIN is locked."
        case .invalidPUK: "The unlock code is 16 hex characters. Nothing was sent to the card."
        case .wrongPUK(let retries): "Wrong unlock code, \(retries) tries left."
        case .cardLockedForGood: "This card is locked for good: no unlock code will open it any more."
        case .pinRequired: "This card needs its PIN to sign."
        case .pinAlreadySet: "This card already has a PIN. Nothing was changed."
        case .pinUnsupported: "This chip has no PIN."
        case .pinNotSet: "This card has no PIN yet. Nothing was changed."
        #if CHIMP_ADMIN
        case .keyAlreadyPresent: "This card already has a key in slot 1. Nothing was generated."
        case .keyGenerationUnsupported(let chip): "\(chip) can't generate a key. Nothing was generated."
        case .unexpectedKeySlot(let slot): "The card created its key in slot \(slot) instead of slot 1. Tell Pamphile before using this card."
        #endif
        }
    }
}

nonisolated extension UInt16 {
    /// Statut APDU sur 4 chiffres hexadécimaux (`6A88`).
    var hexStatus: String { String(format: "%04X", self) }
}
