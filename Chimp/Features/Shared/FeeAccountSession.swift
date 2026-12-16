import Foundation

/// Le compte de frais du Main ouvert sur ce téléphone : c'est lui qui paie ce que fait l'écran. Sans réseau : au
/// moment de l'envoi, une lecture ratée ici laisserait une signature déjà donnée en attente.
extension FeeAccounts {
    @MainActor
    static func account(of main: String?, _ payer: FeePayer) async throws -> FeeAccount {
        guard let main else { throw FeeAccountError.noAccount }
        return try await payer(main)
    }
}

extension AppSession {
    @MainActor
    func feeAccount(_ payer: FeePayer) async throws -> FeeAccount {
        try await FeeAccounts.account(of: wallet.account?.address, payer)
    }
}

extension PasskeyAccountBirth {
    /// Une naissance sur le réseau de la session, sa note gardée par la session.
    @MainActor
    static func live(session: AppSession, authenticator: any PasskeyAuthenticator) -> PasskeyAccountBirth {
        let config = session.config
        let client = SorobanClient(config: config)
        return PasskeyAccountBirth(
            accounts: ChimpAccountClient(client: client, config: config),
            client: client,
            config: config,
            authenticator: authenticator,
            fleetReader: ChainFleetReader(client),
            readNote: { session.passkeyBirthNote },
            writeNote: { try session.savePasskeyBirthNote($0) }
        )
    }

    /// Pour une naissance avec carte : la passkey et son compte de frais, financé, pour le sel de la carte.
    @MainActor
    static func cardFees(session: AppSession) -> AccountSetupModel.FeeSetup {
        { salt, onFunding in
            var birth = live(session: session, authenticator: SystemPasskeyAuthenticator())
            birth.onFunding = onFunding
            let (note, fee, _) = try await birth.feePasskey(salt: salt)
            try await birth.waitForFunds(fee)
            return CardBirthFees(passkey: note.signer, fee: fee)
        }
    }
}
