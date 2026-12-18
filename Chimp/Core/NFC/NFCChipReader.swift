import CoreNFC
import Foundation

/// Lecture d'une carte par Core NFC : une feuille NFC, une carte, puis fermeture.
struct NFCChipReader: ChipReader {
    func readKey() async throws -> ChipKeyInfo {
        try await NFCTagSession.run { try await ChipDetector.readKey($0) }
    }
}

/// Une session `NFCTagReaderSession` (ISO 14443) qui attend une seule carte, la connecte,
/// exécute une opération APDU pendant que la feuille est ouverte, puis ferme la feuille.
/// Inspiré de `ios-app-tupui/Chimp/NFC/NFCHelper.swift`, avec deux différences voulues :
/// - la DUOX peut être présentée par iOS comme `.miFare` (famille DESFire) plutôt que `.iso7816` :
///   les deux sont acceptées ;
/// - aucune erreur n'est avalée : annulation, délai de 60 s et erreurs radio remontent à l'appelant.
/// La limite de 60 s est celle d'iOS : la session se ferme d'elle-même et on le signale par `.timeout`.
final class NFCTagSession: NSObject, @MainActor NFCTagReaderSessionDelegate {
    private var session: NFCTagReaderSession?
    /// Attente de la connexion à une carte ; reprise une seule fois.
    private var connection: CheckedContinuation<any APDUTransport, Error>?
    /// Raison de la fermeture de la session par iOS, si elle arrive pendant l'opération.
    private var invalidation: ChipError?

    static func run<T>(
        alertMessage: String = String(localized: "Hold your card near the top of your iPhone."),
        successMessage: String = String(localized: "Card read."),
        operation: (any APDUTransport) async throws -> T
    ) async throws -> T {
        guard NFCTagReaderSession.readingAvailable else { throw ChipError.nfcUnavailable }
        let runner = NFCTagSession()
        let transport = try await runner.connect(alertMessage: alertMessage)
        do {
            let result = try await operation(transport)
            runner.finish(message: successMessage)
            return result
        } catch {
            let cause = Self.cause(of: error, invalidation: runner.invalidation)
            runner.fail(message: cause.localizedDescription)
            throw cause
        }
    }

    /// Si iOS a fermé la session pendant l'opération (60 s, annulation), c'est la vraie cause : l'erreur radio qui a
    /// suivi n'en est que la conséquence. Sauf quand la carte a pu changer sans que sa réponse arrive : un PIN tout juste
    /// défini (son PUK n'existe qu'une fois), un CHANGE PIN ou un UNLOCK PIN sans réponse. Ces erreurs-là restent, avec la
    /// cause d'iOS à l'intérieur, pour que le parcours vérifie la carte au lieu de renvoyer le PIN ou le PUK (revue de
    /// sécurité F-0e56f87ab8).
    static func cause(of error: Error, invalidation: ChipError?) -> Error {
        switch error {
        case let pinSet as PINSetButSigningFailed: PINSetButSigningFailed(puk: pinSet.puk, underlying: invalidation ?? pinSet.underlying)
        case let changed as ChangePINOutcomeUnknown: ChangePINOutcomeUnknown(underlying: invalidation ?? changed.underlying)
        case let unlocked as UnlockPINOutcomeUnknown: UnlockPINOutcomeUnknown(underlying: invalidation ?? unlocked.underlying)
        default: invalidation ?? error
        }
    }

    private func connect(alertMessage: String) async throws -> any APDUTransport {
        try await withCheckedThrowingContinuation { continuation in
            connection = continuation
            // File principale : les rappels du délégué arrivent sur le thread principal (acteur principal).
            guard let session = NFCTagReaderSession(pollingOption: .iso14443, delegate: self, queue: .main) else {
                resumeConnection(throwing: ChipError.nfcUnavailable)
                return
            }
            session.alertMessage = alertMessage
            self.session = session
            session.begin()
        }
    }

    private func finish(message: String) {
        session?.alertMessage = message
        session?.invalidate()
        session = nil
    }

    private func fail(message: String) {
        session?.invalidate(errorMessage: message)
        session = nil
    }

    private func resumeConnection(with transport: any APDUTransport) {
        connection?.resume(returning: transport)
        connection = nil
    }

    private func resumeConnection(throwing error: Error) {
        connection?.resume(throwing: error)
        connection = nil
    }

    // MARK: NFCTagReaderSessionDelegate
    // Conformance isolée à l'acteur principal : la session rappelle sur la file principale (`queue: .main`).

    func tagReaderSessionDidBecomeActive(_ session: NFCTagReaderSession) {}

    func tagReaderSession(_ session: NFCTagReaderSession, didInvalidateWithError error: Error) {
        let reason = Self.chipError(forInvalidation: error)
        // Fermeture demandée par nous (fin normale) : rien à signaler.
        guard self.session != nil else { return }
        invalidation = reason
        self.session = nil
        resumeConnection(throwing: reason)
    }

    func tagReaderSession(_ session: NFCTagReaderSession, didDetect tags: [NFCTag]) {
        guard tags.count == 1, let tag = tags.first else {
            resumeConnection(throwing: ChipError.multipleTags)
            fail(message: ChipError.multipleTags.errorDescription ?? "")
            return
        }
        let transport: any APDUTransport
        switch tag {
        case .iso7816(let isoTag):
            transport = ISO7816Transport(tag: isoTag)
        case .miFare(let miFareTag) where miFareTag.mifareFamily == .desfire:
            transport = MiFareISO7816Transport(tag: miFareTag)
        case .miFare(let miFareTag):
            reject(ChipError.unsupportedTag("MIFARE family \(miFareTag.mifareFamily.rawValue)"))
            return
        case .feliCa:
            reject(ChipError.unsupportedTag("FeliCa"))
            return
        case .iso15693:
            reject(ChipError.unsupportedTag("ISO 15693"))
            return
        @unknown default:
            reject(ChipError.unsupportedTag("unknown tag type"))
            return
        }
        Task {
            do {
                try await completion { done in session.connect(to: tag) { @Sendable error in done(error.map { .failure($0) } ?? .success(())) } }
                resumeConnection(with: transport)
            } catch {
                let failure = ChipError.transport(error.localizedDescription)
                resumeConnection(throwing: failure)
                fail(message: failure.errorDescription ?? "")
            }
        }
    }

    private func reject(_ error: ChipError) {
        resumeConnection(throwing: error)
        fail(message: error.errorDescription ?? "")
    }

    private static func chipError(forInvalidation error: Error) -> ChipError {
        guard let readerError = error as? NFCReaderError else {
            return .sessionFailed(error.localizedDescription)
        }
        switch readerError.code {
        case .readerSessionInvalidationErrorUserCanceled: return .cancelled
        case .readerSessionInvalidationErrorSessionTimeout: return .timeout
        case .readerTransceiveErrorTagConnectionLost, .readerTransceiveErrorTagNotConnected:
            return .transport(readerError.localizedDescription)
        default: return .sessionFailed(readerError.localizedDescription)
        }
    }
}

/// Attend une opération à rappel de Core NFC. Ses tags et sa session ne sont pas `Sendable` : l'appel part de l'acteur
/// principal, et le rappel, `@Sendable`, ne touche que la suite, de quelque file qu'il vienne (les versions `async` du
/// SDK enverraient le tag hors de l'acteur).
private func completion<T: Sendable>(_ start: (@escaping @Sendable (Result<T, Error>) -> Void) -> Void) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in start { continuation.resume(with: $0) } }
}

/// La réponse d'une commande, ou l'erreur radio qui l'a perdue.
private nonisolated func response(_ data: Data, _ sw1: UInt8, _ sw2: UInt8, _ error: Error?) -> Result<APDUResponse, Error> {
    error.map { .failure(ChipError.transport($0.localizedDescription)) } ?? .success(APDUResponse(data: data, sw1: sw1, sw2: sw2))
}

/// Carte présentée par iOS comme ISO 7816 (cas de l'Infineon : son AID figure dans l'Info.plist).
private final class ISO7816Transport: APDUTransport {
    let tag: any NFCISO7816Tag

    init(tag: any NFCISO7816Tag) { self.tag = tag }

    func send(_ apdu: Data) async throws -> APDUResponse {
        guard let command = NFCISO7816APDU(data: apdu) else {
            throw ChipError.malformedResponse("invalid APDU \(apdu.hexString)")
        }
        return try await completion { done in tag.sendCommand(apdu: command) { @Sendable in done(response($0, $1, $2, $3)) } }
    }
}

/// Carte présentée par iOS comme MIFARE DESFire (cas possible de la DUOX) : mêmes APDU, autre appel.
private final class MiFareISO7816Transport: APDUTransport {
    let tag: any NFCMiFareTag

    init(tag: any NFCMiFareTag) { self.tag = tag }

    func send(_ apdu: Data) async throws -> APDUResponse {
        guard let command = NFCISO7816APDU(data: apdu) else {
            throw ChipError.malformedResponse("invalid APDU \(apdu.hexString)")
        }
        return try await completion { done in tag.sendMiFareISO7816Command(command) { @Sendable in done(response($0, $1, $2, $3)) } }
    }
}
