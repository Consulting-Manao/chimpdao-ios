import Foundation

extension AppSession {
    /// Le compte de frais du Main ouvert sur ce téléphone : c'est lui qui paie ce que fait l'écran. Sans réseau : au
    /// moment de l'envoi, une lecture ratée ici laisserait une signature déjà donnée en attente.
    @MainActor
    func feeAccount(_ payer: FeePayer) async throws -> FeeAccount {
        guard let main = wallet.account?.address else { throw FeeAccountError.noAccount }
        return try await payer(main)
    }

    /// **Avant** de faire signer : le compte de frais existe et a des XLM. Sans lui (pas de passkey, pas d'XLM), une
    /// carte signerait pour rien et l'envoi resterait en attente jusqu'à l'expiration de sa signature.
    @MainActor
    func checkFeeAccount(_ payer: FeePayer) async throws {
        let fee = try await feeAccount(payer)
        guard try await SorobanClient(config: config).feeAccountState(fee.address) != nil else { throw FeeAccountError.notFunded(fee.address) }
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
            fleetReader: ChainFleetReader(reader: SimulationReader(client: client, source: config.legacyDeployer), factory: config.contracts.factory),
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
