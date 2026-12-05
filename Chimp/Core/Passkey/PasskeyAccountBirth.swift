import Foundation
import stellarsdk

/// La **note de reprise** d'une création de compte par passkey (CLIENT-INTEGRATION §5.8, point 4).
///
/// Une passkey se crée **avant** que le compte existe sur la chaîne. Entre les deux, l'app peut être
/// tuée, le réseau tomber, la personne partir. Sans note, la passkey créée serait orpheline : elle
/// nommerait une adresse que plus personne ne sait déployer, et il faudrait en refaire une.
///
/// Tout ce qu'elle contient est **public** : un sel, une adresse, un credential id, une clé publique,
/// une adresse de compte de frais. Aucun secret (règle 1) — la clé privée de la passkey ne quitte
/// jamais l'authentificateur.
struct PasskeyBirthNote: Codable, Equatable, Sendable {
    /// Les 32 octets qui déterminent l'adresse. C'est lui qui rend la reprise possible.
    var salt: Data
    /// L'adresse que ce sel prédit, écrite au moment de la création.
    var account: String
    var credentialID: Data
    /// Point SEC1 de 65 octets.
    var publicKey: Data
    /// Le compte de frais qui a servi à prédire l'adresse. S'il change, l'adresse change aussi : une
    /// reprise sous un autre compte de frais déploierait **ailleurs**, et la passkey serait perdue.
    var feePayer: String

    var signer: PasskeySigner {
        PasskeySigner(publicKey: publicKey, credentialID: credentialID, relyingPartyIDHash: PasskeyWebAuthn.relyingPartyIDHash())
    }
}

/// Pourquoi une naissance a été refusée.
enum PasskeyBirthError: Error, Equatable, LocalizedError {
    /// Le compte de frais a changé depuis la note : l'adresse ne serait plus la même (§5.8).
    case feePayerChanged(noted: String, now: String)
    /// L'adresse prédite ne correspond plus à celle de la note, sel identique. Jamais vu en pratique :
    /// signifie que la prédiction elle-même a changé.
    case addressMismatch(noted: String, predicted: String)
    /// La flotte ne reconnaît pas le code sur lequel on allait faire naître le compte : un compte né
    /// sur du code que personne n'a publié ne pourra jamais être mis à jour.
    case wasmNotRecognised(String)
    /// La flotte ne publie aucune tête de compte. Il n'y a alors pas de code connu qui sache gérer
    /// les passkeys : le hash livré avec l'app est le tout premier wasm du compte, dont le
    /// constructeur ne prend que des cartes. On ne propose pas la création par passkey ici.
    case noAccountHead
    /// Le compte est déployé mais ne liste pas la passkey : quelque chose d'autre occupe l'adresse.
    case passkeyNotOnChain(account: String)

    var errorDescription: String? {
        switch self {
        case .feePayerChanged(let noted, let now):
            "This account can no longer be created from this device: it was predicted for fee account \(noted), which is now \(now). Start again with a new passkey."
        case .addressMismatch(let noted, let predicted):
            "The address this passkey names (\(noted)) is no longer the one its salt predicts (\(predicted)). Start again with a new passkey."
        case .wasmNotRecognised(let hash):
            "ChimpDAO has not published the account code this app would use (\(hash)). Update the app, or try again later."
        case .passkeyNotOnChain(let account):
            "The account \(account) exists but does not list this passkey."
        case .noAccountHead:
            "ChimpDAO has not published account code with passkeys on this network yet."
        }
    }
}

/// Où en est une naissance, pour que l'écran le montre au lieu d'une roue muette.
enum PasskeyBirthStep: Int, CaseIterable, Sendable {
    /// Créer la passkey : c'est là que la feuille du système et Face ID apparaissent.
    case passkey
    /// Déployer le compte, aux frais du Worker.
    case deploying
    /// Relire la chaîne : `has_passkey` doit répondre vrai.
    case confirming
}

/// Ce qu'une naissance rapporte.
struct PasskeyAccountBirthResult: Equatable, Sendable {
    let account: String
    let signer: PasskeySigner
    /// `nil` si le compte était déjà déployé (reprise, ou double appel).
    let transactionHash: String?
    /// La création est repartie d'une note au lieu de créer une nouvelle passkey.
    let resumed: Bool
}

/// Faire naître un Main account dont le seul signataire est une passkey (§5.8), de bout en bout et
/// **reprenable**.
///
/// L'ordre compte. La passkey est créée avant le déploiement, parce que le constructeur a besoin de sa
/// clé publique ; donc la note est écrite **avant** d'envoyer quoi que ce soit, et effacée seulement
/// une fois que la chaîne confirme. Entre les deux, rien n'est perdu : le sel suffit à tout refaire,
/// et le déploiement est idempotent sur le sel.
///
/// Les frais passent par le `FeeSigner` habituel : l'app ne détient aucune clé, et la naissance d'un
/// compte sans carte n'en demande pas plus qu'avec.
@MainActor
struct PasskeyAccountBirth {
    let accounts: ChimpAccountClient
    let client: SorobanClient
    let config: ChimpNetworkConfig
    let authenticator: any PasskeyAuthenticator
    let feeSigner: FeeSigner
    /// Lecture de la flotte, pour refuser une naissance sur du code que personne n'a publié.
    let fleetReader: FleetReading
    /// Lit et écrit la note. Le magasin local de l'app en vrai, un faux dans les tests.
    let readNote: @MainActor () throws -> PasskeyBirthNote?
    let writeNote: @MainActor (PasskeyBirthNote?) throws -> Void
    /// Appelé à chaque étape franchie. Par défaut, rien.
    var onStep: @MainActor (PasskeyBirthStep) -> Void = { _ in }

    /// Crée le compte, ou reprend une création interrompue. Sûr à rappeler : il ne déploie jamais deux fois.
    func run() async throws -> PasskeyAccountBirthResult {
        // La tête de la flotte, pas le hash livré avec l'app : c'est le seul code dont on sait qu'il
        // gère les passkeys. L'adresse n'en dépend pas (elle ne tient qu'au payeur de frais et au
        // sel), donc la relire à une reprise est sans danger.
        let wasmHash = try await birthWasmHash()
        let note = try readNote()
        let prepared: PasskeyBirthNote
        if let note {
            prepared = try prepare(resuming: note)
        } else {
            prepared = try await create()
        }
        return try await finish(prepared, wasmHash: wasmHash, resumed: note != nil)
    }

    // MARK: Les deux entrées

    /// Reprise : on ne redemande **pas** de passkey, on reprend celle de la note. On vérifie d'abord
    /// que l'adresse qu'elle nomme est toujours celle que son sel prédit.
    private func prepare(resuming note: PasskeyBirthNote) throws -> PasskeyBirthNote {
        try Self.checkResumable(note, feePayer: config.feePayer, predicted: try accounts.predictedAddress(salt: note.salt))
        return note
    }

    /// La décision pure de la reprise, sans réseau : la note est-elle encore valable ici ?
    ///
    /// Une reprise n'est sûre que sous le **même** compte de frais, parce que l'adresse est
    /// `predict(compte de frais, sel)`. Si le réseau en a changé, redéployer enverrait le compte à une
    /// autre adresse que celle que la passkey porte dans sa poignée : on refuse et on le dit, au lieu
    /// de déployer ailleurs (§5.8).
    static func checkResumable(_ note: PasskeyBirthNote, feePayer: String, predicted: String) throws(PasskeyBirthError) {
        guard note.feePayer == feePayer else {
            throw .feePayerChanged(noted: note.feePayer, now: feePayer)
        }
        guard predicted == note.account else {
            throw .addressMismatch(noted: note.account, predicted: predicted)
        }
    }

    /// La décision pure du code de naissance, à partir d'une flotte déjà lue.
    static func checkWasmRecognised(fleet: Fleet, hash: String) throws(PasskeyBirthError) {
        guard ContractUpdates.birthRecognised(target: fleet.account, hash: hash) else {
            throw .wasmNotRecognised(hash)
        }
    }

    /// Première fois : vérifier le code, tirer un sel, prédire l'adresse, créer la passkey, écrire la note.
    private func create() async throws -> PasskeyBirthNote {
        onStep(.passkey)
        let salt = Self.randomSalt()
        let account = try accounts.predictedAddress(salt: salt)
        let handle = try PasskeyWebAuthn.userHandle(salt: salt, account: account)
        let registration = try await authenticator.createPasskey(userHandle: handle, displayName: Self.displayName)

        guard registration.relyingPartyIDHash == PasskeyWebAuthn.relyingPartyIDHash() else {
            throw PasskeyError.invalid("the new passkey belongs to a different site")
        }
        let note = PasskeyBirthNote(
            salt: salt,
            account: account,
            credentialID: registration.credentialID,
            publicKey: registration.publicKey,
            feePayer: config.feePayer
        )
        // Écrite **avant** le déploiement : à partir d'ici, une coupure ne perd plus rien.
        try writeNote(note)
        return note
    }

    // MARK: Déployer et confirmer

    private func finish(_ note: PasskeyBirthNote, wasmHash: String, resumed: Bool) async throws -> PasskeyAccountBirthResult {
        let signer = note.signer
        onStep(.deploying)
        let (address, hash) = try await accounts.ensureAccount(
            passkeys: [signer], salt: note.salt, wasmHash: wasmHash, feeSigner: feeSigner
        )
        // La chaîne décide : tant qu'elle n'a pas confirmé, la note reste.
        onStep(.confirming)
        let source = try await client.account(config.feePayer)
        guard try await accounts.hasPasskey(account: address, key: signer.publicKey, source: source) else {
            throw PasskeyBirthError.passkeyNotOnChain(account: address)
        }
        try writeNote(nil)
        return PasskeyAccountBirthResult(account: address, signer: signer, transactionHash: hash, resumed: resumed)
    }

    /// Le code sur lequel faire naître : la tête publiée par la flotte.
    private func birthWasmHash() async throws -> String {
        let fleet = try await FleetClient.readFleet(fleetReader, bundledAccount: config.contracts.accountWasmHash)
        let hash = try Self.birthWasmHash(fleet: fleet)
        try Self.checkWasmRecognised(fleet: fleet, hash: hash)
        return hash
    }

    /// La décision pure : sur quel code faire naître un compte à passkey ?
    ///
    /// **La tête de la flotte, jamais le hash livré avec l'app.** Le terminal fait pareil
    /// (« bundles the account head as the wasm new accounts are born on »). Le hash livré est le tout
    /// premier wasm du compte, celui d'avant les passkeys : son `__constructor` ne prend qu'un
    /// argument, et l'appeler avec trois le fait « trapper » dès la simulation
    /// (`Error(Context, InvalidAction)`). Sans tête publiée, il n'y a aucun code connu qui gère les
    /// passkeys, donc on refuse au lieu de retomber sur le hash livré.
    static func birthWasmHash(fleet: Fleet) throws(PasskeyBirthError) -> String {
        guard let head = fleet.account.head, !fleet.account.legacy else { throw .noAccountHead }
        return head
    }

    static let displayName = "Chimp Main account"

    static func randomSalt() -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes)
    }
}
