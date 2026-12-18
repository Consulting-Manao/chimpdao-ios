import Foundation
import stellarsdk

/// La **note de reprise** d'une création de compte par passkey (CLIENT-INTEGRATION §5.8, point 4).
///
/// Une passkey se crée **avant** que le compte existe sur la chaîne. Entre les deux, l'app peut être
/// tuée, le réseau tomber, la personne partir. Sans note, la passkey créée serait orpheline : elle
/// nommerait une adresse que plus personne ne sait déployer, et il faudrait en refaire une.
///
/// Tout ce qu'elle contient est **public** : un sel, une adresse, un credential id, une clé publique,
/// une adresse de compte de frais. Aucun secret : la clé privée de la passkey ne quitte jamais
/// l'authentificateur, et la graine du compte de frais est dans le trousseau, pas dans la note.
struct PasskeyBirthNote: Codable, Equatable, Sendable {
    /// Les 32 octets qui déterminent l'adresse. C'est lui qui rend la reprise possible.
    var salt: Data
    /// L'adresse que ce sel prédit, écrite au moment de la création.
    var account: String
    var credentialID: Data
    /// Point SEC1 de 65 octets.
    var publicKey: Data
    /// Le compte de frais dérivé de cette passkey, qui déploie le compte : l'adresse en dépend. Une reprise qui
    /// dériverait un autre compte de frais déploierait **ailleurs** ; elle est refusée.
    var feePayer: String
    /// La signature SEP-53 de `bound` par le compte de frais. Revue de sécurité H4-c : la note vit dans le fichier du
    /// portefeuille, qu'une sauvegarde restaure ; sans elle, une clé publique remplacée naîtrait signataire du compte.
    /// `nil` dans une note écrite avant elle, qui ne se reprend pas.
    var binding: Data?

    var signer: PasskeySigner {
        PasskeySigner(publicKey: publicKey, credentialID: credentialID, relyingPartyIDHash: PasskeyWebAuthn.relyingPartyIDHash())
    }

    /// Ce que signe le compte de frais : le sel, le credential id et la clé publique, chacun précédé de sa longueur pour
    /// qu'aucun octet ne passe d'un champ à l'autre. L'adresse et le compte de frais en découlent (`checkResumable`).
    var bound: [UInt8] {
        [salt, credentialID, publicKey].flatMap { withUnsafeBytes(of: UInt32($0.count).bigEndian, Array.init) + $0 }
    }
}

/// Pourquoi une naissance a été refusée.
enum PasskeyBirthError: Error, Equatable, LocalizedError {
    /// La passkey ne redonne plus le compte de frais de la note : l'adresse ne serait plus la même (§5.8).
    case feePayerChanged(noted: String, now: String)
    /// L'adresse prédite ne correspond plus à celle de la note, sel identique. Jamais vu en pratique :
    /// signifie que la prédiction elle-même a changé.
    case addressMismatch(noted: String, predicted: String)
    /// La chaîne ne nomme pas comme tête le code de compte livré avec l'app (une publication plus récente que l'app, un
    /// retour en arrière, ou un RPC qui ment) : aucun compte ne naît avant une mise à jour de l'app.
    case wasmNotRecognised(String)
    /// Le compte est déployé mais ne liste pas la passkey : quelque chose d'autre occupe l'adresse.
    case passkeyNotOnChain(account: String)
    /// La passkey de la note n'est pas signée par son compte de frais : une note d'une version précédente, ou modifiée.
    case noteNotSigned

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
        case .noteNotSigned:
            "This account's setup can't be resumed: it was saved by an earlier version of the app, or changed since. Start again with a new passkey."
        }
    }
}

/// Où en est une naissance, pour que l'écran le montre au lieu d'une roue muette.
enum PasskeyBirthStep: Int, CaseIterable, Sendable {
    /// Créer la passkey : c'est là que la feuille du système et Face ID apparaissent.
    case passkey
    /// Attendre les XLM du compte de frais : l'écran montre son adresse.
    case funding
    /// Déployer le compte, payé par le compte de frais.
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

/// Faire naître un Main account avec une passkey (§5.8), de bout en bout et **reprenable**.
///
/// L'ordre compte, et il est imposé par le compte de frais : il se dérive de la passkey (sortie PRF), et c'est lui qui
/// déploie, donc l'adresse n'est connue qu'**après** la passkey. D'où une poignée qui ne porte que le sel (32 octets) :
/// une connexion retrouve le compte en redérivant le compte de frais. Ensuite la note est écrite, **avant** que quoi
/// que ce soit parte, et effacée seulement une fois que la chaîne confirme. Entre les deux, l'attente des XLM peut durer
/// des jours : une reprise y retombe sans nouvelle passkey, et le déploiement est idempotent sur le sel.
///
/// Une naissance avec carte (`OnboardingModel`, la carte tapée d'abord) prend le même chemin jusqu'au compte de frais
/// financé (`feePasskey`, `waitForFunds`), avec le sel de la carte ; son déploiement est celui de `AccountCreator`.
@MainActor
struct PasskeyAccountBirth {
    let accounts: ChimpAccountClient
    let client: SorobanClient
    let config: ChimpNetworkConfig
    let authenticator: any PasskeyAuthenticator
    /// Lecture de la flotte, pour refuser une naissance quand la chaîne a changé de tête depuis cette version de l'app.
    let fleetReader: FleetReading
    /// Lit et écrit la note. Le magasin local de l'app en vrai, un faux dans les tests.
    let readNote: @MainActor () throws -> PasskeyBirthNote?
    let writeNote: @MainActor (PasskeyBirthNote?) throws -> Void
    /// Appelé à chaque étape franchie. Par défaut, rien.
    var onStep: @MainActor (PasskeyBirthStep) -> Void = { _ in }
    /// L'adresse du compte de frais à financer, dès qu'elle est connue et qu'il est vide.
    var onFunding: @MainActor (String) -> Void = { _ in }
    /// Entre deux lectures du compte de frais pendant l'attente des XLM.
    var fundingPoll: Duration = .seconds(5)

    /// Crée le compte, ou reprend une création interrompue. Sûr à rappeler : il ne déploie jamais deux fois.
    func run() async throws -> PasskeyAccountBirthResult {
        // La tête du code livré, que la chaîne nomme aussi. L'adresse n'en dépend pas (elle ne tient qu'au compte de
        // frais et au sel), donc la relire à une reprise est sans danger.
        let wasmHash = try Self.birthWasmHash(
            chain: try await FleetClient.readFleet(fleetReader).account, published: config.contracts.accountCode
        )
        let (note, fee, resumed) = try await feePasskey(salt: nil)
        try await waitForFunds(fee)
        return try await finish(note, fee: fee, wasmHash: wasmHash, resumed: resumed)
    }

    /// Naissance avec carte : la passkey et son compte de frais financé, pour le sel de la carte. Le code est vérifié
    /// d'abord, comme dans `run()` : refusé au seul déploiement, il le serait après la passkey, le financement et le tap.
    func cardBirthFees(salt: Data) async throws -> CardBirthFees {
        _ = try Self.birthWasmHash(chain: try await FleetClient.readFleet(fleetReader).account, published: config.contracts.accountCode)
        let (note, fee, _) = try await feePasskey(salt: salt)
        try await waitForFunds(fee)
        return CardBirthFees(passkey: note.signer, fee: fee)
    }

    // MARK: La passkey et son compte de frais

    /// La passkey d'une naissance et son compte de frais : celle de la note s'il y en a une (pour une carte, avec le
    /// même sel), sinon une nouvelle, avec `salt` (la carte) ou un sel tiré au hasard.
    func feePasskey(salt: Data?) async throws -> (note: PasskeyBirthNote, fee: FeeAccount, resumed: Bool) {
        if let note = try readNote(), salt == nil || note.salt == salt {
            return (note, try await resume(note), true)
        }
        onStep(.passkey)
        let salt = salt ?? SorobanAuth.randomBytes(count: 32)
        let registration = try await authenticator.createPasskey(userHandle: salt, displayName: Self.displayName)
        guard registration.relyingPartyIDHash == PasskeyWebAuthn.relyingPartyIDHash() else {
            throw PasskeyError.invalid("the new passkey belongs to a different site")
        }
        // Certains authentificateurs ne rendent la sortie PRF qu'à une assertion (Ghostsig fait de même).
        let prf: Data
        if let output = registration.prfOutput { prf = output } else { prf = try await prfOutput(credentialID: registration.credentialID) }
        let seed = FeeKey.seed(prf: prf)
        let keyPair = try FeeKey.keyPair(seed: seed)
        let account = try accounts.predictedAddress(salt: salt, deployer: keyPair.accountId)
        try FeeKeyVault.shared.save(seed: seed, credential: registration.credentialID, for: account)
        var note = PasskeyBirthNote(
            salt: salt, account: account, credentialID: registration.credentialID,
            publicKey: registration.publicKey, feePayer: keyPair.accountId
        )
        note.binding = Data(try keyPair.signMessage(note.bound))
        // Écrite **avant** tout envoi : à partir d'ici, une coupure ne perd plus rien.
        try writeNote(note)
        return (note, FeeAccount(keyPair: keyPair, network: config.network), false)
    }

    /// Reprise : pas de nouvelle passkey. Le compte de frais vient de ce téléphone (Face ID s'il est scellé et pas encore
    /// ouvert : un refus ne mène jamais à la passkey), ou de la passkey de la note (un autre téléphone, une
    /// réinstallation), et doit redonner l'adresse de la note.
    ///
    /// Une note que sa passkey ne reprendra jamais (pas de sortie PRF, un autre compte de frais, une clé que ce compte de
    /// frais n'a pas signée) est oubliée : le prochain essai repart d'une nouvelle passkey, comme la phrase de l'erreur le
    /// dit. Une passkey absente ou refusée la garde.
    private func resume(_ note: PasskeyBirthNote) async throws -> FeeAccount {
        let fees = FeeAccounts(config: config, authenticator: authenticator)
        do {
            var fee = try await fees.known(for: note.account)
            if fee == nil { fee = try fees.remember(prf: try await prfOutput(credentialID: note.credentialID), credential: note.credentialID, for: note.account) }
            guard let fee else { throw FeeAccountError.noPRF }
            try Self.checkResumable(note, feePayer: fee.address, predicted: try accounts.predictedAddress(salt: note.salt, deployer: fee.address))
            guard let binding = note.binding, (try? fee.keyPair.verifyMessage(note.bound, signature: [UInt8](binding))) == true else {
                throw PasskeyBirthError.noteNotSigned
            }
            return fee
        } catch let error where error is PasskeyBirthError || error as? FeeAccountError == .noPRF {
            try writeNote(nil)
            throw error
        }
    }

    private func prfOutput(credentialID: Data) async throws -> Data {
        let assertion = try await authenticator.assertion(challenge: SorobanAuth.randomBytes(count: 32), allowedCredentialIDs: [credentialID], prf: FeeKey.prfInput)
        guard let prf = assertion.prfOutput else { throw FeeAccountError.noPRF }
        return prf
    }

    /// La décision pure de la reprise, sans réseau : la passkey redonne-t-elle le compte de frais et l'adresse de la
    /// note ? Sinon, redéployer enverrait le compte à une autre adresse que celle qu'elle a annoncée (§5.8).
    static func checkResumable(_ note: PasskeyBirthNote, feePayer: String, predicted: String) throws(PasskeyBirthError) {
        guard note.feePayer == feePayer else {
            throw .feePayerChanged(noted: note.feePayer, now: feePayer)
        }
        guard predicted == note.account else {
            throw .addressMismatch(noted: note.account, predicted: predicted)
        }
    }

    /// Attend que le compte de frais ait de quoi payer, l'étape `funding` montrée.
    func waitForFunds(_ fee: FeeAccount) async throws {
        guard try await client.feeAccountState(fee.address)?.isReady != true else { return }
        onStep(.funding)
        onFunding(fee.address)
        try await client.waitForFunds(fee.address, every: fundingPoll)
    }

    // MARK: Déployer et confirmer

    private func finish(_ note: PasskeyBirthNote, fee: FeeAccount, wasmHash: String, resumed: Bool) async throws -> PasskeyAccountBirthResult {
        let signer = note.signer
        onStep(.deploying)
        let (address, hash) = try await accounts.ensureAccount(passkeys: [signer], salt: note.salt, wasmHash: wasmHash, fee: fee)
        // La chaîne décide : tant qu'elle n'a pas confirmé, la note reste.
        onStep(.confirming)
        guard try await accounts.hasPasskey(account: address, key: signer.publicKey, source: try config.readAccount()) else {
            throw PasskeyBirthError.passkeyNotOnChain(account: address)
        }
        try writeNote(nil)
        return PasskeyAccountBirthResult(account: address, signer: signer, transactionHash: hash, resumed: resumed)
    }

    /// La décision pure : sur quel code faire naître un compte, avec carte ou passkey ?
    ///
    /// **La tête du code livré avec l'app**, jamais un hash nommé par le RPC (revue de sécurité F-34b2d37c84 : le
    /// déploiement ne passe pas par le factory, rien sur la chaîne ne vérifie le hash). Et seulement quand la flotte lue
    /// nomme la même tête : une chaîne qui en a changé depuis l'app (publication plus récente, retour en arrière) attend
    /// une mise à jour de l'app. Le RPC peut ainsi empêcher une naissance, jamais en choisir le code.
    static func birthWasmHash(chain: FleetTarget, published: PublishedCode) throws(PasskeyBirthError) -> String {
        guard chain.head.map(ContractUpdates.normHash) == ContractUpdates.normHash(published.head) else {
            throw .wasmNotRecognised(published.head)
        }
        return published.head
    }

    static let displayName = "Chimp Main account"
}
