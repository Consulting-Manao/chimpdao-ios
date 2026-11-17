#if CHIMP_ADMIN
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
/// contrat, pas dans l'app : c'est pour ça que rien ne doit se construire par-dessus avant cette
/// capture.
///
/// L'écran crée une vraie passkey sur ce téléphone, lui fait signer un paiement connu, et montre
/// l'octet près ce qu'iOS a produit.
@MainActor
@Observable
final class AdminPasskeyCheckModel {
    /// Paiement de test, fixe pour que la capture soit reproductible : `sha256("chimp.g1")`.
    static let payload = Data(SHA256.hash(data: Data("chimp.g1".utf8)))

    private let authenticator: any PasskeyAuthenticator
    private let config: ChimpNetworkConfig

    private(set) var isWorking = false
    private(set) var created: PasskeyAttestation.Registration?
    private(set) var account: String?
    private(set) var assertion: PasskeyAssertion?
    private(set) var failure: String?

    init(authenticator: any PasskeyAuthenticator = SystemPasskeyAuthenticator(), config: ChimpNetworkConfig = .testnet) {
        self.authenticator = authenticator
        self.config = config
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
    /// prédit pour le compte de frais du réseau (§5.3 et §5.8).
    func createPasskey() async {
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
        if let failure { lines.append("échec: \(failure)") }
        return lines.joined(separator: "\n")
    }
}

/// L'écran lui-même, dans l'onglet Maintenance de Chimp Admin.
struct AdminPasskeyCheckView: View {
    @State private var model = AdminPasskeyCheckModel()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ChimpSpacing.sectionGap) {
                VStack(alignment: .leading, spacing: ChimpSpacing.s) {
                    Text(verbatim: "Gate G1").chimpFont(.overline).textCase(.uppercase).foregroundStyle(.chimpTextSecondary)
                    Text(verbatim: "Passkey check").chimpFont(.displayL).foregroundStyle(.chimpTextPrimary)
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: "Creates a real passkey on this iPhone, signs a known payload, and shows whether iOS writes the exact bytes the contract compares. Needed once, on a real device.")
                        .chimpFont(.body).foregroundStyle(.chimpTextSecondary)
                }
                steps
                if let failure = model.failure {
                    ChimpFieldMessage(text: untranslated(failure), kind: .error)
                }
                result
            }
            .padding(ChimpSpacing.screenMargin)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(.chimpBackground))
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: ChimpSpacing.m) {
            ChimpButton(untranslated(model.created == nil ? "1. Create a passkey" : "1. Passkey created ✓"), kind: .secondary) {
                Task { await model.createPasskey() }
            }
            .disabled(model.isWorking || model.created != nil)

            ChimpButton(untranslated("2. Sign the test payload"), kind: .secondary) {
                Task { await model.sign() }
            }
            .disabled(model.isWorking || model.created == nil)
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
