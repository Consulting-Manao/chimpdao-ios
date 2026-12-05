#if DESIGN_CATALOG
import CryptoKit
import SwiftUI
import UIKit
import stellarsdk

/// Capture de la barrière **G1** : la seule chose qu'un simulateur ne peut pas dire.
///
/// Le contrat compare le début du `clientDataJSON` à un préfixe d'octets **fixe**, sans lire le JSON :
/// `{"type":"webauthn.get","challenge":"` puis le paiement en base64url puis `"`. Les vecteurs, les
/// navigateurs de bureau et l'authentificateur virtuel qui a servi aux essais suivent cet ordre, mais
/// **aucun iPhone réel n'a encore signé** (CLIENT-INTEGRATION §13, « Not verified »). Si iOS ordonnait
/// ses champs autrement, toutes les passkeys iOS seraient rejetées et le correctif serait dans le
/// contrat, pas dans l'app.
///
/// Cette page vit dans le catalogue de **Chimp Dev**, et pas dans Chimp Admin : seul
/// `com.consulting-manao.chimp` est associé au domaine (le fichier d'association ne liste pas
/// `…chimp.admin`, délibérément). Une passkey ne s'ouvre que dans une app que le domaine reconnaît.
@MainActor
@Observable
final class PasskeyCheckModel {
    /// Paiement de test, fixe pour que la capture soit reproductible : `sha256("chimp.g1")`.
    static let payload = Data(SHA256.hash(data: Data("chimp.g1".utf8)))

    private let authenticator: any PasskeyAuthenticator

    private(set) var isWorking = false
    private(set) var created: PasskeyAttestation.Registration?
    private(set) var account: String?
    private(set) var assertion: PasskeyAssertion?
    private(set) var failure: String?
    /// Étape 3 : le compte réellement déployé sur la chaîne, et la transaction qui l'a fait naître.
    private(set) var born: PasskeyAccountBirthResult?

    nonisolated init(authenticator: any PasskeyAuthenticator = SystemPasskeyAuthenticator()) {
        self.authenticator = authenticator
    }

    /// Le verdict : le `clientDataJSON` commence-t-il par les octets exacts que le contrat exige ?
    var prefixMatches: Bool? {
        guard let assertion else { return nil }
        let prefix = PasskeyWebAuthn.clientDataPrefix(challenge: Self.payload)
        return assertion.clientDataJSON.prefix(prefix.count) == prefix
    }

    var clientDataText: String? {
        assertion.flatMap { String(data: $0.clientDataJSON, encoding: .utf8) }
    }

    /// Crée une passkey avec une poignée de la vraie forme : un sel au hasard, et l'adresse que ce sel
    /// prédit pour le compte de frais du réseau (§5.3 et §5.8). Le compte n'est pas déployé : cette
    /// passkey ne garde donc aucun argent, elle sert à voir ce qu'iOS écrit.
    func createPasskey(config: ChimpNetworkConfig) async {
        isWorking = true
        failure = nil
        defer { isWorking = false }
        do {
            var salt = [UInt8](repeating: 0, count: 32)
            _ = SecRandomCopyBytes(kSecRandomDefault, salt.count, &salt)
            let address = try ChimpAccountClient.predictedAddress(
                feePayer: config.feePayer, salt: Data(salt), network: .custom(passphrase: config.passphrase)
            )
            let handle = try PasskeyWebAuthn.userHandle(salt: Data(salt), account: address)
            created = try await authenticator.createPasskey(userHandle: handle, displayName: "Chimp Main account")
            account = address
        } catch let error as PasskeyError {
            failure = "\(error.fault) — \(error.reason)"
        } catch {
            failure = "\(error)"
        }
    }

    /// Fait signer le paiement de test par la passkey qu'on vient de créer, et par elle seule.
    func sign() async {
        guard let created else { return }
        isWorking = true
        failure = nil
        defer { isWorking = false }
        do {
            assertion = try await authenticator.assertion(
                challenge: Self.payload, allowedCredentialIDs: [created.credentialID]
            )
        } catch let error as PasskeyError {
            failure = "\(error.fault) — \(error.reason)"
        } catch {
            failure = "\(error)"
        }
    }

    /// Étape 3 : la vraie naissance, de bout en bout et reprenable (§5.8). Elle crée sa **propre**
    /// passkey — celle des boutons 1 et 2 sert à voir ce qu'iOS écrit, pas à garder un compte.
    func birth(session: AppSession) async {
        isWorking = true
        failure = nil
        defer { isWorking = false }
        let config = session.config
        let client = SorobanClient(config: config)
        let birth = PasskeyAccountBirth(
            accounts: ChimpAccountClient(client: client, config: config),
            client: client,
            config: config,
            authenticator: authenticator,
            feeSigner: WorkerFeeSigner(url: config.feeSignerURL),
            fleetReader: ChainFleetReader(
                reader: SimulationReader(client: client, source: config.feePayer),
                factory: config.contracts.factory
            ),
            readNote: { session.passkeyBirthNote },
            writeNote: { try session.savePasskeyBirthNote($0) }
        )
        do {
            born = try await birth.run()
        } catch let error as PasskeyError {
            failure = "\(error.fault) — \(error.reason)"
        } catch {
            failure = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
    }

    /// Le compte rendu à coller dans le rapport. Tout y est public : aucune clé privée ne sort jamais
    /// de l'authentificateur.
    var report: String {
        var lines = ["G1 — capture sur iPhone réel", "rpId: \(PasskeyWebAuthn.relyingPartyID)"]
        lines.append("payload: \(Self.payload.hexString)")
        lines.append("payload base64url: \(PasskeyWebAuthn.base64urlEncoded(Self.payload))")
        if let account { lines.append("compte prédit: \(account)") }
        if let created {
            lines.append("credential_id: \(created.credentialID.hexString)")
            lines.append("clé publique: \(created.publicKey.hexString)")
            lines.append("rp_id_hash: \(created.relyingPartyIDHash.hexString)")
        }
        if let assertion {
            lines.append("authenticator_data: \(assertion.authenticatorData.hexString)")
            lines.append("signature (low-S r‖s): \(assertion.signature.hexString)")
            lines.append("userHandle: \(assertion.userHandle?.hexString ?? "(aucune)")")
            lines.append("rawClientDataJSON: \(clientDataText ?? assertion.clientDataJSON.hexString)")
        }
        if let prefixMatches { lines.append("préfixe exact attendu: \(prefixMatches ? "OUI" : "NON")") }
        if let born {
            lines.append("--- étape 3 : compte déployé ---")
            lines.append("compte: \(born.account)")
            lines.append("transaction: \(born.transactionHash ?? "(déjà déployé)")")
            lines.append("repris d'une note: \(born.resumed ? "oui" : "non")")
            lines.append("has_passkey: vrai (vérifié sur la chaîne)")
        }
        if let failure { lines.append("échec: \(failure)") }
        return lines.joined(separator: "\n")
    }
}

/// La page du catalogue.
struct CatalogPasskeyCheckPage: View {
    @Bindable var settings: CatalogSettings
    @State private var model = PasskeyCheckModel()
    /// Le réseau vient de la session, jamais d'une valeur par défaut (règle de `NetworkConfigTests`).
    @Environment(AppSession.self) private var session: AppSession?

    var body: some View {
        CatalogPage("Passkey check (G1)", settings: settings) {
            VStack(alignment: .leading, spacing: ChimpSpacing.sectionGap) {
                Text(verbatim: "Creates a real passkey on this iPhone, signs a known payload, and shows whether iOS writes the exact bytes the contract compares. Needed once, on a real device.")
                    .chimpFont(.body).foregroundStyle(.chimpTextSecondary)

                VStack(alignment: .leading, spacing: ChimpSpacing.m) {
                    ChimpButton(untranslated(model.created == nil ? "1. Create a passkey" : "1. Passkey created ✓"), kind: .secondary) {
                        guard let session else { return }
                        Task { await model.createPasskey(config: session.config) }
                    }
                    .disabled(model.isWorking || model.created != nil || session == nil)

                    ChimpButton(untranslated("2. Sign the test payload"), kind: .secondary) {
                        Task { await model.sign() }
                    }
                    .disabled(model.isWorking || model.created == nil)

                    ChimpButton(untranslated("3. Create a real account on testnet"), kind: .secondary) {
                        guard let session else { return }
                        Task { await model.birth(session: session) }
                    }
                    .disabled(model.isWorking || session == nil)
                }

                if let failure = model.failure {
                    ChimpFieldMessage(text: untranslated(failure), kind: .error)
                }
                result
                birthResult
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var birthResult: some View {
        if let born = model.born {
            VStack(alignment: .leading, spacing: ChimpSpacing.s) {
                Text(verbatim: "Account created").chimpFont(.displayS).foregroundStyle(.chimpTextPrimary)
                Text(verbatim: born.account).chimpFont(.mono).foregroundStyle(.chimpTextPrimary).textSelection(.enabled)
                Text(verbatim: born.transactionHash.map { "tx \($0)" } ?? "already deployed")
                    .chimpFont(.caption).foregroundStyle(.chimpTextSecondary).textSelection(.enabled)
                if born.resumed {
                    Text(verbatim: "Resumed from the note — same passkey, same address").chimpFont(.caption).foregroundStyle(.chimpTextSecondary)
                }
            }
        }
    }

    @ViewBuilder
    private var result: some View {
        if let matches = model.prefixMatches {
            VStack(alignment: .leading, spacing: ChimpSpacing.m) {
                Text(verbatim: matches ? "The prefix matches — G1 passes" : "The prefix does NOT match — stop and tell a human")
                    .chimpFont(.displayS)
                    .foregroundStyle(matches ? Color(.chimpTextPrimary) : Color(.chimpNegative))
                if let text = model.clientDataText {
                    Text(verbatim: "rawClientDataJSON").chimpFont(.overline).textCase(.uppercase).foregroundStyle(.chimpTextSecondary)
                    Text(verbatim: text).chimpFont(.mono).foregroundStyle(.chimpTextPrimary).textSelection(.enabled)
                }
                ChimpButton(untranslated("Copy the report"), kind: .secondary) {
                    UIPasteboard.general.string = model.report
                }
            }
        }
    }
}
#endif
